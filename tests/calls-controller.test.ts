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

  it("does not clobber an incoming call that arrives during the dial microphone prompt", async () => {
    const f = makeFixture();
    f.setDeferMic(true);

    const dialing = f.controller.dial("9876543210");
    // While the mic permission dialog is open, an incoming call arrives.
    f.emit({
      event: "call",
      callId: 9,
      direction: "in",
      state: "incoming",
      number: "+919812345678",
      name: "Ravi",
      code: 0,
      reason: "",
      held: false,
      remoteHeld: false,
      muted: false,
    });
    f.resolveMic(true);

    const res = await dialing;
    expect(res).toEqual({ ok: false, error: "You're already on a call." });
    expect(f.requests).toEqual([]);
    expect(f.store.get().call).toMatchObject({ direction: "incoming", state: "incoming", name: "Ravi" });
  });

  it("scopes hangup, hold, and dtmf to engine callId and surfaces audioError notices", async () => {
    const f = makeFixture();
    f.emit({
      event: "call",
      callId: 12,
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
    f.emit({
      event: "call",
      callId: 12,
      direction: "in",
      state: "active",
      number: "+919812345678",
      name: "",
      code: 200,
      reason: "OK",
      held: false,
      remoteHeld: false,
      muted: false,
    });

    await f.controller.setHold(true);
    await f.controller.sendDtmf("42#");
    f.emit({ event: "audioError", error: "speaker connect: device disconnected" });
    expect(f.store.get().call?.notice).toContain("Audio device error");

    await f.controller.hangup();
    expect(f.requests).toEqual([
      { cmd: "hold", params: { callId: 12, on: true } },
      { cmd: "dtmf", params: { callId: 12, digits: "42#" } },
      { cmd: "hangup", params: { callId: 12 } },
    ]);
  });

  it("tracks a waiting secondary call, answers with hold-and-swap, and promotes on primary end", async () => {
    const f = makeFixture();
    f.emit({
      event: "call",
      callId: 1,
      direction: "in",
      state: "active",
      number: "+919800000001",
      name: "Caller 1",
      code: 200,
      reason: "OK",
      held: false,
      remoteHeld: false,
      muted: false,
    });
    f.emit({
      event: "call",
      callId: 2,
      direction: "in",
      state: "incoming",
      number: "+919800000002",
      name: "Caller 2",
      code: 0,
      reason: "",
      held: false,
      remoteHeld: false,
      muted: false,
      secondary: true,
      waiting: true,
    });
    expect(f.store.get().secondaryCall).toMatchObject({ state: "incoming", name: "Caller 2" });

    const ans = await f.controller.answerSecondary();
    expect(ans).toEqual({ ok: true });
    expect(f.requests).toEqual([{ cmd: "answer", params: { callId: 2 } }]);
    expect(f.store.get().call).toMatchObject({ name: "Caller 2", state: "connecting" });
    expect(f.store.get().secondaryCall).toMatchObject({ name: "Caller 1", held: true });

    await f.controller.swapCalls();
    expect(f.requests.at(-1)).toEqual({ cmd: "swap", params: undefined });
    expect(f.store.get().call).toMatchObject({ name: "Caller 1", held: false });
    expect(f.store.get().secondaryCall).toMatchObject({ name: "Caller 2", held: true });

    // Ending primary and having engine promote call 2 puts Caller 2 in primary slot
    f.emit({
      event: "call",
      callId: 1,
      direction: "in",
      state: "ended",
      number: "+919800000001",
      name: "Caller 1",
      code: 200,
      reason: "OK",
      held: false,
      remoteHeld: false,
      muted: false,
    });
    f.emit({
      event: "call",
      callId: 2,
      direction: "in",
      state: "active",
      number: "+919800000002",
      name: "Caller 2",
      code: 200,
      reason: "OK",
      held: true,
      remoteHeld: false,
      muted: false,
    });
    expect(f.store.get().secondaryCall).toBeNull();
    expect(f.store.get().call).toMatchObject({ name: "Caller 2", state: "active", held: true });
  });
});

it("keeps both identities when engine promotion precedes the answer reply", async () => {
  const f = makeFixture();
  const first = { event: "call", state: "active", direction: "in", number: "100", name: "One",
    callId: 1, code: 200, reason: "", muted: false, held: false, remoteHeld: false } as const;
  const second = { ...first, callId: 2, name: "Two", number: "200" };
  f.emit(first);
  f.emit({ ...second, state: "incoming", secondary: true, waiting: true });
  const reply = f.controller.answerSecondary();
  f.emit(second);
  f.emit({ ...first, secondary: true, held: true });
  await reply;
  expect(f.store.get().call).toMatchObject({ name: "Two", state: "active" });
  expect(f.store.get().secondaryCall).toMatchObject({ name: "One", held: true });
  await f.controller.declineSecondary();
  expect(f.requests.at(-1)?.params).toEqual({ callId: 1 });
});

it("defers reconnect until the last of two calls ends", async () => {
  const { LineController } = await import("../src/main/line/controller");
  let active = true;
  const line = new LineController({ hasActiveCall: () => active } as ConstructorParameters<typeof LineController>[0]);
  const dispatch = vi.spyOn(line, "dispatch").mockImplementation(() => {});
  line.networkChanged();
  line.callEnded();
  expect(dispatch).not.toHaveBeenCalled();
  active = false;
  line.callEnded();
  expect(dispatch).toHaveBeenCalledExactlyOnceWith({ type: "network-changed" });
});
