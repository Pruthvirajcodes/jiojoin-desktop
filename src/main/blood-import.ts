import { spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { readFile, realpath } from "node:fs/promises";

export const bloodPath = "/Applications/JioJoin Blood.app/Contents/MacOS/JioJoin";

// The identifier grants access to the line. Never send it to a user-selected
// executable, the shell, argv, logs, the clipboard or a temporary file.
export async function copySignIn(executable: string, digest: string, deviceId: string): Promise<void> {
  if (!/^([a-f0-9]{2}:){5}[a-f0-9]{2}$/i.test(deviceId) || !/^[a-f0-9]{64}$/.test(digest)) {
    throw new Error("Missing sign-in or release information");
  }
  if ((await realpath(executable)) !== executable ||
      createHash("sha256").update(await readFile(executable)).digest("hex") !== digest) {
    throw new Error("Blood build mismatch");
  }
  await new Promise<void>((resolve, reject) => {
    const child = spawn(executable, ["--import"], {
      stdio: ["pipe", "ignore", "ignore"],
      timeout: 90_000,
      env: { HOME: process.env.HOME, PATH: "/usr/bin:/bin" },
    });
    child.once("error", reject);
    child.once("close", (code) => code === 0 ? resolve() : reject(new Error("Import failed")));
    child.stdin.once("error", reject);
    child.stdin.end(deviceId);
  });
}
