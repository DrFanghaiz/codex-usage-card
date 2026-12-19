import { readFile } from "node:fs/promises";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");

const helper = await readFile(resolve(root, "native-patch/CodexNativeQuotaPatch.cs"), "utf8");
const installer = await readFile(resolve(root, "install.ps1"), "utf8");
const readme = await readFile(resolve(root, "README.md"), "utf8");

const core = await readFile(resolve(root, "native-patch/helper/CodexNativeQuotaPatch.Core.cs"), "utf8");
const productVersion = /\bconst string ProductVersion = "(\d+\.\d+\.\d+)";/;
const product = helper.match(productVersion)?.[1];
const coreProduct = core.match(productVersion)?.[1];
const releaseTag = installer.match(/\$releaseTag = 'v(\d+\.\d+\.\d+(?:-dev)?)'/)?.[1];
const expectedSha = installer.match(/\$expectedSha256 = '([0-9A-F]{64})'/)?.[1];
const readmeInstall = readme.match(
  /raw\.githubusercontent\.com\/DrFanghaiz\/codex-usage-card\/v(\d+\.\d+\.\d+)\/install\.ps1/,
)?.[1];
const readmeBanner = readme.match(/以下安装命令对应 v(\d+\.\d+\.\d+)/)?.[1];
// The changelog lists the newest release first, so its first `## vX.Y.Z` heading is the latest.
const readmeChangelog = readme.match(/^## v(\d+\.\d+\.\d+)(?:\s|$)/m)?.[1];

const failures = [];
if (!coreProduct || coreProduct !== product) failures.push("Core ProductVersion must match the generated Helper source");
if (!product) failures.push("Missing ProductVersion in native-patch/CodexNativeQuotaPatch.cs");
if (!releaseTag) failures.push("Missing $releaseTag in install.ps1");
if (!expectedSha) failures.push("Missing $expectedSha256 in install.ps1");
if (!readmeInstall) failures.push("Missing tagged install.ps1 URL in README.md");
if (!readmeBanner) failures.push("Missing '以下安装命令对应 vX.Y.Z' line in README.md");
if (!readmeChangelog) failures.push("Missing '## vX.Y.Z' changelog heading in README.md");
if (product && releaseTag && product !== releaseTag.replace(/-dev$/, "")) {
  failures.push(`ProductVersion ${product} disagrees with install.ps1 releaseTag v${releaseTag}`);
}
if (product && readmeInstall && product !== readmeInstall) {
  failures.push(`ProductVersion ${product} disagrees with README install URL tag v${readmeInstall}`);
}
if (product && readmeBanner && product !== readmeBanner) {
  failures.push(`ProductVersion ${product} disagrees with README install banner v${readmeBanner}`);
}
if (product && readmeChangelog && product !== readmeChangelog) {
  failures.push(`ProductVersion ${product} disagrees with latest README changelog heading v${readmeChangelog}`);
}

if (releaseTag && expectedSha) {
  const releaseDocPath = `docs/releases/v${releaseTag}.md`;
  let releaseDoc;
  try {
    releaseDoc = await readFile(resolve(root, releaseDocPath), "utf8");
  } catch {
    failures.push(`Missing ${releaseDocPath} for ProductVersion ${product}`);
    releaseDoc = "";
  }
  if (releaseDoc && !releaseDoc.includes(`/codex-usage-card/v${releaseTag}/install.ps1`)) {
    failures.push(`${releaseDocPath} has no matching tagged installation command`);
  }
  const docSha = releaseDoc.match(/SHA-256[^\nA-F]*`([0-9A-F]{64})`/i)?.[1]?.toUpperCase();
  if (releaseDoc && !docSha) {
    failures.push(`${releaseDocPath} has no SHA-256 archive hash`);
  } else if (docSha && docSha !== expectedSha) {
    failures.push(`install.ps1 expectedSha256 disagrees with ${releaseDocPath}`);
  }
}

if (failures.length) {
  for (const failure of failures) console.error(failure);
  process.exit(1);
}

console.log(`Verified release pins agree on v${releaseTag}.`);
