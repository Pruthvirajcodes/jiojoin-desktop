import { existsSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { EngineProcess } from "../src/main/engine/process";

const binary =
  process.env.JIOJOIN_ENGINE_PATH ??
  join(
    import.meta.dirname,
    "..",
    "engine",
    "dist",
    `${process.platform}-${process.arch}`,
    process.platform === "win32" ? "jiojoin-engine.exe" : "jiojoin-engine",
  );

describe.skipIf(!existsSync(binary))("EngineProcess lifecycle", () => {
  it("supersedes overlapping starts cleanly and awaits in-flight stops", async () => {
    process.env.JIOJOIN_ENGINE_NULL_AUDIO = "1";
    const engine = new EngineProcess(binary);
    try {
      await engine.start();
      const first = engine.start().catch((err) => err as Error);
      const second = engine.start();
      const [firstOutcome, secondOutcome] = await Promise.all([first, second]);
      expect(firstOutcome).toBeInstanceOf(Error);
      expect(secondOutcome.protocol).toBe(1);
      expect(engine.running).toBe(true);

      // Concurrent stops both wait for the same child to exit cleanly.
      await Promise.all([engine.stop(), engine.stop()]);
      expect(engine.running).toBe(false);
    } finally {
      await engine.stop();
    }
  });
});
