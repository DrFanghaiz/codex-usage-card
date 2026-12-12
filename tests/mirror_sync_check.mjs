import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { readFile } from "node:fs/promises";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");

execFileSync(process.execPath, ["scripts/assemble_helper.mjs", "--check"], { cwd: root, stdio: "inherit" });

/** Project paths that must stay byte-identical to Skill-packaged copies. */
const mirrors = [
  ["native-patch/CodexNativeQuotaPatch.cs", "skills/codex-usage-card/assets/native-patch/CodexNativeQuotaPatch.cs"],
  ["native-patch/native_patch.js", "skills/codex-usage-card/assets/native-patch/native_patch.js"],
  ["scripts/configure_network.ps1", "skills/codex-usage-card/scripts/configure_network.ps1"],
  ["scripts/official_shortcuts.ps1", "skills/codex-usage-card/scripts/official_shortcuts.ps1"],
  ["scripts/doctor_usage_card.ps1", "skills/codex-usage-card/scripts/doctor.ps1"],
];

let failures = 0;
for (const [left, right] of mirrors) {
  const a = await readFile(resolve(root, left));
  const b = await readFile(resolve(root, right));
  if (Buffer.compare(a, b) !== 0) {
    failures += 1;
    console.error(
      `${left} must match ${right} byte-for-byte; copy the project file into the Skill path before release.`,
    );
  }
}

assert.equal(failures, 0, `mirror sync: ${failures} pair(s) drifted`);
console.log(`Verified ${mirrors.length} project/Skill mirror pairs.`);
