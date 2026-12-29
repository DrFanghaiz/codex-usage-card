# Codex Usage Card

在 Windows 版 Codex 侧栏按天、模型和设备查看 token 用量，跟踪账号的周额度变化。

Track token usage and weekly quota changes in the Codex sidebar on Windows.

[English guide](#english-guide) · [一键安装](#一键安装) · [更新记录](CHANGELOG.md) · [隐私政策](PRIVACY.md) · [MIT](LICENSE)

<p align="center">
  <a href="docs/screenshots/cycle-zh.png"><img src="docs/screenshots/cycle-zh.png" width="29%" align="middle" alt="本周期，按天查看用量和模型分布"></a>&ensp;<a href="docs/screenshots/members-en.png"><img src="docs/screenshots/members-en.png" width="31%" align="middle" alt="Today’s usage across four devices, with a breakdown by model"></a>&ensp;<a href="docs/screenshots/custom-zh.png"><img src="docs/screenshots/custom-zh.png" width="31%" align="middle" alt="自选起止日期和时间"></a>
</p>

<p align="center"><sub>v3.7.1 · 示例数据，点击放大 · Sample data, click to enlarge</sub></p>

## 一键安装

这是第三方桌面工具，需要 Windows 11 和 Codex 桌面端。以下安装命令对应 v3.7.17，支持 Windows PowerShell 5.1 和 PowerShell 7。

安装器会为当前用户注册登录任务，为匹配的 Codex 快捷方式启用仅限本机的调试端口。后台助手会检查更新，自动安装必更版本。当前版本尚未签名，安装前请阅读[隐私政策](PRIVACY.md)和[签名说明](#code-signing-policy)。

**Windows 11** · Install Codex Desktop first, then run the command below in Windows PowerShell 5.1 or PowerShell 7. The current release is unsigned. See the [code signing policy](#code-signing-policy).

```powershell
$installer = Join-Path $env:TEMP 'install-codex-usage-card.ps1'; Invoke-WebRequest -UseBasicParsing 'https://raw.githubusercontent.com/DrFanghaiz/codex-usage-card/v3.7.17/install.ps1' -OutFile $installer; Unblock-File -LiteralPath $installer; & $installer
```

<img align="right" src="docs/screenshots/entry-zh.png" width="164" alt="侧栏入口，圆环左边的小柱状图 / Sidebar chart next to the usage ring">

打开 Codex，点击**侧栏底部、用量圆环左边的小柱状图**。悬停可查看今日和近 5 天的用量。卡片由 Windows 后台助手加载，日常使用无需调用 Skill。

Click the **bar chart** next to the usage ring at the bottom of the sidebar. Hover for a five-day summary.

<br clear="right">

使用 API 登录、自定义提供方或由 CC Switch 接管时，卡片会隐藏，统计和同步暂停。切回官方账号后自动恢复。

The card hides and pauses tracking and sync during API login, custom provider use, or CC Switch takeover. It resumes when you switch back to a ChatGPT account.

## 读懂卡片

以中间的深色截图为例，四台设备共使用了 17.85M tokens，其中本机用了 8.1M。

| 读数 | 含义 |
| --- | --- |
| **≈ 4.52%** | 本机在所选时段内估计消耗的周额度。 |
| **≈ 6.99%** | 双人图标旁是成员估算合计，已包含本机，排除 Credits 和未确认的用量。 |
| **Week +7 pp** | 官方采样显示，账号的周额度已用比例增加了 7 个百分点。 |
| **≈ $30.76** | 按 API 价格折算的本机用量，仅作参考。实际扣费请查看官方账单。 |

本机与成员合计并排时共用一个「≈」。百分比后的 `*` 表示该项只有部分用量可估算，悬停可查看原因。成员合计可独立于账号实测显示。「部分实测」指账号采样未覆盖整个时段，点击可查看采样详情。

「今日」从所选时区的零点算起，「本周期」从本次额度重置算起。今日、近 10 分钟或自选时段跨越重置时，卡片按各段当时的档位和报价分别计算，再汇总本机和各成员的周额度等值。缺少历史报价或五分钟汇总横跨无法确定的边界时，Token 仍保留，悬停可查看未计入估算的用量。

侧栏入口悬停时显示今日和近五日的 Token 数量。有可靠的今日套餐分类与报价时，入口复用「今日」面板的额度估算。只有每日汇总时，入口显示 Token 和可用的 API 等值。

选择「本周期」后，点任意一天的柱子查看当天用量，展开「用量明细」按模型查看并导出 CSV 或 JSON。「自选」可以精确到秒，适合核对一次任务的消耗。

**独立使用**的 Plus 和 Pro 默认按 ModelDial 分模型周参考估算。已锁价的周期沿用原选择，下个新周期才应用新默认值。账号实测可能包括其他客户端的消耗。无法用本机记录解释的增量会从后台校准中排除，卡片仍按本机可计价用量估算。周期未确认或基准有明确异常时，相关部分仍会暂停估算。

多人同步按需开启，需[配置中继](sync-relay/README.md)或通过邀请加入已有组。会话正文和原始日志保留在本机。暂停同步或暂时离线不会切换到独立账号的默认设置。

组主可以在同步设置的「全组周额度估算」中选择「滑动估计」（默认）或 ModelDial 网站参考。切换从组主本地的当天起生效，成员同步到新报价后跟随，之前日期的报价保持不变。切换不影响官方读数、原始用量或后台校准。

两个选项下方的数字是最近 14 个完整自然日内，估计值与官方周额度实际变化之间的平均绝对误差，单位为百分点，越小越准。两边比较的是同一批提前作出预测、事后可核验的记录，每个模型每天最多一个样本。例如实际用了 5%，估计用了 6%，误差就是 1 个百分点。临时缺口导致近 14 天暂无可比样本时，如存在未失效的历史验证快照，会标注日期显示上次可信误差；从未有过样本或历史样本已被付费纠正/成员变化撤销时不显示分数。历史误差仅供选择时参考。

## English guide

Codex Usage Card is a third-party desktop tool for Windows 11. It reads local Codex session logs and adds a usage chart to the sidebar. The bundled Skill helps Codex install, diagnose, and remove the tool. Installing the Skill alone will not start the card.

1. **Install.** Review the [privacy policy](PRIVACY.md) and [code signing policy](#code-signing-policy), then run the [PowerShell command](#一键安装). The installer verifies the ZIP’s SHA-256, registers a per-user logon task, and enables a loopback-only debugging port on matching Codex shortcuts. The helper checks for updates even when Codex is closed and installs mandatory releases automatically.
2. **Open the card.** Click the bar chart at the bottom of the sidebar to inspect the last 10 minutes, today, the current cycle, or a custom time range. Today starts at midnight in the selected time zone. If a range spans a reset, each part uses its own historical price. Hover over a partial estimate to see how much usage could not be priced. Select a day to see its usage. Open **Details** to compare models or export CSV and JSON.
3. **Read the numbers.** In the dark screenshot, this device used an estimated **4.52%** of the weekly allowance. The **6.99%** group estimate includes this device. **Week +7 pp** means the account’s measured usage rose by seven percentage points. The dollar figure estimates what the same usage would cost at API rates.

Device sync is optional. Group members share encrypted usage summaries through a [relay](sync-relay/README.md). Conversations and raw session logs stay on the device. To remove the tool, use the [uninstall command](#命令行自检代理配置与卸载).

**Standalone Plus and Pro** use ModelDial for newly priced cycles. Existing cycles keep their selected rates. Account usage may include activity on other clients. The local estimate covers eligible work on this device. Background calibration excludes intervals with unexplained account usage.

Under **Group weekly estimate** in sync settings, the owner can choose **Rolling** (default) or **ModelDial**. The change applies from the owner's current local day and reaches members on sync. Earlier days keep their prices. Both methods continue to be evaluated against the same official readings over the previous 14 complete days, with at most one sample per model per day. Lower mean absolute error in percentage points (pp) is better. If a temporary coverage gap leaves no current 14-day samples, the last valid dated comparison is shown until revoked or superseded. Without valid predictions made before measured usage, no score is shown.

## 命令行自检、代理配置与卸载

- **只读自检（PowerShell 7）**：
  ```powershell
  & "$env:USERPROFILE\.codex\skills\codex-usage-card\scripts\doctor.ps1"
  ```
- **网络代理配置**：
  ```powershell
  & "$env:LOCALAPPDATA\CodexUsageCard\scripts\configure_network.ps1" -Mode System
  & "$env:LOCALAPPDATA\CodexUsageCard\scripts\configure_network.ps1" -Mode Proxy -ProxyUri 'http://127.0.0.1:7890'
  ```
- **卸载 / Uninstall**（默认保留用户配置、历史采样与备份；如需彻底清理可加 `-RemoveSkill -Purge`）：
  ```powershell
  & "$env:USERPROFILE\.codex\skills\codex-usage-card\scripts\uninstall.ps1"
  ```

## Code signing policy

[下载最新正式版](https://github.com/DrFanghaiz/codex-usage-card/releases/latest) · [Privacy policy](PRIVACY.md)

**当前版本尚未签名。** 项目正在申请 SignPath Foundation 的免费代码签名服务。已发布版本的 SHA-256 可用于核对文件内容，无法证明发布者身份。

Codex Usage Card is applying for code signing. Current releases are unsigned. The following attribution will apply only to releases signed through the program.

> Free code signing provided by [SignPath.io](https://signpath.io/), certificate by [SignPath Foundation](https://signpath.org/).

- [DrFanghaiz](https://github.com/DrFanghaiz) is the maintainer, committer, reviewer and signing approver. External contributions require review. Signing requires multi-factor authentication on GitHub and SignPath and manual approval for each release.
- Only the project's own Windows helper and PowerShell scripts from a traceable [GitHub Actions build](.github/workflows/deterministic-checks.yml) will be submitted for signing. Before approval, the maintainer must verify the source revision, build results, executable product name (`Codex Usage Card`) and release version.

本项目采用 [MIT 许可证](LICENSE)。随附界面库保留各自的版权和许可声明，详见 [native_patch.js](native-patch/native_patch.js) 文件头。

## 架构与工作方式

<details>
<summary>后台助手、用量统计与同步</summary>

- **无窗口原生 Helper（C# / .NET Framework 4.x `winexe`）**：通过本机 loopback CDP 发现并接入全部 Codex 桌面端主窗口（兼容新版统一侧栏底栏与旧版独立导航轨），负责本机日志增量索引与统计、官方账号额度采集与持久化采样、三类重置识别、ModelDial 周参考同步、端到端加密合用同步、自动更新校验以及官方快捷方式调试参数维护。目标电脑无需 Node.js、Python 或 Visual Studio。
- **局部作用域注入 UI**：界面由 Tailwind（`cq:` 前缀、无全局 Preflight）、Lucide 图标与 Motion/WAAPI 构建为单文件零依赖脚本 `native_patch.js`，继承宿主自定义主题、强调色与字体，绝不修改或隐藏官方额度入口。
- **本机统计与参考周额度估算**：
  - 仅在本地读取 `sessions` 与 `archived_sessions` 日志并按累计增量与子代理继承指纹去重，会话正文与原始日志绝不上传；支持按当前登录账号隔离统计、逐条回复与对话累计用量估算、按日与模型下钻以及摘要复制 / CSV / JSON 导出。
  - 独立使用时默认采用 [ModelDial 每周参考](https://modeldial.com/subscriptions?period=week&view=insights)，同步组默认使用滑动校准，组主可以切换。Plus 自动匹配，Pro `$100 / $200 / $500` 按账号保存在本机。无直接基准的模型如能间接换算，会明确标注。参考数据维护见 [周参考与多来源核对](docs/modeldial-reference-feed.md)。
  - 账号实测仅记录桌面或后台的官方成功响应至安装目录 `native-patch/account-usage-history/<匿名账号摘要>/UTC日期.jsonl`，支持周自动重置、官方提前重置与同周期重置卡自动切段，时钟回拨自动另起一段。
- **端到端加密合用同步与在线状态**：同一账号成员可通过管理员邀请码加入合用组，仅同步加密的当前账号用量汇总与设备在线状态；支持后台定时同步与成员横条模型分段展示。
- **网络连接与代理**：额度请求由独立 Helper 发出（不共享 Electron 网络会话），支持系统网络与 DPAPI 加密的 HTTP 代理（HTTPS 目标走 CONNECT），可在设置页切换或使用 `scripts/configure_network.ps1` 管理。
  手动填写的网络代理、同步中继和自定义加速地址请使用域名或 IPv4 地址。域名解析和系统代理仍由 Windows 管理。若旧同步组使用 IPv6 字面地址，可以离线退组再用新地址加入。
- **安全与权限边界**：不读取、记录或上传 API Key；不修改或读取 `WindowsApps` 内的 Codex 安装目录；部署与自动恢复严格核验精确进程身份，保护已打开的 Codex 会话。

- T3 Code、Codex CLI 等写入受支持目录的 OpenAI 会话，即使首行缺少 `account_scoped`，也可按 `creator_account_id` 归属。明确标记为 `false`、标记异常或创建者冲突时不计入账号。每笔用量仍须有官方订阅来源证据。旧索引会自动重建一次。
- 上下文压缩有独立请求记录、紧随其后的压缩标记，且恢复上下文后的首条用量快照累计值不变、输入输出都为零时，补计该请求并按响应标识去重。实测周额度仍只用官方采样。
- 有新用量时，后台每 5 分钟更新本地索引并检查官方额度。最近 5 分钟内已有成功的桌面端采样时，后台复用该结果。只有包含周额度的官方成功响应才会写入实测历史，缺失时段不补造。
- 同一 Codex 配置目录使用一份本机 SQLite 账本，登录后按账号查询。独立且来源明确的 API 或第三方日志不影响订阅校准。混合来源、账号归属不明或缺少原始证据的时段仍受保护。
- 跨页累计用量与末笔用量重叠时，暂不计入有冲突的末笔。已上传的历史值需要充分证据才能更正，旧回执不会因升级被清空。Pro 档位按成功保存的时间分段，后台校准延迟不改变归属。
- 缺口按实际可能影响的五分钟时段排除，并在同步附加数据中区分精确槽、已定界区间、未知起点前缀、已确认上传保留槽与独立整日缺口。累计记录缺少起点时，只有在存在经验证的同计数链前驱、独立计数零点或完整逐笔 `token_usage_record` 对账证明时才会消除或收窄范围，否则保留此前的不确定状态并保护到该笔记录所在时段结束。其他独立缺口仍然生效。
- 首次累计中无法定位的历史余额继续等待核销。已独立核实的末笔和之后的连续增量照常统计。校准在本机为训练和验证区间保存官方读数、成员贡献的摘要及扫描覆盖时间。后来出现的历史余额只有在对应五分钟槽完全晚于原扫描、原证据仍一致、区间内没有其他缺口时，才允许继续使用旧样本。旧版没有证据的样本需要重新核实。诊断里的缺口拒绝次数统计本次扫描未采纳的候选区间，不能用它推算暂停的样本数。
- 某段官方读数暂时缺失时，助手会在校准窗口内暂停相应样本并保留原有核对依据。读数或可信前序记录补齐后再自动复核。若缺失用量仍然无法定位，受影响的旧样本继续暂停，已确认的实际用量保留。
- 缺口造成样本不足时，同账号、同档位、同一额度周期可沿用上次可靠的模型校准值，并在未发生真实撤销时保留带日期的上次可信误差对比。基准详情显示原日期，沿用期间不会凭空增加样本。补齐后可在当天重新校准，付费纠正、成员变化、切档和额度重置会阻止或撤销沿用旧值。
- 安装器在替换程序前备份账本及相关事务日志、校准样本、周期参考和团队报价。安装失败时配套恢复，失败启动期间新增的校准文件隔离在备份目录中。手动降级也需要恢复对应版本的数据备份，只换回旧程序可能导致扫描和上传失败。
- 连续 10 分钟没有可归属的新增用量，暂停后台额度采样和定时用量上传，释放历史缓存。休眠期间只检查变化的日志。手动查询重新加载的历史缓存会在最后一次查询约 2 分钟后释放。
- 启用定时同步后，活跃期间按设置的 2、5、15 或 30 分钟间隔同步，约每 2 分钟检查活动状态。休眠前比较最近 90 天用量内容，补传升级后恢复或延迟写入的数据。休眠时每 5 分钟只交换在线状态，不重新扫描历史或上传用量。“仅打开时”不启动定时同步、休眠心跳或补传。
- 用量面板可见时，即使成员列表折叠，也会约每分钟检查本机账本、额度采样和同步数据的变化。发现新证据、更正、撤销或当前状态到期后更新统计。近 10 分钟、今日和本周期随刷新滚动，自选区间保持起止时间不变。检查不额外请求官方额度，单纯的在线心跳也不会触发完整重算。
- 同一账号在同一限额周期内，顶部的 Credits 状态从最近一次确认扣费起最多保留 10 分钟。仅报告限额的采样和未变化的余额都不会延长这段时间。余额耗尽、额度恢复、周期重置、证据冲突或切换账号后，卡片会重新判断。
- 周额度用满后，某台设备偶尔报出的截止时间差几秒，不会单独触发周重置或更换团队报价。等待后续采样确认时，顶部可能仍显示 Credits，明细中的待确认用量不会因此计入扣费。
- 用量明细分别列出套餐内、Credits、待确认和免计费的 tokens。待确认用量已经计入总量，补证后只调整分类。账号 Credits 显示采样覆盖时段的余额净变化，不分摊给成员。
- 成员按所选时段内的周额度估算从高到低排列，估算相同或缺失时按 Token 数量排序。折叠时保留本机。横条长度表示该成员占全组估算消耗的比例，颜色按模型的额度贡献分段。估算为区间时，排序和横条采用区间中点。Credits、待确认、免计费和无法估算的用量不计入横条。下方保留 Token 占比和数量。悬停右侧读数可看全组占比与计费构成，悬停 Token 行可看各模型的数量。
- 最近 3 分钟有新增用量时上报运行中。其他设备收到的运行中记录保留 7 分钟。中继数据有效时，最后心跳超过 12 分钟显示离线。本机断网或状态过期时显示状态未知。停用同步、退组或认证失效后清除旧成员显示。
- 日志被其他程序锁定或读取出错时，保留中继上的上一次用量，休眠期间约 15 分钟后重试。官方额度历史文件损坏或读取失败时，仍可上传完整的 Token 统计，本次不共享实测采样，并单独提示历史异常。
- 无可用网络接口时保留本地统计。有待补传用量时监听网络恢复，接口可用但服务不可达时每 15 分钟重试。网络检测不依赖特定 VPN 进程。
- 切换登录时重新检查 `auth.json` 和 `config.toml`。使用默认 Codex 目录时也监听 CC Switch 的 `live-state.json`。检测到 API 登录、自定义提供方或 CC Switch 代理接管后，用量卡会从窗口移除，暂停日志扫描、额度查询、校准和多人同步。Helper 保留配置监听，切回官方登录后自动恢复。未登录时仍可查看本地统计。订阅账号的 API 等值估算保留。代理内部未反映到本机的上游切号无法识别。

</details>

<details>
<summary>安装目录与维护 Skill</summary>

安装器会校验发布包的 SHA-256，把 Skill 安装到 `$CODEX_HOME\skills`（未设置时为 `$env:USERPROFILE\.codex\skills`），把无窗口修复器部署到 `$env:LOCALAPPDATA\CodexUsageCard`，并注册当前用户的计划任务 `Codex Usage Card`。从旧版升级时，只迁移路径与动作完全匹配的旧任务。安装完成后会输出 `ActivationState`、`StageCodes` 和 `CardVisible` 等只读验收结果；Codex 未运行时显示等待状态，不把已完成安装误报为失败。

如果只需要让 Codex 获取维护说明和脚本，可运行以下命令。

```powershell
python "$env:USERPROFILE\.codex\skills\.system\skill-installer\scripts\install-skill-from-github.py" --repo 'DrFanghaiz/codex-usage-card' --path 'skills/codex-usage-card' --ref 'v3.7.17'
```

安装后重新启动 Codex，使新 Skill 出现在可用 Skill 列表中。

</details>

## 开发构建与验证

参阅[项目架构与体检计划](docs/project-health.md)，了解从日志到团队报价的数据流、各模块的验证入口及升级回滚检查。扩展多人同步时，参阅[接入新的同步方式](docs/sync-providers.md)。

<details>
<summary>从源码构建与验证</summary>

Helper 的可编辑 C# 源码在 [native-patch/helper/](native-patch/helper/)。运行 `npm run build:helper-source` 会生成项目及 Skill 中的两份 `CodexNativeQuotaPatch.cs`，请勿直接编辑生成文件。Windows 下运行 `.\scripts\sync_and_verify.ps1` 会先生成源码，再用 .NET Framework 4.x 和 Roslyn 分别编译模块与单文件。发布用的 `CodexNativeQuotaPatch.next.exe` 由单文件编译，便于使用同一工具链从 Skill 源码复现。加 `-Check` 只校验，不替换仓库文件。

前端源码在 [native-patch/ui/](native-patch/ui/)，入口为 `index.js` 和 `styles/index.css`。运行 `npm run build` 会同时生成项目和 Skill 中的两份 `native_patch.js`。

```powershell
npm ci
npm run build:helper-source:check
npm run build
npm run build:check
npm run test:mirrors
npm run test:release-pins
.\scripts\sync_and_verify.ps1 -Check
```

完整维护流程、安全红线与历史设计归档见 [`skills/codex-usage-card/SKILL.md`](skills/codex-usage-card/SKILL.md)、[`DESIGN.md`](DESIGN.md) 与 [`docs/archive/`](docs/archive/)。

每日柱状图按整个所选区间的日峰值缩放，翻页后比例保持一致。点击柱子或用方向键选择日期，即可查看当日 Token 和 API 等值，无需重新请求。无记录与统计不完整的日期分别标示。

「用量明细」摘要的缓存命中率为缓存输入占全部输入的比例。展开后的构成条按全部 Token 计算，默认以石板灰、绿色和蓝色分别表示非缓存输入、缓存输入和输出。可在「设置 → 通用」切换中性单色或色觉友好配色。

统计页内的选中标记、柱形切换和明细展开使用 140–240ms 的轻量动效，读数即时更新。连续点击承接当前可见状态；明细展开保持卡片底边与收起按钮位置，短窗口保留滚动位置。动画使用现有 Motion／WAAPI，尊重减少动态效果，并在返回、关闭和重注入时清理。

切换范围时，读取提示在标题标记内显示，不新增状态行高度。自选日期使用与宿主配色一致的内部日历，支持手输 `YYYY-MM-DD`、月份切换、方向键及 Escape；只允许真实且不晚于今天的日期，查询时校验起止顺序。点选日期不扫描日志，点击“应用”才提交。

</details>

<details>
<summary>维护者如何发布和撤回必更版本</summary>

## 必更版本

维护者请按[更新清单签名与回退流程](docs/update-manifest-signing.md)打包，在正式 Release 上传后使用 `scripts/require_update.ps1` 传入本次签名清单和对应公钥。脚本会先校验安装包和标签中的安装脚本，确认两条线路的清单一致后再标记必更。

v3.2.23 及以上客户端在下一次成功检查时自动下载、校验并安装。支持后台检查的新版 Helper 在启动约 15 秒后读取检查记录，无需打开 Codex 或登录账号。后台每 5 分钟匿名检查 GitHub 公开必更标记，开启定时同步时也会随心跳接收提示。常规 GitHub 检查每小时一次，与窗口及手动检查共享单次请求；失败按 2 / 5 / 15 / 30 分钟退避并尊重服务端限流，网络恢复后自动补检一次。本地状态不可写时仍允许只读版本查询，但禁止安装。普通更新仅提示，必更版本自动安装。

「设置 → 更多 → 下载线路」控制公开必更标记和安装包的下载。选「仅 GitHub」后，助手不再向第三方加速站发起新请求。已初始化的配置读取失败时，助手沿用本进程上次确认的设置，重启后没有可信设置时只访问 GitHub。发布元信息与安装脚本始终从官方 GitHub 获取。只有脚本版本匹配，且脚本指定的 SHA-256、GitHub 发布资产摘要和实际下载文件的摘要一致时，助手才会启动安装。

当前源码已内置更新清单验证公钥。备用检查需要安装包含该公钥的 Helper，并由维护者将有效签名清单发布到 GitHub Raw 和 Releases。使用备用清单时，助手还会核验安装脚本摘要，并在自动安装前直连 `github.com` 确认目标版本的必更标记。确认失败时仅显示版本信息。

遇到更新失败时，请在「设置 → 更多」点击「检查更新」，再展开错误详情复制更新诊断。「运行自检」汇总最近一次检查的记录，不会额外发起安装。

维护脚本还会把最低必更版本写入独立预发布 `required-policy` 的同名附件，并可配合 `scripts/update_manifest.ps1` 生成、离线签名、双线路发布/读回及撤回签名清单（详见 [更新清单签名与回退说明](docs/update-manifest-signing.md)）。支持此策略的客户端在出现更高的普通版本后，仍只自动安装尚未达到的最低版本，并核验对应正式版仍有标记和安装包。已有必更版本可用 `./scripts/require_update.ps1 -ExistingTag v3.4.0` 补建指针，撤回必更可用 `./scripts/require_update.ps1 -Withdraw -ExistingTag v3.4.0`（支持 `-WhatIf`）。设置页异常检查可展开查看脱敏诊断，并在「运行自检 → 复制诊断」中包含可复制的更新专项。

</details>
