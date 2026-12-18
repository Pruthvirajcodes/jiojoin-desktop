import { describe, expect, it } from "vitest";
import {
  parseAccountCapabilities,
  parseBlockedContacts,
  parseCallWaitingReply,
  parseOntDetails,
  parseSrvReachability,
} from "../src/main/router/status";

describe("router ONT status and 7443 controls", () => {
  it("extracts non-PII router health fields and drops serial numbers", () => {
    const parsed = parseOntDetails(
      JSON.stringify({
        Plat: "broadcom",
        ModelNum: "JIDU6J11",
        SwVersion: "R3.2.6",
        serNmb: "SECRET-SERIAL-12345",
        JFVRegStatus: "True",
        IPv6Available: "Yes",
        JFVVer: "1.5.5",
      }),
    );
    expect(parsed).toEqual({
      model: "JIDU6J11",
      firmware: "R3.2.6",
      juiceVersion: "1.5.5",
      imsRegistered: true,
      ipv6Available: true,
    });
    expect(JSON.stringify(parsed)).not.toContain("SECRET-SERIAL");
  });

  it("extracts non-PII router feature flags and drops subscriber identity fields", () => {
    const caps = parseAccountCapabilities(
      JSON.stringify({
        imsi: "405864000000000",
        msisdn: "+912212345678",
        mac_address: "aa:bb:cc:dd:ee:ff",
        SerialNumber: "SECRET-SN",
        CentralizedCallWaiting: "true",
        CentralizedCallBlocking: "true",
        VoiceMailSupport: "true",
      }),
    );
    expect(caps).toEqual({
      callWaiting: true,
      callBlocking: true,
      voicemail: true,
      sms: false,
    });
    expect(JSON.stringify(caps)).not.toContain("405864");
    expect(JSON.stringify(caps)).not.toContain("SECRET-SN");
  });

  it("parses reachability, call waiting status, and blocked contacts", () => {
    expect(
      parseSrvReachability(JSON.stringify({ PcscfReachability: "Reachable", CCSReachability: "Fail_DNSErr" })),
    ).toEqual({ pcscf: "Reachable", ccs: "Fail_DNSErr" });
    expect(parseCallWaitingReply(JSON.stringify({ callWaitingstatus: "true" }))).toBe(true);
    expect(parseCallWaitingReply(JSON.stringify({ CallWaitingStatus: "false" }))).toBe(false);
    expect(parseBlockedContacts(JSON.stringify({ blockedList: ["+919876543210", "01122334455"] }))).toEqual([
      "+919876543210",
      "01122334455",
    ]);
  });

  it("handles offline IMS status and malformed replies cleanly", () => {
    expect(parseOntDetails(JSON.stringify({ JFVRegStatus: "False", IPv6Available: "No" }))).toEqual({
      model: "",
      firmware: "",
      juiceVersion: "",
      imsRegistered: false,
      ipv6Available: false,
    });
    expect(parseOntDetails("not json")).toBeNull();
    expect(parseOntDetails("{}")).toBeNull();
  });
});
