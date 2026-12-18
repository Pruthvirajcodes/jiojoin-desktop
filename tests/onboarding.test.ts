import { readFileSync } from "node:fs";
import { describe, expect, it, vi } from "vitest";
import type { AppState } from "../src/shared/types";
import type { Backend } from "../src/main/backend";
import { StateStore } from "../src/main/store/state";
import type { Vault, VaultData } from "../src/main/store/vault";

vi.mock("electron", () => ({
  safeStorage: { isAsyncEncryptionAvailable: async () => false },
}));

vi.mock("../src/main/logger", () => ({
  log: { info: () => {}, warn: () => {}, error: () => {}, addSecret: () => {} },
}));

const { INITIAL_ONBOARDING, OnboardingController } = await import("../src/main/onboarding");
const fixtureXml = readFileSync(new URL("./fixtures/provisioning.xml", import.meta.url), "utf8");

describe("OnboardingController JUICE flows", () => {
  it("treats HTTP 407 on checkDevice as needing OTP without sending op_type=add", async () => {
    const requests: string[] = [];
    const backend = {
      request: async ({ path }: { path: string }) => {
        requests.push(path);
        return { status: 407, headers: {}, body: "" };
      },
    } as unknown as Backend;

    let saved: VaultData | null = null;
    const vault = {
      unreadable: false,
      get: () => saved,
      set: async (data: VaultData) => {
        saved = data;
        return true;
      },
    } as unknown as Vault;

    const store = new StateStore({
      onboarding: {
        ...INITIAL_ONBOARDING,
        discovery: {
          status: "found",
          router: { address: "192.168.31.1", source: "dns", server: "JIDU6911/JUICEJFV-1.5.5" },
        },
      },
      router: { address: "192.168.31.1", source: "dns", server: "JIDU6911/JUICEJFV-1.5.5" },
      settings: { routerOverride: "" },
    } as unknown as AppState);

    const controller = new OnboardingController({
      backend,
      store,
      vault,
      onAuthorised: () => {},
      postOtpSettleMs: 0,
    });

    const outcome = await controller.checkDevice("Studio Mac");
    expect(outcome).toBe("authorise");
    expect(store.get().onboarding.phase).toBe("needs-otp");
    expect(requests).toHaveLength(1);
    expect(new URL(`https://router${requests[0]}`).searchParams.has("op_type")).toBe(false);
  });

  it("waits briefly after OTP verification before firing onAuthorised", async () => {
    const backend = {
      request: async ({ path }: { path: string }) => {
        if (path.includes("OTP=")) return { status: 200, headers: {}, body: fixtureXml };
        return {
          status: 200,
          headers: { "set-cookie": ["WITRCSeConfigCookie=abc; Path=/"], "x-amn": "+91******99" },
          body: "",
        };
      },
    } as unknown as Backend;

    let saved: VaultData | null = {
      deviceId: "02:1a:2b:3c:4d:5e",
      deviceName: "Studio Mac",
      number: "",
      onboarded: false,
    };
    const vault = {
      unreadable: false,
      get: () => saved,
      set: async (data: VaultData) => {
        saved = data;
        return true;
      },
    } as unknown as Vault;

    const store = new StateStore({
      onboarding: {
        ...INITIAL_ONBOARDING,
        discovery: {
          status: "found",
          router: { address: "192.168.31.1", source: "dns", server: "JIDU6911/JUICEJFV-1.5.5" },
        },
      },
      router: { address: "192.168.31.1", source: "dns", server: "JIDU6911/JUICEJFV-1.5.5" },
      settings: { routerOverride: "" },
    } as unknown as AppState);

    let authorisedAt = 0;
    const controller = new OnboardingController({
      backend,
      store,
      vault,
      onAuthorised: () => {
        authorisedAt = performance.now();
      },
      postOtpSettleMs: 40,
    });

    await controller.requestOtp();
    const before = performance.now();
    await controller.submitOtp("12345");
    expect(authorisedAt - before).toBeGreaterThanOrEqual(30);
    expect(store.get().account?.deviceName).toBe("Studio Mac");
  });
});
