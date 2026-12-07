# Codex Usage Card 修复与迭代路线方案（2026-12-07）

> **定位**：面向 Codex 的可执行工程路线图。按 **P0 → P1 → P2 → P3 → P4** 分阶段推进，每阶段均附带目标文件、明确改法、边界约束与验收命令。
>
> **执行原则**：优先逐阶段交付、每阶段独立跑通回归并记录到 `task_plan.md` / `findings.md` / `progress.md`，不要一次性跨阶段大改导致回归难以定位。

---

## 0. 执行红线与硬约束（所有阶段必须遵守）

严格遵循 `skills/codex-usage-card/SKILL.md` 中的安全与工程约束：
1. **先保留现有未提交改动**：当前工作区已存在开发中的未提交修改（含 `3.1.2` / `3.2.4` 等改动与未跟踪文件），执行前先用 `git status` / `git diff` 盘点，不得覆盖或丢弃用户/既有开发改动。
2. **禁止接触敏感信息与宿主安装目录**：不得读取、打印、记录、持久化或上传 API Key / 凭据；不得修改、替换或读取 `WindowsApps` 内的 Codex 文件。
3. **不破坏宿主与官方组件**：不覆盖或隐藏官方额度入口，不修改宿主主题/全局字体/模型选择器，CSS 必须严格局部作用域（`cq:` 前缀，无全局 Preflight/`*`/`:root`）。
4. **不强关用户当前 Codex 会话**：部署与测试全程保护已打开的 Codex 进程 PID/创建时间，隔离测试使用夹具或无头探针。
5. **保持架构与分发契约**：Helper 保持 `winexe` 无窗口 C# 可执行文件（`native-patch/CodexNativeQuotaPatch.next.exe`），不引入后台 Python/Console 依赖；UI 只编辑 `native-patch/native_patch.source.js`，通过 `npm run build` 生成双份 `native_patch.js` 并保证 `npm run build:check` 通过。
6. **不增加官方额度额外请求**：本机统计、逐条估算、跨周期查询与诊断不得额外触发官方额度 HTTP 请求；不恢复已移除的第三方 API 余额卡功能。

---

## Phase 0（P0）：工作区同步、镜像一致与自动化构建基线

**目标**：先消除当前仓库中已出现的构建校验失败与多副本漂移，建立自动化校验/同步机制，避免后续每一阶段修复再次引入不同步问题。

### 任务清单
- **P0-1 盘点并对齐当前工作区未提交变更**
  - 涉及文件：`native-patch/CodexNativeQuotaPatch.cs`、`skills/codex-usage-card/assets/native-patch/CodexNativeQuotaPatch.cs`、`native-patch/native_patch.source.js`、`native-patch/native_patch.js`、`skills/codex-usage-card/assets/native-patch/native_patch.js`、`package.json`
  - 动作：
    1. 对比 `native-patch/native_patch.js`（当前含 `UI build: 3.2.4` 头部）与 `native-patch/native_patch.source.js` 的差异，确认未合入的源码改动是否保留，随后运行 `npm run build` 使两份 `native_patch.js` 严格一致并通过 `npm run build:check`。
    2. 对齐两份 `CodexNativeQuotaPatch.cs`（当前 `ProductVersion` 分别为 `3.1.2` 与 `3.0.2`）及对应 `.next.exe` 产物；公开 `install.ps1` 的 tag/SHA-256 仅在正式发布时更新。
    3. 检查 `package.json` 中新增的 `chrome-remote-interface` 是否为临时调试依赖，若无脚本/测试依赖则移除并更新 `package-lock.json`。
- **P0-2 消除三份 `doctor.ps1` 与脚本副本漂移**
  - 涉及文件：`scripts/doctor.ps1`（未跟踪）、`scripts/doctor_usage_card.ps1`、`skills/codex-usage-card/scripts/doctor.ps1`、`scripts/configure_network.ps1`、`scripts/official_shortcuts.ps1`、`skills/codex-usage-card/scripts/{configure_network.ps1,official_shortcuts.ps1}`、`tests/test_doctor.py`
  - 动作：明确单一权威源（推荐以 `skills/codex-usage-card/scripts/` 或 `scripts/` 为源），建立同步与一致性校验脚本，将 `doctor.ps1` / `doctor_usage_card.ps1` / `configure_network.ps1` / `official_shortcuts.ps1` 全部纳入校验。
- **P0-3 加固 `scripts/build_ui.mjs` 许可证收集逻辑并新增辅助构建/校验脚本**
  - 涉及文件：`scripts/build_ui.mjs`、新增 `scripts/sync_and_verify.ps1`（或同类脚本）
  - 动作：
    1. `scripts/build_ui.mjs` 改为按实际解析到的包路径动态查找依赖 LICENSE（而非硬编码 `framer-motion` / `motion-dom` / `motion-utils` 等传递依赖路径）。
    2. 新增一键同步与校验脚本：编译 `CodexNativeQuotaPatch.cs`（Roslyn `csc.exe /deterministic+ /codepage:65001 /target:winexe` 到临时候选文件并校验）、同步 `skills/` 镜像、执行 `npm run build:check`、检查脚本副本与版本字段一致性。

### P0 验收标准
- `npm run build:check` 退出码为 0。
- `native-patch/` 与 `skills/codex-usage-card/assets/native-patch/` 源码与产物完全一致；所有镜像脚本字节一致。

---

## Phase 1（P1）：高危正确性与稳定性 Bug 修复

**目标**：集中修复会影响统计准确性、页面稳定性、多语言兼容性及安装/卸载安全性的高优先级 Bug。

### 1A. C# Helper 后端（`native-patch/CodexNativeQuotaPatch.cs`）
- **P1-1 修复子代理启动历史去重失效**（`Counts.Fingerprint`, L371-387）
  - 问题：`Counts.Parse` 允许缺失 `cache_write_input_tokens`，但 `Counts.Fingerprint` 强制要求存在该字段，导致缺该字段时 `Fingerprint` 返回 `null`，整段去重逻辑被跳过，子代理继承 token 被双倍计入。
  - 修复：允许 `cache_write_input_tokens` 缺失时用固定占位符（如 `-` 或 `u`）参与指纹生成，仅校验实际存在的计数字段；并在去重胜出合并（L628-637）时保留已知非 `"unknown"` 的 `Model` 与 `WriteKnown`，不因文件枚举顺序丢失模型名。
  - 同时放宽模型名校验正则（L1048）允许合法 `/`（如 `provider/model`），避免被强转 `"unknown"`。
- **P1-2 修复 CDP 预加载脚本泄漏与无谓全窗口重连**（L1194-1214, L1508-1518, L3286-3301）
  - 修复：
    1. `InstallForCurrentAndFuturePages` 记录每次 `Page.addScriptToEvaluateOnNewDocument` 返回的 `identifier`，重连/重注入前调用 `Page.removeScriptToEvaluateOnNewDocument` 清理旧条目（或按会话跟踪并在重连时清除）。
    2. `IsLoginConfigurationChange` 仅监听真正被读取的 `auth.json`（若未来需要 `config.toml` 再做精确字段比对），避免用户改 Codex 设置/MCP 时全窗口闪烁重连。
    3. `PageSessions` 中单个窗口断线/关闭时，仅移除该窗口 socket 并局部重连/继续服务其余健康窗口，不再调用全局 `Close()` 连坐所有窗口。
- **P1-3 优化 CDP 事件循环：消除 6 次反序列化、2MB 上限崩断与同步阻塞**（L21, L298, L1525-1538, L1687, L1727）
  - 修复：
    1. 为 `JavaScriptSerializer` 统一提高 `MaxJsonLength`（如 16MB），避免 Electron 控制台大对象或长跨度统计回包触发 `ArgumentException`。
    2. `KeepSessionOpen` 对原始 JSON 字符串先做前缀/子串快速过滤（如是否包含 `__codexQuota` / `Target.`），仅在命中时再反序列化且单条消息最多解析一次。
    3. 将 `PublishDiagnosis` 与 `PublishOfficialPayload` 改为异步任务投递（与 `PublishLocalUsage` / `PublishTurnUsage` 一致），不阻塞主事件读取循环。
    4. 修复 `PublishLocalUsage` / `PublishTurnUsage` 依赖单全局变量的并发覆写：将请求参数直接通过 `console` 参数或按 `requestId` 索引的 Map 传递（`__codexQuotaPendingPayloads[requestId]`）。
- **P1-4 修复非英语 Windows CDP 端口发现与多用户/进程冲突**（L2681, L2728, L2756-2811）
  - 修复：
    1. 优先使用 CIM `MSFT_NetTCPConnection` 查询 `State = 2`（Listen）与 `State = 0`（兼容既有逻辑），消除对 `netstat.exe` 英文状态字 `LISTENING` 的依赖；保留 `netstat` 回退时使用 `SpecialFolder.System` 完整路径、异步排空 `StandardError` 并加超时。
    2. `FindTargetsAsync` 增加与 `FindCodexRootProcesses` 一致的 `SessionId` 与 `OpenAI.Codex_\app\ChatGPT.exe` 校验，避免多用户串扰及 ChatGPT Classic 误判。
    3. 支持 IPv6 `[::1]` 端点实际请求 `http://[::1]:{port}/json/list`，并放宽目标 URL 匹配以兼容可能的 query/hash（`app://-/index.html` 前缀/路径匹配）。
- **P1-5 修复跨周期采样边界与本地日志增量边界**（L525, L534, L837-906, L1970, L2021-2090）
  - 修复：
    1. `RecentUsage.Read` 对 `sample.Reset` 与 `previous.Reset` 增加合理抖动容差（如 `Math.Abs(sample.Reset - previous.Reset) <= 120` 秒视为同一周期，或按实测服务端抖动设阈值），避免 1 秒漂移误判跨重置并丢段。
    2. 仅扫描与查询范围相关的日期文件来判定 `historyError` / `hasGaps`，不被范围外的历史损坏文件污染；修补首尾空文件导致 `coverageStartAt` 为 `null` 的问题。
    3. 修正 `fullWindow` 判定语义（不再要求 100ns tick 精确相等）及系统时钟回拨时 `Latest` 永久停录问题。
    4. `LocalUsage.Read` 在扫描前按需刷新本地时区（`TimeZoneInfo.ClearCachedData()` 配合缓存失效），`selectedEnd > now` 允许合理时钟容差（如 2–5 秒）；`Update` 先读完文件再记录读取后的 `LastWriteTimeUtc`，并兼容文件末尾无换行符的完整 JSON 行。
    5. `TurnPayload` 中 `partial` 标记精确到受影响轮次，不因同文件某一条旧记录缺 `root_turn_id` 而把整份会话的所有轮次标为 `partial`。
- **P1-6 修复并发状态、锁释放与网络首次迁移阻塞**（L26-28, L1358-1373, L1387-1430, L2266-2304, L2348-2387）
  - 修复：
    1. 将 `LoginFingerprint` / `SessionScope` / `SessionGeneration` 封装为不可变快照对象（单次 `volatile` 引用替换）。
    2. `WithLauncherLock` 在 `finally` 中正确调用 `ReleaseMutex()`（仅当获取成功时）。
    3. `MigrateNetworkSettings` 遇到不支持的环境变量代理（如 `socks5://` 或缺协议头）时，继续尝试后续候选或降级为 `system` 并记录脱敏告警，而不是永久抛出 `NETWORK_CONFIG_INVALID` 阻塞启动。
    4. `WaitForLoginConfigurationChangeAsync` 处理缺失多级父目录、驱动器根目录及 `watcher.Error` 返回 `null` 异常的情况；`LogStartup` 加锁避免多线程截断竞态；`RepairOfficialShortcuts` 增加总超时保护与 `ConfiguredCount` 安全取值。
    5. `ReferencePlans.Read` 对文件内容 `.Trim()`；`ReadQuotaResponse` 增加响应体大小上限。

### 1B. 前端注入 UI（`native-patch/native_patch.source.js`）
- **P1-7 修复逐条回复估算的定时覆盖与永久失败缓存**（L3916-4095）
  - 修复：
    1. 用 `Set`（`runningTurnIds`）跟踪所有进行中的 `turnId`，`turnRefreshTimer` 触发时统一刷新集合内所有进行中轮次，避免后到的批次覆盖取消先前轮次的定时器导致永久卡死“进行中”。
    2. 对因超时或日志尚未落盘导致的 `unavailable` 区分“临时失败”（带短 TTL 或有限重试次数）与“确认无记录”；将 `turnRows` 改为真正 LRU 淘汰（读取命中时刷新顺序）。
    3. 监听 `matchMedia('(prefers-color-scheme: dark)')` 变化同步刷新内联徽标颜色；将 `document` 捕获 `scroll` 回调限制为仅响应聊天消息滚动容器而非弹出层/代码块滚动；修复英文 `aria-label` 中的全角中文逗号 `，`；同一 turn 同时出现“上 N 条消息”和“用时”按钮时避免重复插入两枚相同徽标。
- **P1-8 修复浮层动画中断、CSS 冲突、柱状图与验证 Bug**（L702-727, L902-933, L1061, L1256-1339, L1812-1880, L2462, L2544, L2689, L3386, L3509, L3703-3727）
  - 修复：
    1. `beforetoggle` 在动画中途重开浮层时，正确清理或切换 `#cq-settings` 与 `#cq-local-usage` 状态，不在隐藏面板上静默发起请求；`openSettings` 动画中重入时重新采集当前几何与有效焦点回退目标（`opener.isConnected` 检查）。
    2. 为 `animateLocalLayout` / `positionPopover` / `animatePane` 缩放计算加 `|| 1` 除零保护；`showRefreshMessage` 与 `openSettings` 滚动计算补齐缩放比换算；`animateLocalLayout` FLIP map 改用元素引用（`Map<Element, DOMRect>`）避免 class 冲突。
    3. 修复 CSS L2544 误隐藏每日柱状图图例的问题（仅隐藏翻页按钮而非整行 `.cq-local-chart-heading`）；为 `total > 0` 的柱条增加 `min-height: 2px`；修复暗色高对比度媒体查询选择器特异性（`#codex-quota-popover[data-cq-dark]` 下生效）；修复 `chart.cqResize` 空元素 `.focus()` 保护。
    4. 为诊断请求补齐 `requestId` 校验与 `data` 空值保护；修复 `settingsChanged` 跨窗口同步 `thresholds` 输入框与 `event.key === null`；补齐 `releaseDue` 热重载还原与 `.cq-settings-body` 滚动时触发 `syncReleaseUI()` 消除更新红点。
    5. 修复 `findAnchors` / `mountShell` 筛选可见按钮不一致导致 0×0 触发器的问题，以及顶部重注入前完整清理旧观察器与窗口事件监听器。
    6. 核对并修正 `localApiPrices`（补 `gpt-5.6-terra` / `gpt-5.6-luna` 及核实 `gpt-6-sol` 1h 写缓存单价）与 `localQuotaEstimate` `partial` 标记逻辑、以及 `__codexQuotaUpdateLocalUsage` 的 Pro 套餐匹配校验。

### 1C. 安装、卸载与快捷方式脚本（`install.ps1` / `skills/codex-usage-card/scripts/*.ps1` / `scripts/*.ps1`）
- **P1-9 修复进程停止竞态、容差过严与启动等待过短**（`skills/.../install.ps1`, `skills/.../uninstall.ps1`）
  - 修复：
    1. `$stopExactProcesses` 捕获 `Get-Process` / `MainModule` / `Kill` 在进程已正常退出时抛出的 `ProcessNotFound` / `InvalidOperationException`，视为目标已停止而非异常回滚；再通过最终检查确认无残留匹配进程。
    2. 将 WMI `CreationDate` 与 `Process.StartTime` 容差从 `10 ticks (1µs)` 放宽至合理范围（如 `10,000 ticks = 1ms` 或 `100,000 ticks = 10ms`，既防 PID 复用又容忍 WMI 微秒舍入误差）。
    3. 安装后检测 Helper 启动改用有界轮询（如每 150ms 检查一次，最长等待 5 秒）替代固定 `Start-Sleep -Milliseconds 750`，兼容未签名 EXE 首次杀软扫描延迟；正确 `Dispose()` 进程句柄。
    4. `uninstall.ps1` 先完成所有前置检查（含 Windows OS 检查、`official_shortcuts.ps1` 存在性校验）再注销计划任务与停进程，并验证无残留进程。
    5. 缩小安装期 `Local\CodexUsageCard.OfficialShortcuts` 互斥锁持有范围：快捷方式操作完成后即释放，不再跨 `Start-ScheduledTask` 和 `doctor.ps1` 持有导致新启 Helper 阻塞等待。
    6. `scripts/unregister_usage_card_task.ps1` 删除任务前先停止并清理精确匹配的 Helper 进程。
- **P1-10 修复 PowerShell 7 守卫与快捷方式维护边界**（`install.ps1`, `skills/.../doctor.ps1`, `skills/.../official_shortcuts.ps1`）
  - 修复：
    1. 在顶层 `install.ps1`、`skills/.../install.ps1` 与 `doctor.ps1` 开头加入清晰的 PowerShell 7（`$PSVersionTable.PSVersion.Major -lt 7`）版本检测与友好中文指引，彻底杜绝 PS 5.1 下隐晦失败。
    2. 修复 `AppxPackage.Version` 排序：改为按 `[version]$_.Version` 数值版本排序（同步修复 `official_shortcuts.ps1:127` 与 `CodexNativeQuotaPatch.cs:2432`）。
    3. `Get-CodexOfficialShortcutCandidates` 递归扫描 `Programs` 时改为局部容错（跳过无权访问子目录并记录警告），不因无关受限目录中断安装；`Update-CodexOfficialShortcuts` 与 `Restore-CodexOfficialShortcutState` 统一调用完整祖先路径 `Test-CodexShortcutReparsePath` 检查；`catch` 回滚避免嵌套重入同名互斥锁。
    4. 同步修复 `doctor.ps1` 中的 `LISTENING` 本地化问题（优先 CIM `State = 2`）、IPv6 `[::1]` 探测及 ChatGPT Classic 进程区分。

### P1 验收标准
- 新增针对以上每个 Bug 的单元/回归测试用例，覆盖：无 `cache_write_input_tokens` 子代理去重、多窗口单关、多 `running` turn 刷新、`reset_at` 1s 抖动、跨语言 CIM Listen 发现、`AppxPackage.Version` 排序、`stopExactProcesses` 已退出进程竞态、PS 5.1 守卫。
- 全套测试全绿：
  - `npm run build:check`
  - `node --test tests/native_patch_runtime.cjs`
  - `python -m compileall -q codex_quota && python -m pytest -q tests`
  - PowerShell 5.1/7：`tests/native_helper_regressions.ps1`、`tests/local_usage_regressions.ps1`、`tests/recent_usage_regressions.ps1`、`tests/modeldial_reference_regressions.ps1`、`tests/release_update_regressions.ps1`、`tests/official_shortcut_regressions.ps1`、`tests/shortcut_monitor_regressions.ps1`、`tests/installer_regressions.ps1`、`tests/launcher_regressions.ps1`、`tests/startup_window_regressions.ps1`、`tests/cdp_port_discovery_regressions.ps1`、`tests/network_helper_regressions.ps1`、`tests/network_configuration_regressions.ps1`。

---

## Phase 2（P2）：高频用户体验与可用性优化

**目标**：在不破坏现有视觉语言和克制风格的前提下，集中消除日常使用中最明显的交互摩擦与排障黑箱。

### 任务清单
- **P2-1 解决卡内自检依赖单一 `pwsh.exe` 路径的痛点**
  - 涉及文件：`native-patch/CodexNativeQuotaPatch.cs`（L1665-1705）、`skills/codex-usage-card/scripts/doctor.ps1`
  - 方案：按顺序探测 `%ProgramFiles%\PowerShell\7\pwsh.exe` → `PATH` 中的 `pwsh.exe` → `%LOCALAPPDATA%\Microsoft\WindowsApps\pwsh.exe`（并校验版本 ≥ 7）；若均未找到，返回明确错误码（如 `PWSH7_NOT_FOUND`）并在 UI 提示安装指引，不再笼统返回 `DIAGNOSIS_UNAVAILABLE`。
  - 顺带增强 `doctor.ps1` 输出：补充 Helper `ProductVersion`、`pwsh` 可用状态、官方快捷方式健康摘要及可读修复建议（保持脱敏）。
- **P2-2 优化浮层重开状态、键盘导航与输入宽容度**
  - 涉及文件：`native-patch/native_patch.source.js`
  - 方案：
    1. **重开行为**：短时间内重新打开浮层保留上次选中的周期（`Today` / `Week` / `10 min` / `Custom`），不再强制重置回 `Today`；若当前处于 `Today` / `Week` / `10 min` 且数据已过期（如超过 30 秒或跨天），重开时静默增量刷新并保留旧值过渡。
    2. **键盘与焦点**：在设置页按 `Escape` 返回本机用量主视图（主视图按 `Escape` 才关闭浮层）；为 `#codex-quota-popover` 补齐合理的 `Tab` 循环与初始焦点落点（落在当前激活周期标签而非右上角设置按钮）。
    3. **自定义区间交互**：快捷时长按钮（`30m / 1h / 3h / 5h`）提供更低摩擦的体验（支持直接查询或高亮明确的“待应用”状态），新增“设为现在”快捷操作；时间输入兼容 `9:30` / `9:30:5` 等未补零写法并自动规范化；修正未来时间/起止倒置错误挂载到对应输入框；修正 `aria-pressed` 仅在结束时间接近“现在”时高亮“近 N 分钟”。
    4. **阈值输入**：容忍首尾空白和全角中文逗号（`20，10`），输入变化时即时清除 `customValidity`。
- **P2-3 提升信息可读性与可点击发现性**
  - 涉及文件：`native-patch/native_patch.source.js`、`DESIGN.md`
  - 方案：
    1. 在保证不越界且贴合宿主菜单的前提下，评估适度放宽浮层最小可用宽度（如在空间足够时扩展至 `260–280px`，窄屏仍自适应收缩），缓解自定义时间输入框和诊断日志挤压。
    2. 为 `.cq-local-highlights`（明细折叠摘要）增加轻巧的展开箭头提示；为自定义日期文字增加微妙可编辑态视觉反馈；以细滚动条（4px 半透明）替代完全隐藏滚动条，让长内容可见可感知。
    3. 明确区分与解释核心指标：逐条回复徽标写明“周估算 / Weekly est.”（或 tooltip 首句清晰说明），避免与 5h/上下文窗口混淆；Pro 用户遇到“估算缺少基准”时，点击该标签可直接打开浮层并跳转至“设置 → 参考套餐”；恢复提醒不再隐式依赖已隐藏的低额度阈值输入框。
- **P2-4 改善提醒、网络恢复与更新检查体验**
  - 涉及文件：`native-patch/native_patch.source.js`、`native-patch/CodexNativeQuotaPatch.cs`
  - 方案：
    1. 将页面内红条提醒与**操作系统通知（`Notification`）**解耦：页面不可见/最小化时仍可按去重规则发出系统通知（保留 429/账号隔离/Web Locks 防重语义，且不新增轮询）。
    2. 区分服务端 `429/503 Retry-After`（必须严格遵守）与本机网络临时故障（如刚切完代理/连上 Wi-Fi）：在设置或刷新提示中明确展示剩余冷却倒计时，并允许用户在网络配置变更后立即清零本机临时网络退避（不绕过服务端 `Retry-After`）。
    3. 版本检查在单次离线失败时采用短退避（如 15 分钟 / 1 小时，有上限）而非直接锁定 24 小时，并支持在设置页手动点击“检查更新”。

### P2 验收标准
- 新增/更新 Playwright UI 回归用例（重开保持周期、`Today` 过期刷新、`Esc` 两级返回、未补零时间、中文逗号阈值、隐藏页系统通知、无基准跳转设置）。
- 视觉与交互在浅色、深色、高对比度与 80%–200% 缩放下均无截断或溢出。

---

## Phase 3（P3）：高价值功能迭代

**目标**：充分释放已有采集数据的价值，补齐高频使用场景与配置运维短板。

### 任务清单
- **P3-1 未登录 / API Key 用户的纯本机统计模式**
  - 涉及文件：`native-patch/CodexNativeQuotaPatch.cs`、`native-patch/native_patch.source.js`
  - 方案：当 `auth.json` 为 API Key 模式或暂未登录 ChatGPT 账号时，Helper 依然注入前端并启用纯本机日志统计、API 等值折算、逐条回复 token/USD 估算与只读自检；完全禁用官方额度网络请求，UI 明确标注“仅本机统计（未连接官方账号）”。严格遵守不恢复 API 余额卡、不读/不发 API Key 的红线。
- **P3-2 已有统计数据的精细化下钻展示**
  - 涉及文件：`native-patch/native_patch.source.js`
  - 方案：
    1. **模型明细增强**：在“模型用量”行内或展开项中展示每个模型已计算好的 API 等值（USD）、缓存命中率及输入/缓存/输出拆分。
    2. **按日下钻**：点击每日柱状图某一天时，在下方同时展示该日的模型占比（直接复用 payload 已有 `day.models`）与 token 构成，不增加额外查询。
    3. **高频快捷时间预设**：在区间/周期选择中补齐“昨日 / 近 24 小时 / 近 7 天 / 近 30 天”。
- **P3-3 用量报告导出与一键复制**
  - 涉及文件：`native-patch/native_patch.source.js`
  - 方案：在统计页详情/工具区提供“复制摘要（Markdown/纯文本）”和“导出 CSV / JSON”（使用当前已加载区间与日桶数据，纯前端 Blob 下载或剪贴板写入，绝不含会话正文或账号敏感标识）。
- **P3-4 网络代理配置可视化与 CLI 增强**
  - 涉及文件：`skills/codex-usage-card/scripts/configure_network.ps1`、`native-patch/CodexNativeQuotaPatch.cs`、`native-patch/native_patch.source.js`
  - 方案：
    1. `configure_network.ps1` 新增 `-Status`（查看脱敏当前配置）、`-Test`（可选单次连通性测试）、`-Credential` / `Read-Host -AsSecureString`（避免代理密码进入 PowerShell 历史记录）。
    2. 评估并在设置页“工具/网络”中提供切换 System / HTTP Proxy 的受控入口（经 Helper 写入 DPAPI 加密配置，不把明文凭证留在页面 storage）。
    3. 调研兼容 `socks5://` / `https://` 代理的可行方案（在 .NET Framework 4.x 无额外大体积依赖前提下，评估自实现轻量 SOCKS5 `WebProxy`/隧道或明确能力边界）。
- **P3-5 个性化设置与运维生命周期能力**
  - 涉及文件：`native-patch/native_patch.source.js`、`native-patch/CodexNativeQuotaPatch.cs`、`install.ps1`、`skills/codex-usage-card/scripts/{install.ps1,uninstall.ps1}`
  - 方案：
    1. **设置页补齐实用开关**：逐条回复估算显示开关及显示口径切换（周额度% / Token / API 等值）；12/24 小时制开关（前端已有 `preferences.hour12` 支持，重新暴露即可）；通知“发送测试提醒”按钮；本地日/周 USD 或 Token 消耗提醒阈值（可选）。
    2. **安装器与卸载器增强**：
       - `install.ps1` 增加 `-Proxy` 与 `-ArchivePath`（离线安装）参数，及下载超时/重试；升级时自动检测现有计划任务 `Codex Usage Card` 路径以提示或复用原 `-InstallRoot`。
       - `uninstall.ps1` 新增 `-RemoveSkill` 与 `-Purge`（显式清理备份、日志、配置和历史数据）开关，默认仍保留用户数据。
       - 备份目录自动滚动保留最近 N 份（如 5 份），避免无限膨胀；为 `LocalUsage.Logs` 增加按需 LRU/休眠回收，为 `account-usage-history/` 提供可选清理工具或保留天数配置。

### P3 验收标准
- API-only 隔离测试确认：0 次官方额度请求、0 凭据读取/暴露、本机统计与逐条估算正常展示。
- 导出、模型/按日下钻、代理 CLI 新参数、卸载新参数均有对应自动化回归测试。

---

## Phase 4（P4）：技术债清理、上游抗脆弱与文档对齐

**目标**：降低长期维护成本，清理死代码与仓库杂物，彻底统一所有文档口径。

### 任务清单
- **P4-1 清理已废弃的旧官方卡片死代码**
  - 涉及文件：`native-patch/native_patch.source.js`
  - 动作：移除不再创建的 `codex-official-usage-host` 相关 ~700 行死代码（`renderOfficial`、`renderGauge` 等）并确认无任何测试或活跃路径依赖，显著缩小注入脚本体积与维护复杂度。
- **P4-2 ModelDial 参考同步抗脆弱改造**
  - 涉及文件：`native-patch/CodexNativeQuotaPatch.cs`
  - 动作：
    1. 将主套餐 `plans`、`apiPlans` 与 `legacy` 三个解析块完全解耦，单分支失败不再连带丢弃其他有效分支，也不再让不需要 `legacy` 的用户在主分支成功时陷入无限退避。
    2. 允许安全同源重定向（有界次数与白名单域名），放宽对非关键中文装饰文案和固定历史模型名的硬编码；为 `ModelDialReferences.RunAsync` 顶层增加全异常捕获与有界恢复，杜绝后台刷新任务静默死亡。
    3. 逐步覆盖 `Team / Business / Enterprise / Go` 等套餐的参考映射或清晰可配置参考入口。
- **P4-3 整顿 `codex_quota/` Python 模块**
  - 涉及文件：`codex_quota/repair.py`、`codex_quota/page_injector.py`、`codex_quota/card.py`、`codex_quota/discover.py`、`codex_quota/provider.py`
  - 动作：
    1. 彻底移除 `codex_quota/repair.py` 中直接遍历读取 `C:/Program Files/WindowsApps` 与 `AppxManifest.xml` 的逻辑（消除对 `SKILL.md` 安全红线 #2 的违反）。
    2. 修复 `card.py:38` 在 `window_minutes is None` 时的 `TypeError`、`page_injector.py` 端口解析安全校验与多窗口支持、以及模块导入时读取 `native_patch.js` 的副作用；清理残留的 `api_card.*.pyc`。
- **P4-4 全面统一文档与清理仓库杂物**
  - 涉及文件：`README.md`、`PRODUCT.md`、`DESIGN.md`、`skills/codex-usage-card/SKILL.md`、`task_plan.md`、`findings.md`、`progress.md`、`.gitignore`
  - 动作：
    1. 统一 `README.md`、`PRODUCT.md`、`SKILL.md` 的版本口径、当前 UI 结构说明（删去互相矛盾的 v2.5/v2.6 过时描述，如“重启 Helper 后重新确认 Pro 档位”“`5min/10min/30min/1h`”“暖纸棕配色”等）。
    2. 清理误留在仓库根/工作区的临时产物（如 `.tmp-edge/`、`live_layout.json`、`native-patch/*.tmp`、`official-shortcuts/repair-*` 等，先确认无需保留再清理）并补全 `.gitignore`（加入 `backups/`、`.tmp-edge/`、`*.tmp` 等规则）。
    3. 如计划正式发版，走完整的版本同步清单：`CodexNativeQuotaPatch.cs ProductVersion` → 确定性编译 `.next.exe` → `npm run build && npm run build:check` → 同步 `skills/` 镜像 → 生成 `codex-usage-card.skill.zip` → 更新 `install.ps1` tag/SHA-256 → 完整回归 + 实机验收（含冷启动记录）。

---

## 附：推荐交给 Codex 执行的分步指令模板

你可以直接按阶段把以下指令发给 Codex（建议**每次执行一个 Phase**，审核 diff 和测试结果后再推进下一阶段）：

```text
请先阅读 docs/fix-and-iteration-roadmap-20261207.md 与 skills/codex-usage-card/SKILL.md。
本次只执行 Phase 0（P0-1 至 P0-3），严格遵守第 0 节的所有红线约束（保留现有未提交改动，不关闭当前运行中的 Codex，不触碰 WindowsApps）。
完成后请运行该阶段的全部验收命令，并简明汇报改动文件、测试通过/失败计数与任何需要我确认的分歧点。
```

完成 P0 后，依次将 `Phase 0` 替换为 `Phase 1（可拆为 1A / 1B / 1C 三次提交）` → `Phase 2` → `Phase 3` → `Phase 4` 即可。

## 本轮迭代记录

在独立工作树 `.runtime-test/roadmap-worktree` 的 `codex/usage-card-roadmap-20261207` 上开发。原目录的 Helper 正在运行。用发布快照找回与运行产物对应的 3.2.4 源码，保留原目录和开发中的改动。顶层安装器继续校验 v3.0.2 安装包。

| 阶段 | 本轮交付 |
| --- | --- |
| P0 | 恢复 3.2.4 的对话合计和版本自检，增加确定性编译与镜像校验脚本，移除未使用的调试依赖。 |
| P1 | 修复子代理去重、无换行的完整日志、跨周期采样、窗口断线和请求串线。隔离账号及页面，保留 IPv4/IPv6 端点，修复安装停止竞态、版本排序、图例、回复状态和诊断。区间采样的覆盖标记采用毫秒精度，入选样本仍按精确时间过滤。开发任务先停止并等待自己的 Helper 退出。 |
| P2 | 浮层重开保留周期、过期自动刷新、两级 Esc 和键盘焦点。时间可省略前导零，阈值接受中文逗号。后台收到新额度数据时可发送系统通知。维护页区分官方冷却和本机网络故障，显示重试倒计时和手动查版本入口。Pro 缺基准时可从回复徽标跳到参考设置。诊断尝试三个 PowerShell 7 入口，缺失时给出安装提示。 |
| P3 | 未登录和 API Key 模式的本机统计、每日及模型明细、快捷日期、复制摘要及 CSV/JSON。安装器支持代理下载与经 SHA-256 校验的离线包，代理工具支持状态、单次连通性检查及 PSCredential。 |
| P4 | Python 默认读取注册包元数据，修复未知窗口，延迟读取页面脚本，一次注入支持多个主窗口。恢复的 ModelDial 源码已带独立分支结果与版本化数据源回归。删除旧官方卡片渲染及样式，保留旧入口识别和升级清理。 |

本轮固定模型价格来自 OpenAI Standard 短上下文价目表。额度等值沿用区间和缺失数据规则。[OpenAI API 定价](https://developers.openai.com/api/docs/pricing?latest-pricing=standard&latest-pricing-expanded=true&site_locale=en)

首轮留待后续的事项包括系统时钟回拨后的历史续写、代理配置变更后的即时恢复、代理图形界面、预算和显示设置、用户主动清理历史与卸载数据，以及 Python 常驻多窗口维护。区间过滤继续采用精确边界，拒绝未来时间。运行中的快捷方式事务会保留其工作进程，事务结束后继续维护。卡内自检需要 PowerShell 7，安装器保留已通过回归的 Windows PowerShell 5.1 兼容。系统时区切换、IPv6 连接、真实 Codex 页面和部署待实机验收。

### 验收记录

- `scripts/sync_and_verify.ps1` 与 `-Check` 通过。两份 Helper 源码、可执行文件、页面脚本及各脚本镜像逐字节一致。Windows 文件属性显示产品版本 3.2.4，PE 子系统为 Windows GUI，候选文件未签名。
- `node --check native-patch/native_patch.js` 通过。`node --test tests/native_patch_runtime.cjs` 在隔离 Chromium 中通过 57 项。
- `python -m compileall -q codex_quota` 通过。`python -m pytest -q tests` 通过 67 项及 69 个子用例。
- Windows PowerShell 5.1 通过 15 套回归。PowerShell 7 通过安装器、官方快捷方式、网络配置及开发任务 4 套兼容回归。IPv6 HTTP 夹具因当前 Windows 拒绝回环连接而跳过，IPv6 端点筛选测试通过。
- 原目录及 Skill 镜像的 7 个源码和产物哈希与基线一致。原 Helper 的进程身份和启动时间复核一致。开发候选保存在隔离工作树，真实页面验收、部署和正式发布仍待完成。

## 第二轮收尾

| 路线项 | 交付 |
| --- | --- |
| P1 统计与账号 | 回拨后的官方采样进入独立的 UTC 日文件，旧文件保留。跨回拨区间标记缺口，只汇总回拨后可核对的采样。Helper 空闲五分钟释放本机日志索引。API Key 登录先识别模式，不提取 API Key 字段或请求账号额度。 |
| P2 和 P3 网络体验 | 设置页可选系统网络或 HTTP 代理。凭据由命令行的 PSCredential 接收，配置经 DPAPI 保存。Helper 监听配置替换，只提前结束本机网络故障的退避，保留 429 和带 Retry-After 的 503 截止时间。HTTP 代理可用 CONNECT 访问 HTTPS 目标。当前传输层只接受 HTTP 代理端点。 |
| P3 显示与预算 | 回复徽标可关闭，或切换周额度、Token、API 等值。设置页提供 12/24 小时制和测试通知。本机预算在读取相应日或周统计时检查。API 等值预算按可核对的最低值判断。 |
| P3 安装与清理 | 顶层安装器从身份吻合的计划任务沿用原路径。新完成的安装备份及网络配置备份分类保留最近五份。默认卸载保留用户数据。-RemoveSkill 删除已安装 Skill 文件，-Purge 清理插件数据，-HistoryBefore 独立删除给定 UTC 日期前的日采样。快捷方式有待恢复时保留相应证据和备份。 |
| P4 多窗口与参考数据 | Python 常驻修复按页面连接，单页重连保留其他页面。参考数据支持有界同源重定向，已确认的 Token 和 USD 分别校验，旧参考失败时主目录继续按日检查。未提供可核验基准的套餐仍显示参考缺失。 |

### 收尾验收

- `scripts/sync_and_verify.ps1 -Check` 和 `node --check native-patch/native_patch.js` 通过。候选的 Windows 产品版本为 3.2.4，Helper SHA-256 为 `D0E3EC6600EF5D96119F6250DAE48E5BA6334FB9475F662C6241FB39050AA3A1`。
- `node --test tests/native_patch_runtime.cjs` 通过 59 项，补充的系统测试通知断言也单独通过。`python -m compileall -q codex_quota` 和 `python -m pytest -q tests` 通过，含 68 项测试和 69 个子用例。
- Windows PowerShell 5.1 通过 15 套，PowerShell 7 通过 4 套兼容回归。原生回归用 Windows 文件替换事件验证网络设置热恢复。IPv6 HTTP 回环因环境拒绝连接跳过。
- 一次回归夹具误指向 Windows PowerShell 安装目录，写入被系统拒绝。夹具已改用专属临时目录并重跑。原工作区的七个源码和产物哈希与基线一致，原 Helper 的启动时间和进程路径一致。
- 候选未签名。真实 Codex 页面、系统时区现场切换、部署和发布待实机验收。公开安装器仍指向 v3.0.2。

## 原会话部署与验收

- 2026-12-07 17:05（UTC+8）在原 `Codex Usage Card` 任务的同一路径部署了候选。切换五个运行文件并逐一复核哈希，保留旧版文件和清单。C# 与界面开发源码和基线一致。Helper 24932 为单实例无窗口进程，旧客户端 23416 的创建时间仍为 00:35:53，原主页面连接保持一致。
- 真实窗口的 Doctor 显示 `Active`，1 个主窗口中 1 个本机统计入口可见。页面报告与候选一致的构建指纹，原生额度入口仍可见，官方账号正常返回本周额度。
- 在真实、可见的渲染页面完成今日与本周数据读取，验证弹层在视口内、显示设置、网络设置读取、卡内自检和两级 Esc。卡内自检报告版本匹配和入口正常。结束时恢复今日并收起弹层。
- 首次部署误将源码 SHA-256 用作界面构建指纹，校验超时后自动回滚。第二次从候选包的 `UI build` 字段读取预期值并通过。回滚和成功轮次都保留了原运行文件。
- 部署清单、备份与实机证据保存在主工作区的 `.runtime-test/deployment-roadmap-20261207-retry`。已部署的 Helper 未签名，公开安装器仍指向 v3.0.2。冷启动、实际代理切换、登录切换与前台动效观感留待相应场景验收。
