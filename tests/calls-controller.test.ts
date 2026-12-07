import { describe, expect, it, vi } from "vitest";
import type { AppState, CallInfo } from "../src/shared/types";
import type { Backend } from "../src/main/backend";
import type { EngineEvent } from "../src/main/engine/protocol";
import type { HistoryStore } from "../src/main/store/history";
import { StateStore } from "../src/main/store/state";

vi.mock("../src/main/logger", () => ({
  log: { info: () => {}, warn: () => {}, error: () => {}, addSecret: () => {} },
}));

const { CallsController } = await import("../src/main/calls/controller");

function makeFixture() {
  const requests: { cmd: string; params?: Record<string, unknown> }[] = [];
  const historyEntries: unknown[] = [];
  let allowMic = true;
  let micResolve: ((ok: boolean) => void) | null = null;
  let deferMic = false;

  const backend = {
    ensureMicrophone: () =>
      deferMic
        ? new Promise<boolean>((resolve) => {
            micResolve = resolve;
          })
        : Promise.resolve(allowMic),
    engine: {
      request: async (cmd: string, params?: Record<string, unknown>) => {
        requests.push({ cmd, params });
        return {};
      },
    },
  } as unknown as Backend;

  const store = new StateStore({ call: null } as unknown as AppState);
  const history = {
    add: (entry: unknown) => historyEntries.push(entry),
  } as unknown as HistoryStore;

  const incomingCalls: CallInfo[] = [];
  const endedCalls: CallInfo[] = [];
  const controller = new CallsController({
    backend,
    store,
    history,
    homeDomain: () => "xx.wln.ims.example.test",
    onIncoming: (call) => incomingCalls.push(call),
    onCallOver: (call) => endedCalls.push(call),
  });

  const emit = (event: EngineEvent) => controller.handleEngineEvent(event);

  return {
    controller,
    store,
    requests,
    historyEntries,
    incomingCalls,
    endedCalls,
    emit,
    setAllowMic: (ok: boolean) => {
      allowMic = ok;
    },
    setDeferMic: (defer: boolean) => {
      deferMic = defer;
    },
    resolveMic: (ok: boolean) => micResolve?.(ok),
  };
}

describe("CallsController incoming pickup", () => {
  it("transitions incoming → connecting → active → ended and records call history", async () => {
    const f = makeFixture();
    f.emit({
      event: "call",
      callId: 7,
      direction: "in",
      state: "incoming",
      number: "+919812345678",
      name: "Asha",
      code: 0,
      reason: "",
      held: false,
      remoteHeld: false,
      muted: false,
    });
    expect(f.store.get().call?.state).toBe("incoming");
    expect(f.incomingCalls).toHaveLength(1);

    const res = await f.controller.answer();
    expect(res).toEqual({ ok: true });
    expect(f.requests).toEqual([{ cmd: "answer", params: { callId: 7 } }]);

    f.emit({
      event: "call",
      callId: 7,
      direction: "in",
      state: "connecting",
      number: "+919812345678",
      name: "Asha",
      code: 200,
      reason: "OK",
      held: false,
      remoteHeld: false,
      muted: false,
      codec: "AMR-WB",
    });
    expect(f.store.get().call?.state).toBe("connecting");
    expect(f.store.get().call?.answeredAt).toBeUndefined();

    f.emit({
      event: "call",
      callId: 7,
      direction: "in",
      state: "active",
      number: "+919812345678",
      name: "Asha",
      code: 200,
      reason: "OK",
      held: false,
      remoteHeld: false,
      muted: false,
      codec: "AMR-WB",
    });
    expect(f.store.get().call?.state).toBe("active");
    expect(f.store.get().call?.answeredAt).toBeTypeOf("number");
    expect(f.store.get().call?.codec).toBe("AMR-WB");

    f.emit({
      event: "call",
      callId: 7,
      direction: "in",
      state: "ended",
      number: "+919812345678",
      name: "Asha",
      code: 200,
      reason: "OK",
      held: false,
      remoteHeld: false,
      muted: false,
    });
    expect(f.store.get().call?.state).toBe("ended");
    expect(f.store.get().call?.endReason).toBe("Call ended");
    expect(f.endedCalls).toHaveLength(1);
    expect(f.historyEntries[0]).toMatchObject({ kind: "incoming", reason: "" });
  });

  it("ignores duplicate Answer clicks while answering is already in flight", async () => {
    const f = makeFixture();
    f.setDeferMic(true);
    f.emit({
      event: "call",
      callId: 3,
      direction: "in",
      state: "incoming",
      number: "+919812345678",
      name: "",
      code: 0,
      reason: "",
      held: false,
      remoteHeld: false,
      muted: false,
    });

    const first = f.controller.answer();
    const second = f.controller.answer();
    expect(await second).toEqual({ ok: true });

    f.resolveMic(true);
    expect(await first).toEqual({ ok: true });
    expect(f.requests).toEqual([{ cmd: "answer", params: { callId: 3 } }]);
    expect(f.store.get().call?.notice).toBeUndefined();
  });
});
