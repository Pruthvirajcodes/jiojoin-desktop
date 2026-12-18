import type { RouterCapabilities, RouterOntStatus, RouterReachability } from "@shared/types";
import { routerMgmtRequest } from "./http";

function parseBool(value: unknown): boolean | null {
  if (typeof value === "boolean") return value;
  if (typeof value === "string") {
    if (/^(true|yes|1)$/i.test(value.trim())) return true;
    if (/^(false|no|0)$/i.test(value.trim())) return false;
  }
  return null;
}

/**
 * Parses the router's `/getONTDetails` JSON reply (HTTPS port 7443) and keeps
 * only non-identifying fields. Serial numbers and subscriber identifiers are
 * dropped before the object leaves this function.
 */
export function parseOntDetails(body: string): RouterOntStatus | null {
  let raw: unknown;
  try {
    raw = JSON.parse(body);
  } catch {
    return null;
  }
  if (typeof raw !== "object" || raw === null) return null;
  const obj = raw as Record<string, unknown>;
  const str = (key: string) => (typeof obj[key] === "string" ? obj[key].trim() : "");
  const model = str("ModelNum");
  const firmware = str("SwVersion");
  const juiceVersion = str("JFVVer");
  const imsRegistered = parseBool(obj.JFVRegStatus);
  const ipv6Available = parseBool(obj.IPv6Available);
  if (!model && !firmware && !juiceVersion && imsRegistered === null && ipv6Available === null) {
    return null;
  }
  return { model, firmware, juiceVersion, imsRegistered, ipv6Available };
}

/**
 * Parses non-PII capability flags from `/request_account` (HTTPS 7443).
 * Subscriber identity fields (`imsi`, `msisdn`, `mac_address`, `SerialNumber`,
 * `extn_mac_address`) are intentionally ignored.
 */
export function parseAccountCapabilities(body: string): RouterCapabilities | null {
  let raw: unknown;
  try {
    raw = JSON.parse(body);
  } catch {
    return null;
  }
  if (typeof raw !== "object" || raw === null) return null;
  const obj = raw as Record<string, unknown>;
  const flag = (key: string) => parseBool(obj[key]) === true;
  if (
    obj.CentralizedCallWaiting === undefined &&
    obj.CentralizedCallBlocking === undefined &&
    obj.VoiceMailSupport === undefined &&
    obj.SmsSupport === undefined
  ) {
    return null;
  }
  return {
    callWaiting: flag("CentralizedCallWaiting"),
    callBlocking: flag("CentralizedCallBlocking"),
    voicemail: flag("VoiceMailSupport"),
    sms: flag("SmsSupport"),
  };
}

/** Parses non-PII reachability diagnostics from `/getSrvReachabilityDetails` (HTTPS 7443). */
export function parseSrvReachability(body: string): RouterReachability | null {
  let raw: unknown;
  try {
    raw = JSON.parse(body);
  } catch {
    return null;
  }
  if (typeof raw !== "object" || raw === null) return null;
  const obj = raw as Record<string, unknown>;
  const pcscf = typeof obj.PcscfReachability === "string" ? obj.PcscfReachability.trim() : "";
  const ccs = typeof obj.CCSReachability === "string" ? obj.CCSReachability.trim() : "";
  if (!pcscf && !ccs) return null;
  return { pcscf, ccs };
}

/** Parses `/callWaiting/?get` or `/callWaiting/?set=...` replies. */
export function parseCallWaitingReply(body: string): boolean | null {
  let raw: unknown;
  try {
    raw = JSON.parse(body);
  } catch {
    return null;
  }
  if (typeof raw !== "object" || raw === null) return null;
  for (const [key, value] of Object.entries(raw as Record<string, unknown>)) {
    if (key.toLowerCase() === "callwaitingstatus") return parseBool(value);
  }
  return null;
}

/** Parses `/blockContact?operation=get` replies into a clean list of phone strings. */
export function parseBlockedContacts(body: string): string[] {
  let raw: unknown;
  try {
    raw = JSON.parse(body);
  } catch {
    return [];
  }
  const seen = new Set<string>();
  const collect = (node: unknown) => {
    if (typeof node === "string") {
      const cleaned = node.trim();
      if (/^[+\d][\d\s-]{2,20}$/.test(cleaned)) seen.add(cleaned);
    } else if (Array.isArray(node)) {
      for (const item of node) collect(item);
    } else if (typeof node === "object" && node !== null) {
      for (const value of Object.values(node as Record<string, unknown>)) collect(value);
    }
  };
  collect(raw);
  return [...seen];
}

/**
 * Best-effort read-only check of the router's voice-gateway status on HTTPS 7443.
 * Returns null if the router does not expose port 7443 or does not answer quickly.
 */
export async function fetchOntStatus(address: string, timeoutMs = 3_000): Promise<RouterOntStatus | null> {
  const [ontRes, capRes, reachRes] = await Promise.all([
    routerMgmtRequest({ address, method: "GET", path: "/getONTDetails", timeoutMs }).catch(() => null),
    routerMgmtRequest({ address, method: "GET", path: "/request_account", timeoutMs }).catch(() => null),
    routerMgmtRequest({ address, method: "GET", path: "/getSrvReachabilityDetails", timeoutMs }).catch(() => null),
  ]);
  const base = ontRes?.status === 200 ? parseOntDetails(ontRes.body) : null;
  if (!base) return null;
  const capabilities = capRes?.status === 200 ? (parseAccountCapabilities(capRes.body) ?? undefined) : undefined;
  const reachability = reachRes?.status === 200 ? (parseSrvReachability(reachRes.body) ?? undefined) : undefined;
  return { ...base, capabilities, reachability };
}

export async function getRouterCallWaiting(
  address: string,
  deviceId: string,
): Promise<{ ok: true; enabled: boolean } | { ok: false; error: string }> {
  try {
    const res = await routerMgmtRequest({
      address,
      method: "GET",
      path: "/callWaiting/?get",
      headers: { "X-MacAddress": deviceId },
      timeoutMs: 8_000,
    });
    if (res.status !== 200) return { ok: false, error: `Router call waiting unavailable (HTTP ${res.status}).` };
    const enabled = parseCallWaitingReply(res.body);
    if (enabled === null) return { ok: false, error: "Couldn't read call waiting status from the router." };
    return { ok: true, enabled };
  } catch {
    return { ok: false, error: "Couldn't reach the router's call waiting service." };
  }
}

export async function setRouterCallWaiting(
  address: string,
  deviceId: string,
  enabled: boolean,
): Promise<{ ok: true; enabled: boolean } | { ok: false; error: string }> {
  try {
    const res = await routerMgmtRequest({
      address,
      method: "GET",
      path: `/callWaiting/?set=${enabled ? "true" : "false"}`,
      headers: { "X-MacAddress": deviceId },
      timeoutMs: 8_000,
    });
    if (res.status !== 200) return { ok: false, error: `Router refused call waiting change (HTTP ${res.status}).` };
    const parsed = parseCallWaitingReply(res.body);
    return { ok: true, enabled: parsed ?? enabled };
  } catch {
    return { ok: false, error: "Couldn't update call waiting on the router." };
  }
}

export async function listRouterBlockedContacts(
  address: string,
  deviceId: string,
): Promise<{ ok: true; contacts: string[] } | { ok: false; error: string }> {
  try {
    const res = await routerMgmtRequest({
      address,
      method: "GET",
      path: "/blockContact?operation=get",
      headers: { "X-MacAddress": deviceId },
      timeoutMs: 8_000,
    });
    if (res.status !== 200) return { ok: false, error: `Router call blocking unavailable (HTTP ${res.status}).` };
    return { ok: true, contacts: parseBlockedContacts(res.body) };
  } catch {
    return { ok: false, error: "Couldn't reach the router's call blocking list." };
  }
}

export async function mutateRouterBlockedContact(
  address: string,
  deviceId: string,
  operation: "add" | "del",
  contact: string,
): Promise<{ ok: boolean; error?: string }> {
  const digits = contact.replace(/[^\d+]/g, "");
  if (!/^\+?\d{3,16}$/.test(digits)) return { ok: false, error: "Enter a valid phone number." };
  try {
    const res = await routerMgmtRequest({
      address,
      method: "GET",
      path: `/blockContact?operation=${operation}&contact=${encodeURIComponent(digits)}`,
      headers: { "X-MacAddress": deviceId },
      timeoutMs: 8_000,
    });
    if (res.status !== 200) {
      return { ok: false, error: `Router refused the change (HTTP ${res.status}).` };
    }
    return { ok: true };
  } catch {
    return { ok: false, error: "Couldn't update blocked numbers on the router." };
  }
}
