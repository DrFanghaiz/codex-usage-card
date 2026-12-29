# 更新清单签名与多线路回退说明

本文档说明 Codex Usage Card 的更新元信息回退链路、签名清单格式、本地状态分文件存储、发布前信任根配置与验收步骤。

## 1. 更新检查与信任边界

- **独立检查与单次合并**：后台助手独立于 Plus/Pro 套餐、单人/多人同步或窗口开关执行更新检查；手动点击、后台定时、必更提示及多窗口并发触发共享同一进行中的检查请求（手动检查保留 10 秒防抖）。
- **元信息仅官方 GitHub**：
  1. 主线路：官方 GitHub API（`api.github.com/repos/DrFanghaiz/codex-usage-card/releases/latest` 及 `tags/required-policy`）。
  2. 回退 1：官方 Raw 独立更新分支（`raw.githubusercontent.com/DrFanghaiz/codex-usage-card/update-manifest/update-manifest.json`）。
  3. 回退 2：官方 Releases 固定策略附件（`github.com/DrFanghaiz/codex-usage-card/releases/download/required-policy/codex-usage-card.update-manifest.json`）。
  - 整轮检查共用 25 秒预算。若两条线路都有有效清单，采用较高修订号。同一修订号对应不同内容时停止安装。
- **第三方加速代理边界**：
  - 第三方加速代理仅可用于**公开必更提示**和 **ZIP 安装包**下载（仅当线路为 `auto` 或 `proxy`）。
  - 选择「仅 GitHub」（`direct`）后，向第三方加速站发出的请求数严格为 0，在配置锁定、损坏、超大、未知版本、删除或重启后也不会回退为 `auto`。
  - 发布元信息、签名清单、`install.ps1` 以及签名回退后的必更标记直连复核**绝不经过第三方加速代理**。
- **安装授权与必更撤回**：
  - 最新普通版（`latest`）与最低必更版（`minimumRequired`）可以不同。
  - 若存在可信来源冲突、清单回滚、过期、验签失败、密钥撤销、缺少校验摘要或本地状态不可写，均禁止安装。
  - 通过签名清单回退路径触发**自动安装**前，助手会直连 `github.com` 核验目标正式版的 `codex-usage-card.required-update.txt` 仍存在且内容匹配；若已撤回（404）或复核失败，立即降级为只读，不执行自动安装。

## 2. 签名清单格式

外层签名信封（`codex-usage-card.signed-manifest.v1`）：

```json
{
  "schema": "codex-usage-card.signed-manifest.v1",
  "payloadBase64": "<UTF-8 JSON payload 的 Base64>",
  "signatures": [
    {
      "keyId": "release-key-2026-01",
      "algorithm": "ECDSA-P256-SHA256",
      "signatureBase64": "<64 字节 IEEE P1363 签名的 Base64>"
    }
  ]
}
```

内层清单负载（`codex-usage-card.update-manifest.v1`）：

- `schema`：固定 `"codex-usage-card.update-manifest.v1"`
- `schemaVersion`：固定 `1`
- `revision`：严格单调递增正整数（持久化在 `update-policy.json`，跨重启拦截回滚与同 revision 冲突）
- `publishedAt` / `notBefore` / `expiresAt`：UTC ISO-8601 时间戳（有效期最长 90 天）
- `latest`：`version`、`releaseUrl`、`archiveSha256`（实测 ZIP、GitHub API 摘要与 `install.ps1` pin 三方一致）、`installerSha256`、`required`
- `minimumRequired`：`null` 或独立最低必更对象（字段同上，且 `version <= latest.version`）

## 3. 本地状态分文件存储与重试策略

位于 `%LOCALAPPDATA%\CodexUsageCard\native-patch\`：

- `release-state.json`：最近一次成功确认的版本信息
- `update-failure.json`：尝试时间、提示时间、连续失败次数、服务端限流截止时间与脱敏诊断
- `update-policy.json`：单调 `manifestRevision`、清单摘要与当前必更策略
- `self-update-status.json`：安装包下载与安装任务状态

当状态目录不可写时，允许受内存防抖/退避保护的**只读版本查询**，但禁止一切自动或手动安装。失败退避按 `2 / 5 / 15 / 30` 分钟递增，服务端返回 `429` / `403` 限流时尊重 `Retry-After` / `X-RateLimit-Reset`；正常成功每 1 小时检查一次，公开必更提示每 5 分钟检查一次；传输类失败后网络恢复会触发一次补检（不绕过服务端限流窗口）。

## 4. 发布前信任根配置与密钥轮换/撤销

Helper 内置公钥 `release-key-2026-01`，有效期至 2028-12-29 00:00 UTC。SPKI 的 SHA-256 指纹为 `509637F461E7E644A5266A0F3C5905A1725E52B2765AACB2EC6A8AB369189D78`。客户端不接受清单自带的公钥。测试使用独立临时密钥，不能依赖维护者本机的私钥。客户端升级并收到有效的已发布清单后，才能使用备用线路。

### 4.1 本机签名和独立恢复

使用 Windows PowerShell 7.4 或更高版本。日常签名密钥由当前 Windows 用户的 DPAPI 保护，保存在 `%LOCALAPPDATA%\CodexUsageCard-Signing\<KeyId>`。同一用户下运行的程序可以调用 DPAPI，因此只在受信任的本地代码上签名。不要把整个目录放进仓库或同步盘。签名脚本不会把解密后的私钥写入临时文件。

首次配置或轮换时才执行 Initialize，已有密钥不会被覆盖。下面的路径请替换为实际的离线介质路径。

```powershell
$id = 'release-key-2026-01'
$backup = "<离线介质>\$id.p8"
./scripts/manifest_key.ps1 -Action Initialize -KeyId $id -BackupPath $backup
./scripts/manifest_key.ps1 -Action TestBackup -KeyId $id -BackupPath $backup
```

备份是单独加密的 PKCS#8 文件。请在本地私密终端运行 `./scripts/manifest_key.ps1 -Action ShowRecoveryCode -KeyId release-key-2026-01`，把恢复码存入独立的密码管理器。不要录屏、重定向或发送给助手。把 `.p8` 复制到离线介质后，用 TestBackup 验证介质上的文件，再断开介质。仅保存本机的 recovery.dpapi 无法在 Windows 用户配置丢失后恢复。

换机时从可信版本的源码取得对应的 SPKI 公钥，运行下列命令，在本地提示中输入恢复码。恢复工具会校验密钥后再为新用户重新加密。

```powershell
./scripts/manifest_key.ps1 -Action Restore -KeyId $id -BackupPath $backup -ExpectedPublicKey '<原公钥 Base64>'
```

### 4.2 将受信公钥编入 Helper

在 [native-patch/helper/ReleaseUpdates.cs](../native-patch/helper/ReleaseUpdates.cs) 的 `TrustedManifestKeys` 中填入正式公钥。内置密钥的撤销随新 Helper 生效，已安装的旧版本不会自动取得新的密钥列表。

```csharp
private static readonly TrustedManifestKey[] TrustedManifestKeys = new[] {
    new TrustedManifestKey(
        "release-key-2026-01",
        "ECDSA-P256-SHA256",
        "<91 字节 X.509 SPKI Base64>",
        new DateTimeOffset(2026, 12, 28, 0, 0, 0, TimeSpan.Zero),
        new DateTimeOffset(2028, 12, 29, 0, 0, 0, TimeSpan.Zero),
        revoked: false)
};
```

轮换密钥时：先将新公钥加入 `TrustedManifestKeys` 发布过渡版本，使用 `scripts/update_manifest.ps1 -Action Sign -AppendSignature` 对同一清单双签；待旧版淘汰或需吊销旧密钥时，将旧密钥项设为 `revoked: true` 并仅用新密钥签发更高 `revision` 清单。

## 5. 发布、必更与撤回命令（含 `-WhatIf`）

日常签名打包使用以下入口。仅在准备真实新版本时执行，会修改版本和安装器锁定值，但不会提交、上传或执行安装。输出目录应为本次打包新建。签名完成后，脚本使用本次编译的 Helper 内置公钥再验一次，检查通过才输出签名清单。

```powershell
$id = 'release-key-2026-01'
$public = (Get-Content -Raw "$env:LOCALAPPDATA\CodexUsageCard-Signing\$id\public.txt").Trim()
$dist = Join-Path $env:TEMP ("usage-release-" + [guid]::NewGuid())
./scripts/release.ps1 -Version '<新版本>' -UpdatePins -OutputDir $dist -SignManifest -ManifestRequired
$signed = Join-Path $dist 'codex-usage-card.update-manifest.json'
# 在对应正式版及 ZIP 已上传后，先演练，再按发布授权去掉 -WhatIf。
./scripts/require_update.ps1 -SignedManifestPath $signed -PublicKeySpkiBase64 $public -WhatIf
```

初次打包的修订号默认使用 UTC Unix 秒。后续可指定 `-PreviousManifestPath`，按前一份清单递增。清单默认有效期 30 天，过期前需重新签发，续期应沿用已发布 ZIP 与标签脚本的原始字节。切勿重新打包同一已发布版本。需要保留不同的最低必更版本或使用离线密钥时，使用下面的分步方式。

```powershell
# 1. 生成必更清单。普通版去掉 -LatestRequired，若仍有最低版本则另填 -MinimumVersion 及其制品。
./scripts/update_manifest.ps1 -Action Generate `
  -LatestVersion 'v3.7.15' `
  -LatestRequired `
  -LatestArchivePath '<zip>' `
  -LatestInstallerPath 'install.ps1' `
  -PreviousManifestPath '<prev-manifest.json>' `
  -OutputPath '<unsigned.json>'

# 2. 离线签名（支持 -AppendSignature 双签轮换）
./scripts/update_manifest.ps1 -Action Sign `
  -ManifestPath '<unsigned.json>' `
  -PrivateKeyPath '<offline-key.pem>' `
  -KeyId 'release-key-2026-01' `
  -OutputPath '<update-manifest.json>'

# 3. 离线验签
./scripts/update_manifest.ps1 -Action Verify `
  -SignedManifestPath '<update-manifest.json>' `
  -PublicKeySpkiBase64 '<spki-base64>'

# 4. 双线路发布并读回核验（先加 -WhatIf 演练）
./scripts/update_manifest.ps1 -Action Publish `
  -SignedManifestPath '<update-manifest.json>' `
  -PublicKeySpkiBase64 '<spki-base64>' -WhatIf

# 5. 标记必更并同步双线路清单（协调旧版 required-policy 与新签名清单）
./scripts/require_update.ps1 -SignedManifestPath '<update-manifest.json>' `
  -PublicKeySpkiBase64 '<spki-base64>' -WhatIf

# 6. 撤回必更（先删目标正式版标记与 required-policy 指针，再发布撤回后的高 revision 清单）
./scripts/require_update.ps1 -Withdraw -ExistingTag 'v3.7.15' `
  -SignedManifestPath '<withdrawn-manifest.json>' -PublicKeySpkiBase64 '<spki-base64>' -WhatIf
```

初次生成时省略 `-PreviousManifestPath`。后续使用上次发布的清单递增修订号。验签、双线路发布及涉及签名清单的必更操作都需要显式提供受信公钥。正式必更脚本先发布并读回两份清单，再设置旧客户端识别的标记。撤回时若指针已指向其他版本，脚本保留该指针并报告冲突。

## 6. 发布前验收清单

1. 运行 `./scripts/sync_and_verify.ps1`，确认双份源码与可执行文件镜像一致且编译零警告。
2. 运行 `./scripts/test_all.ps1`，确认零失败、零跳过（含 `update_manifest_and_diagnostics_regressions`、`release_update_regressions`、`self_update_regressions`、`test:runtime` 与 `test:doc-links`）。
3. 核验 `scripts/update_manifest.ps1 -Action Verify` 对待发布签名清单验签通过，且 `archiveSha256` 与正式 Release API 摘要、标签 `install.ps1` 的 `$expectedSha256` 及实测 ZIP 摘要三者一致。
4. 正式发布后确认双线路读回一致，且在设置页「运行自检 → 复制诊断」中更新专项无路径或凭据泄漏。
