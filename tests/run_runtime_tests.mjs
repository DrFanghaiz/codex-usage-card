import { spawnSync } from "node:child_process";
import { readdirSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const dir = resolve(dirname(fileURLToPath(import.meta.url)), "runtime");
const files = readdirSync(dir).filter(name => name.endsWith(".test.cjs")).sort().map(name => resolve(dir, name));
if (files.length === 0) throw new Error(`No *.test.cjs files found in ${dir}`);
const result = spawnSync(process.execPath, ["--test", ...process.argv.slice(2), ...files], { stdio: "inherit" });
process.exit(result.status ?? 1);
