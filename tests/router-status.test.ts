import { describe, expect, it } from "vitest";
import { parseOntDetails } from "../src/main/router/status";

describe("router ONT status (port 7443)", () => {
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
