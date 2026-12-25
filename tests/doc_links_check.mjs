import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync } from "node:fs";
import { readFile } from "node:fs/promises";
import { dirname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
// Include new release notes, but never read ignored machine-specific reports.
const files = execFileSync("git", ["ls-files", "-co", "--exclude-standard", "-z", "--", "*.md"],
  { cwd: root, encoding: "utf8" }).split("\0").filter(Boolean).map(file => join(root, file));

let checked = 0;
const broken = [];
for (const file of files) {
  const text = await readFile(file, "utf8");
  const lines = text.split(/\r?\n/);
  let inFence = false;
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (/^\s*```/.test(line)) {
      inFence = !inFence;
      continue;
    }
    if (inFence) continue;
    const cleaned = line.replace(/`[^`]*`/g, "");
    for (const match of cleaned.matchAll(/!?\[[^\]]*\]\(([^)\s]+)(?:\s+"[^"]*")?\)/g)) {
      const target = match[1];
      if (/^(https?:|mailto:|#|file:|data:)/i.test(target)) continue;
      checked++;
      const rel = target.split("#")[0];
      if (!rel) continue;
      const resolved = resolve(dirname(file), decodeURIComponent(rel));
      if (!existsSync(resolved)) {
        broken.push(`${relative(root, file).replaceAll("\\", "/")}:${i + 1} -> ${target}`);
      }
    }
  }
}

if (broken.length > 0) {
  for (const item of broken) console.error(`Broken relative link: ${item}`);
}
assert.equal(broken.length, 0, `Found ${broken.length} broken Markdown relative link(s).`);
console.log(`Verified ${checked} Markdown relative links across ${files.length} files.`);
