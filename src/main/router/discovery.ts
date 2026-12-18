import { execFile, spawn } from "node:child_process";
import dgram from "node:dgram";
import dns from "node:dns/promises";
import { isIPv4 } from "node:net";
import type { DiscoveryState, RouterSource } from "@shared/types";
import { log } from "../logger";
import { type RouterFailureCode, RouterHttpError, routerRequest } from "./http";
import { isPrivateIPv4 } from "./net";
import { ROUTER_HOSTNAME } from "./provisioning";

export type ProbeResult = { ok: true; server: string } | { ok: false; reason: string };

export interface DiscoveryDeps {
  /** IPv4 addresses for a host name, [] when it does not resolve. */
  resolve4(hostname: string): Promise<string[]>;
  /** The default IPv4 gateway, or null when there is none. */
  gateway4(): Promise<string | null>;
  /** Optional mDNS/Bonjour lookup for Jio router services (`_iduap._tcp`, `_wifiMeshAP._tcp`). */
  mdns?(): Promise<string[]>;
  /** Optional last-resort stock Jio router addresses to probe if DNS/gateway/mDNS all fail. */
  fallbacks?: readonly string[];
  /** Checks that the voice gateway answers on the provisioning port. */
  probe(address: string): Promise<ProbeResult>;
}

interface Candidate {
  address: string;
  source: RouterSource;
}

/**
 * Finds the router's voice gateway. Order: the user's override, then
 * jiofiber.local.html as the router's own DNS answers it, then the default
 * gateway. Requests always carry the jiofiber.local.html name even when the
 * address came from the gateway, the way `curl --resolve` would.
 */
export async function discoverRouter(deps: DiscoveryDeps, override = ""): Promise<DiscoveryState> {
  const candidates: Candidate[] = [];
  const add = (address: string, source: RouterSource) => {
    if (isPrivateIPv4(address) && !candidates.some((c) => c.address === address)) {
      candidates.push({ address, source });
    }
  };

  const manual = override.trim();
  if (manual !== "") {
    if (isIPv4(manual)) add(manual, "manual");
    else for (const address of await deps.resolve4(manual)) add(address, "manual");
    if (candidates.length === 0) {
      return {
        status: "not-found",
        reason: "The router address in Settings isn't a device on your local network.",
        tried: [manual],
      };
    }
  } else {
    for (const address of await deps.resolve4(ROUTER_HOSTNAME)) add(address, "dns");
    const gateway = await deps.gateway4();
    if (gateway) add(gateway, "gateway");
    if (candidates.length === 0 && !deps.mdns && !deps.fallbacks?.length) {
      return {
        status: "not-found",
        reason:
          "Couldn't find the router: its name didn't resolve and this computer has no default gateway. Check that you're connected to the Jio router's network.",
        tried: [],
      };
    }
  }

  let lastReason = "";
  const tryCandidates = async (list: Candidate[]): Promise<DiscoveryState | null> => {
    for (const candidate of list) {
      const result = await deps.probe(candidate.address);
      if (result.ok) {
        return { status: "found", router: { ...candidate, server: result.server } };
      }
      lastReason = result.reason;
    }
    return null;
  };

  const primary = await tryCandidates(candidates);
  if (primary) return primary;

  // Only invoke mDNS and stock-IP fallbacks when automatic DNS + gateway failed,
  // so healthy networks stay fast and manual overrides stay strictly scoped.
  if (manual === "") {
    const extra: Candidate[] = [];
    const addExtra = (address: string, source: RouterSource) => {
      if (
        isPrivateIPv4(address) &&
        !candidates.some((c) => c.address === address) &&
        !extra.some((c) => c.address === address)
      ) {
        const candidate = { address, source };
        candidates.push(candidate);
        extra.push(candidate);
      }
    };
    if (deps.mdns) {
      for (const address of await deps.mdns()) addExtra(address, "mdns");
    }
    const fromMdns = await tryCandidates(extra);
    if (fromMdns) return fromMdns;

    const fallbacks: Candidate[] = [];
    for (const address of deps.fallbacks ?? []) {
      if (isPrivateIPv4(address) && !candidates.some((c) => c.address === address)) {
        const candidate: Candidate = { address, source: "fallback" };
        candidates.push(candidate);
        fallbacks.push(candidate);
      }
    }
    const fromFallback = await tryCandidates(fallbacks);
    if (fromFallback) return fromFallback;
  }

  if (candidates.length === 0) {
    return {
      status: "not-found",
      reason:
        "Couldn't find the router: its name didn't resolve and this computer has no default gateway. Check that you're connected to the Jio router's network.",
      tried: [],
    };
  }
  return {
    status: "not-found",
    reason: lastReason || "No Jio router answered on this network.",
    tried: candidates.map((c) => c.address),
  };
}

const OWN_ROUTER_HINT =
  "If you use your own Wi-Fi router or mesh, connect to the Jio router's network, or enter its address in Settings.";

/** Why a candidate address isn't a usable Jio router, naming the address. */
export function probeFailure(address: string, code: RouterFailureCode): string {
  switch (code) {
    case "bad-certificate":
      return `The device at ${address} isn't a Jio router. ${OWN_ROUTER_HINT}`;
    case "refused":
      return `Something answered at ${address}, but no Jio calling service is running there. If the Jio router just restarted, wait a minute. ${OWN_ROUTER_HINT}`;
    case "timeout":
      return `Nothing answered at ${address}. If the Jio router just restarted, wait a minute and try again.`;
    case "unreachable":
    case "not-private":
      return `Couldn't reach ${address} from this computer.`;
    case "bad-reply":
      return `The device at ${address} sent a reply this app couldn't read.`;
    default: {
      const unhandled: never = code;
      return unhandled;
    }
  }
}

/** Non-mutating check: TLS handshake plus an HTTP HEAD, which the gateway answers with 501. */
export async function probeRouter(address: string): Promise<ProbeResult> {
  try {
    // Generous: a router that has just restarted takes 4–6 s to answer.
    const response = await routerRequest({ address, method: "HEAD", path: "/", timeoutMs: 10_000 });
    const server = response.headers.server;
    return { ok: true, server: typeof server === "string" ? server : "" };
  } catch (error) {
    log.warn("discovery", `probe of ${address} failed: ${error instanceof Error ? error.message : String(error)}`);
    if (error instanceof RouterHttpError) return { ok: false, reason: probeFailure(address, error.code) };
    return { ok: false, reason: `Couldn't reach ${address} from this computer.` };
  }
}

/**
 * Windows: ask the routing table directly. `default-gateway` shells out to
 * wmic, which recent Windows 11 releases no longer install.
 */
function windowsGateway(): Promise<string | null> {
  return new Promise((resolve) => {
    execFile(
      "powershell.exe",
      [
        "-NoProfile",
        "-NonInteractive",
        "-Command",
        "(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix 0.0.0.0/0 | Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1).NextHop",
      ],
      { windowsHide: true, timeout: 8000 },
      (error, stdout) => {
        const address = String(stdout).trim();
        resolve(!error && isIPv4(address) && address !== "0.0.0.0" ? address : null);
      },
    );
  });
}

/**
 * Official JioJoin discovers JioFiber/AirFiber units and Jio mesh APs via
 * Bonjour/mDNS (`_iduap._tcp` and `_wifiMeshAP._tcp`). On macOS `dns-sd` is
 * built into the OS, so we can resolve those services when custom DNS hides
 * `jiofiber.local.html`.
 */
const JIO_MDNS_SERVICES = ["_iduap._tcp", "_wifiMeshAP._tcp"] as const;
const STOCK_JIO_FALLBACKS = ["192.168.29.1", "192.168.31.1"] as const;

function runBriefCommand(cmd: string, args: string[], timeoutMs: number): Promise<string> {
  return new Promise((resolve) => {
    let out = "";
    const child = spawn(cmd, args, { stdio: ["ignore", "pipe", "ignore"] });
    const timer = setTimeout(() => child.kill(), timeoutMs);
    child.stdout?.setEncoding("utf8").on("data", (chunk: string) => {
      out += chunk;
    });
    child.once("error", () => {
      clearTimeout(timer);
      resolve(out);
    });
    child.once("close", () => {
      clearTimeout(timer);
      resolve(out);
    });
  });
}

async function macMdnsCandidates(): Promise<string[]> {
  if (process.platform !== "darwin") return [];
  const hosts = new Set<string>();
  await Promise.all(
    JIO_MDNS_SERVICES.map(async (service) => {
      const browse = await runBriefCommand("dns-sd", ["-B", service, "local."], 1200);
      const instances = new Set<string>();
      for (const line of browse.split(/\r?\n/)) {
        const match = /\bAdd\s+\d+\s+\d+\s+\S+\s+\S+\s+(.+)$/.exec(line);
        if (match?.[1]) instances.add(match[1].trim());
      }
      for (const instance of instances) {
        const lookup = await runBriefCommand("dns-sd", ["-L", instance, service, "local."], 1000);
        const target = /can be reached at\s+([^\s:]+)/i.exec(lookup)?.[1];
        if (target) hosts.add(target.replace(/\.$/, ""));
      }
    }),
  );
  const addresses: string[] = [];
  for (const host of hosts) {
    try {
      const records = await dns.lookup(host, { family: 4, all: true });
      for (const record of records) {
        if (isPrivateIPv4(record.address) && !addresses.includes(record.address)) {
          addresses.push(record.address);
        }
      }
    } catch {
      // Ignore unresolvable mDNS targets.
    }
  }
  return addresses;
}

/** Logs how long a discovery step took; slow steps are the usual cause of a slow start. */
async function timed<T>(label: string, run: () => Promise<T>): Promise<T> {
  const started = performance.now();
  try {
    return await run();
  } finally {
    log.info("discovery", `${label} took ${Math.round(performance.now() - started)} ms`);
  }
}

export const systemDiscoveryDeps: DiscoveryDeps = {
  resolve4: (hostname) =>
    timed("name lookup", async () => {
      try {
        const records = await dns.lookup(hostname, { family: 4, all: true });
        return records.map((record) => record.address);
      } catch {
        return [];
      }
    }),
  gateway4: () =>
    timed("gateway lookup", async () => {
      if (process.platform === "win32") {
        const address = await windowsGateway();
        if (address) return address;
      }
      try {
        const { gateway4async } = await import("default-gateway");
        return (await gateway4async()).gateway;
      } catch {
        return null;
      }
    }),
  mdns: () => timed("bonjour lookup", macMdnsCandidates),
  fallbacks: STOCK_JIO_FALLBACKS,
  probe: (address) => timed("router probe", () => probeRouter(address)),
};

/** The local IPv4 address this machine uses to reach the router. Sends nothing. */
export function localAddressFor(routerAddress: string): Promise<string> {
  return new Promise((resolve, reject) => {
    const socket = dgram.createSocket("udp4");
    socket.once("error", (error) => {
      socket.close();
      reject(error);
    });
    socket.connect(9, routerAddress, () => {
      const { address } = socket.address();
      socket.close();
      resolve(address);
    });
  });
}
