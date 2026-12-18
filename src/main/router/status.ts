import type { RouterOntStatus } from "@shared/types";
import { routerMgmtRequest } from "./http";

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
  const bool = (value: unknown): boolean | null => {
    if (typeof value === "boolean") return value;
    if (typeof value === "string") {
      if (/^(true|yes|1)$/i.test(value.trim())) return true;
      if (/^(false|no|0)$/i.test(value.trim())) return false;
    }
    return null;
  };
  const model = str("ModelNum");
  const firmware = str("SwVersion");
  const juiceVersion = str("JFVVer");
  const imsRegistered = bool(obj.JFVRegStatus);
  const ipv6Available = bool(obj.IPv6Available);
  if (!model && !firmware && !juiceVersion && imsRegistered === null && ipv6Available === null) {
    return null;
  }
  return { model, firmware, juiceVersion, imsRegistered, ipv6Available };
}

/**
 * Best-effort read-only check of the router's voice-gateway status on HTTPS 7443.
 * Returns null if the router does not expose port 7443 or does not answer quickly.
 */
export async function fetchOntStatus(address: string, timeoutMs = 3_000): Promise<RouterOntStatus | null> {
  try {
    const response = await routerMgmtRequest({
      address,
      method: "GET",
      path: "/getONTDetails",
      timeoutMs,
    });
    if (response.status !== 200) return null;
    return parseOntDetails(response.body);
  } catch {
    return null;
  }
}
