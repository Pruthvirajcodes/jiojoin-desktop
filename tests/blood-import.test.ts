import { createHash } from "node:crypto";
import { chmod, mkdtemp, realpath, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { expect, test } from "vitest";
import { copySignIn } from "../src/main/blood-import";

test.skipIf(process.platform === "win32")("only a matching native build receives the identifier over stdin", async () => {
  const dir = await realpath(await mkdtemp(join(tmpdir(), "sign-in-test-")));
  try {
    const path = join(dir, "JioJoin");
    const id = "02:00:00:00:00:01";
    const script = '#!/bin/sh\n[ "$#" = 1 ] && [ "$1" = --import ] && [ "$(cat)" = "02:00:00:00:00:01" ]\n';
    await writeFile(path, script);
    await chmod(path, 0o700);
    const sha = createHash("sha256").update(script).digest("hex");
    await expect(copySignIn(path, sha, id)).resolves.toBeUndefined();
    await expect(copySignIn(path, sha, "invalid")).rejects.toThrow("Missing");
    await expect(copySignIn(path, "a".repeat(64), id)).rejects.toThrow("mismatch");
    await symlink(path, join(dir, "alias"));
    await expect(copySignIn(join(dir, "alias"), sha, id)).rejects.toThrow("mismatch");
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
