import { randomUUID } from "node:crypto";
import { canonicalNumber, toDialString } from "@shared/phone";
import type { ActionResult, CallInfo, CallState } from "@shared/types";
import type { Backend } from "../backend";
import type { EngineEvent } from "../engine/protocol";
import { log } from "../logger";
import { outgoingFailure } from "../reasons";
import { buildDialUri } from "../router/provisioning";
import type { HistoryStore } from "../store/history";
import type { StateStore } from "../store/state";

type EngineCallEvent = Extract<EngineEvent, { event: "call" }>;

const MICROPHONE_HELP =
  "JioJoin can't use the microphone. Allow it in your system's privacy settings, then try again.";

interface Deps {
  backend: Backend;
  store: StateStore;
  history: HistoryStore;
  /** "" unless the line is registered. */
  homeDomain(): string;
  onIncoming(call: CallInfo): void;
  onCallOver(call: CallInfo): void;
}

const STATE_MAP: Record<EngineCallEvent["state"], CallState> = {
  calling: "dialing",
  ringing: "ringing",
  incoming: "incoming",
  connecting: "connecting",
  active: "active",
  ended: "ended",
};

/** Tracks both engine slots by identity and records each completed call once. */
export class CallsController {
  private call: CallInfo | null = null;
  /** The engine's id for the current call, so commands can't land on a different one. */
  private engineCallId: number | null = null;
  /** Second simultaneous call: either an incoming waiting call or a held call. */
  private secondary: CallInfo | null = null;
  private secondaryEngineCallId: number | null = null;
  private secondaryEndedByUser = false;
  /** Guards against duplicate Answer clicks while mic check / IPC is in flight. */
  private answeringCallId: string | null = null;
  /** Guards against duplicate Dial clicks while mic check is in flight. */
  private dialingPending = false;
  private endedByUser = false;
  private clearTimer: ReturnType<typeof setTimeout> | null = null;

  constructor(private readonly deps: Deps) {}

  get active(): boolean {
    return (
      (this.call !== null && this.call.state !== "ended") ||
      (this.secondary !== null && this.secondary.state !== "ended")
    );
  }

  async dial(raw: string): Promise<ActionResult> {
    if (this.active || this.dialingPending) return { ok: false, error: "You're already on a call." };
    const homeDomain = this.deps.homeDomain();
    if (homeDomain === "") {
      return { ok: false, error: "Your line isn't connected yet. Try again in a moment." };
    }
    const target = toDialString(raw);
    if (!target.ok) return { ok: false, error: target.reason };

    this.dialingPending = true;
    let allowed = false;
    try {
      allowed = await this.deps.backend.ensureMicrophone();
    } finally {
      this.dialingPending = false;
    }
    if (!allowed) return { ok: false, error: MICROPHONE_HELP };
    // An incoming call may have started ringing (or the line may have dropped)
    // while the OS microphone permission prompt was on screen.
    if (this.active) return { ok: false, error: "You're already on a call." };
    const activeDomain = this.deps.homeDomain();
    if (activeDomain === "") {
      return { ok: false, error: "Your line isn't connected yet. Try again in a moment." };
    }

    const callId = randomUUID();
    this.setCall({
      id: callId,
      direction: "outgoing",
      number: canonicalNumber(target.dial),
      name: "",
      state: "dialing",
      startedAt: Date.now(),
      muted: false,
      held: false,
      remoteHeld: false,
      codec: "",
      endReason: "",
      failed: false,
    });
    this.engineCallId = null;
    this.endedByUser = false;

    try {
      const reply = await this.deps.backend.engine.request<{ callId?: number }>("dial", {
        uri: buildDialUri(target.dial, activeDomain),
        number: target.dial,
      });
      if (this.call?.id === callId && typeof reply.callId === "number") {
        this.engineCallId = reply.callId;
      }
      return { ok: true };
    } catch (error) {
      log.warn("call", `dial failed: ${error instanceof Error ? error.message : String(error)}`);
      // Only fail the outgoing attempt if an incoming glare call didn't supersede it.
      if (this.call?.id === callId) {
        this.finish({ text: "The call couldn't be started", failed: true });
      }
      return { ok: true };
    }
  }

  async answer(): Promise<ActionResult> {
    const call = this.call;
    const callId = this.engineCallId;
    if (call?.state !== "incoming" || callId === null) return { ok: false, error: "There's no call to answer." };
    if (this.answeringCallId === call.id) return { ok: true };
    this.answeringCallId = call.id;
    try {
      // The first microphone prompt can take a while; the caller may hang up
      // and someone else ring in the meantime.
      const allowed = await this.deps.backend.ensureMicrophone();
      if (this.call?.id !== call.id || this.call.state !== "incoming") {
        return { ok: false, error: "The caller hung up." };
      }
      if (!allowed) {
        log.warn("call", "answer blocked: microphone access denied");
        return this.notice(MICROPHONE_HELP);
      }
      log.info("call", `answering incoming call (engine id ${callId})`);
      await this.deps.backend.engine.request("answer", { callId });
      return { ok: true };
    } catch (error) {
      log.warn("call", `answer failed: ${error instanceof Error ? error.message : String(error)}`);
      return this.notice("The call couldn't be answered.");
    } finally {
      if (this.answeringCallId === call.id) this.answeringCallId = null;
    }
  }

  /** Answers a waiting 2nd incoming call (putting the primary call on hold). */
  async answerSecondary(): Promise<ActionResult> {
    const waiting = this.secondary;
    const callId = this.secondaryEngineCallId;
    if (waiting?.state !== "incoming" || callId === null) {
      return { ok: false, error: "There's no waiting call to answer." };
    }
    try {
      await this.deps.backend.engine.request("answer", { callId });
      if (this.secondary?.id === waiting.id) this.promote("connecting");
      return { ok: true };
    } catch (error) {
      log.warn("call", `answer secondary failed: ${error instanceof Error ? error.message : String(error)}`);
      return { ok: false, error: "The waiting call couldn't be answered." };
    }
  }

  async declineSecondary(): Promise<void> {
    if (!this.secondary || this.secondaryEngineCallId === null) return;
    const target = this.secondary.id;
    this.secondaryEndedByUser = true;
    const callId = this.secondaryEngineCallId;
    await this.deps.backend.engine.request("hangup", { callId }).catch(() => {
      if (this.secondary?.id === target) this.finishSecondary({ text: "Call declined", failed: false });
    });
  }

  async swapCalls(): Promise<ActionResult> {
    if (!this.call || !this.secondary || this.secondary.state === "incoming") {
      return { ok: false, error: "No held call to swap." };
    }
    const target = this.secondary.id;
    try {
      await this.deps.backend.engine.request("swap");
      if (this.secondary?.id === target) this.promote("active");
      return { ok: true };
    } catch (error) {
      log.warn("call", `swap failed: ${error instanceof Error ? error.message : String(error)}`);
      return { ok: false, error: "Couldn't swap calls." };
    }
  }

  // The slot change can arrive via either call's event before the RPC reply.
  // Exchange identities, timers and history flags together, exactly once.
  private promote(state: CallState): void {
    if (!this.secondary) return;
    if (this.clearTimer) clearTimeout(this.clearTimer);
    this.clearTimer = null;
    const previous = this.call?.state === "ended" ? null : this.call;
    this.call = { ...this.secondary, state, held: false, muted: previous?.muted ?? this.secondary.muted };
    this.secondary = previous && { ...previous, held: true };
    [this.engineCallId, this.secondaryEngineCallId] = [this.secondaryEngineCallId, this.engineCallId];
    [this.endedByUser, this.secondaryEndedByUser] = [this.secondaryEndedByUser, this.endedByUser];
    this.deps.store.update({ call: this.call, secondaryCall: this.secondary });
    if (!previous && state === "incoming") this.deps.onIncoming(this.call);
  }

  /** Shows why an action failed on the call screen and returns it to the caller. */
  private notice(error: string): ActionResult {
    if (this.call) this.setCall({ ...this.call, notice: error });
    return { ok: false, error };
  }

  async hangup(): Promise<void> {
    if (!this.active) return;
    const call = this.call;
    const callId = this.engineCallId;
    this.endedByUser = true;
    const params = callId !== null ? { callId } : {};
    await this.deps.backend.engine.request("hangup", params).catch(() => {
      // The engine no longer knows the call; close it out locally.
      if (this.call?.id === call?.id) this.finish({ text: "Call ended", failed: false });
    });
  }

  async setMuted(muted: boolean): Promise<void> {
    if (!this.call || !this.active) return;
    const id = this.call.id;
    try {
      await this.deps.backend.engine.request("mute", { on: muted });
    } catch {
      if (this.call?.id === id) this.notice("Couldn’t change microphone mute.");
      return;
    }
    if (this.call?.id === id) this.setCall({ ...this.call, muted });
  }

  async setHold(held: boolean): Promise<void> {
    if (this.call?.state !== "active") return;
    const params = this.engineCallId !== null ? { callId: this.engineCallId, on: held } : { on: held };
    await this.deps.backend.engine.request("hold", params).catch(() => {});
  }

  async sendDtmf(digits: string): Promise<void> {
    if (this.call?.state !== "active" || !/^[0-9*#]{1,32}$/.test(digits)) return;
    const params = this.engineCallId !== null ? { callId: this.engineCallId, digits } : { digits };
    await this.deps.backend.engine.request("dtmf", params).catch(() => {});
  }

  /** Clears the "call ended" summary early. */
  dismiss(): void {
    if (this.call?.state === "ended") this.setCall(null);
  }

  handleEngineEvent(event: EngineEvent): void {
    if (event.event === "audioError") {
      log.warn("call", `engine audio error: ${event.error}`);
      if (this.active) {
        this.notice("Audio device error. Check your microphone and speaker in Settings.");
      }
      return;
    }
    if (event.event === "busyReject") {
      this.deps.history.add({
        kind: "missed",
        number: canonicalNumber(event.number),
        name: event.name,
        at: Date.now(),
        durationSec: 0,
        reason: "Called while you were on another call",
      });
      return;
    }
    if (event.event !== "call") return;

    if (this.secondary && !event.secondary && this.secondaryEngineCallId === event.callId) {
      this.promote(this.secondary.state);
    } else if (this.secondary && event.secondary && this.engineCallId === event.callId) {
      this.promote(this.secondary.state === "incoming" ? "connecting" : "active");
    }

    // Route secondary (call-waiting / held) call events cleanly without disturbing the primary call.
    if (event.secondary || (this.secondaryEngineCallId !== null && event.callId === this.secondaryEngineCallId)) {
      this.handleSecondaryEvent(event);
      return;
    }

    // Glare: an incoming call arrived from the engine before our pending dial
    // RPC got a callId. Adopt the real incoming call so dial's rejection won't
    // wipe out the ringing UI.
    const incomingGlare =
      this.call !== null &&
      this.call.direction === "outgoing" &&
      this.call.state === "dialing" &&
      this.engineCallId === null &&
      event.direction === "in" &&
      event.state !== "ended";

    if (!this.call || this.call.state === "ended" || incomingGlare) {
      if (event.direction !== "in" || event.state === "ended") return;
      const initialState = STATE_MAP[event.state];
      this.engineCallId = event.callId;
      this.endedByUser = false;
      log.info("call", `incoming call ${initialState} (engine id ${event.callId})`);
      this.setCall({
        id: randomUUID(),
        direction: "incoming",
        number: canonicalNumber(event.number),
        name: event.name,
        state: initialState,
        startedAt: Date.now(),
        answeredAt: initialState === "active" ? Date.now() : undefined,
        muted: event.muted,
        held: event.held,
        remoteHeld: event.remoteHeld,
        codec: event.codec ?? "",
        endReason: "",
        failed: false,
      });
      if (initialState === "incoming" && this.call) this.deps.onIncoming(this.call);
      return;
    }

    if (this.engineCallId !== null && event.callId !== this.engineCallId) return;
    if (event.state !== "ended") this.engineCallId = event.callId;

    if (event.state === "ended") {
      this.finishFromEngine(event);
      return;
    }

    const state = STATE_MAP[event.state];
    if (state !== this.call.state) {
      log.info("call", `${this.call.direction} call ${this.call.state} → ${state}`);
    }
    this.setCall({
      ...this.call,
      state,
      held: event.held,
      remoteHeld: event.remoteHeld,
      muted: event.muted,
      codec: event.codec ?? this.call.codec,
      answeredAt: state === "active" ? (this.call.answeredAt ?? Date.now()) : this.call.answeredAt,
    });
  }

  /** The engine went away (crashed, or was retired on purpose) with a call still up. */
  handleEngineStopped(outcome: { text: string; failed: boolean }): void {
    if (this.secondary) this.finishSecondary(outcome);
    if (this.active) this.finish(outcome);
  }

  private handleSecondaryEvent(event: EngineCallEvent): void {
    if (!this.secondary) {
      if (event.state === "ended") return;
      this.secondaryEngineCallId = event.callId;
      this.secondaryEndedByUser = false;
      this.setSecondary({
        id: randomUUID(),
        direction: event.direction === "in" ? "incoming" : "outgoing",
        number: canonicalNumber(event.number),
        name: event.name,
        state: STATE_MAP[event.state],
        startedAt: Date.now(),
        muted: false,
        held: event.held,
        remoteHeld: event.remoteHeld,
        codec: event.codec ?? "",
        endReason: "",
        failed: false,
      });
      return;
    }
    if (event.callId !== this.secondaryEngineCallId) return;
    if (event.state === "ended") {
      if (this.secondary.answeredAt) {
        this.finishSecondary({ text: "Call ended", failed: false });
      } else if (event.elsewhere) {
        this.finishSecondary({ text: "Answered on another device", failed: false, answeredElsewhere: true });
      } else {
        this.finishSecondary({
          text: this.secondaryEndedByUser ? "Call declined" : "Missed call",
          failed: false,
        });
      }
      return;
    }
    const state = STATE_MAP[event.state];
    this.setSecondary({
      ...this.secondary,
      state,
      held: event.held,
      remoteHeld: event.remoteHeld,
      codec: event.codec ?? this.secondary.codec,
      answeredAt: state === "active" ? (this.secondary.answeredAt ?? Date.now()) : this.secondary.answeredAt,
    });
  }

  private finishSecondary(outcome: { text: string; failed: boolean; answeredElsewhere?: boolean }): void {
    const call = this.secondary;
    if (!call) return;
    const durationSec = call.answeredAt ? Math.round((Date.now() - call.answeredAt) / 1000) : 0;
    const missed =
      call.direction === "incoming" && !call.answeredAt && !this.secondaryEndedByUser && !outcome.answeredElsewhere;
    this.deps.history.add({
      kind: missed ? "missed" : outcome.failed ? "failed" : call.direction,
      number: call.number,
      name: call.name,
      at: call.startedAt,
      durationSec,
      reason: call.answeredAt ? "" : outcome.text,
    });
    this.secondaryEngineCallId = null;
    this.secondaryEndedByUser = false;
    this.setSecondary(null);
  }

  private setSecondary(call: CallInfo | null): void {
    this.secondary = call;
    this.deps.store.update({ secondaryCall: call });
  }

  private finishFromEngine(event: EngineCallEvent): void {
    const call = this.call;
    if (!call) return;
    if (call.answeredAt) {
      this.finish({ text: "Call ended", failed: false });
    } else if (call.direction === "incoming" && event.elsewhere) {
      this.finish({ text: "Answered on another device", failed: false, answeredElsewhere: true });
    } else if (call.direction === "incoming") {
      this.finish({ text: this.endedByUser ? "Call declined" : "Missed call", failed: false });
    } else if (this.endedByUser) {
      this.finish({ text: "Call cancelled", failed: false });
    } else {
      log.info("call", `outgoing call ended: ${event.code} ${event.reason}`);
      this.finish(outgoingFailure(event.code));
    }
  }

  private finish(outcome: { text: string; failed: boolean; answeredElsewhere?: boolean }): void {
    const call = this.call;
    if (!call || call.state === "ended") return;
    const endedAt = Date.now();
    const durationSec = call.answeredAt ? Math.round((endedAt - call.answeredAt) / 1000) : 0;
    const missed =
      call.direction === "incoming" && !call.answeredAt && !this.endedByUser && !outcome.answeredElsewhere;

    this.deps.history.add({
      kind: missed ? "missed" : outcome.failed ? "failed" : call.direction,
      number: call.number,
      name: call.name,
      at: call.startedAt,
      durationSec,
      reason: call.answeredAt ? "" : outcome.text,
    });

    this.engineCallId = null;
    this.answeringCallId = null;
    const ended: CallInfo = {
      ...call,
      state: "ended",
      endedAt,
      endReason: outcome.text,
      failed: outcome.failed,
      held: false,
      remoteHeld: false,
    };
    this.setCall(ended);
    this.deps.onCallOver(ended);
    // Leave the outcome on screen briefly; a failure needs longer to read.
    this.clearTimer = setTimeout(() => this.dismiss(), outcome.failed ? 6000 : 2000);
  }

  private setCall(call: CallInfo | null): void {
    if (this.clearTimer) clearTimeout(this.clearTimer);
    this.clearTimer = null;
    this.call = call;
    this.deps.store.update({ call });
  }
}
