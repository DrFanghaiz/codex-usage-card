# 用量卡的回归验证

改动套餐、基准、计费、Worker、预览或成员刷新等共享路径时，先确定哪些账号和窗口共用这段逻辑。在实现前用一次性数据复现问题，保留能在修复前失败的行为测试。不要连接真实同步组或改动已安装的 Helper。

- 同时检查单人 Plus、本机 Pro 及启用同步的 Pro。涉及档位时覆盖 Pro 200 旧报价升级、历史日期锁价和切档。涉及计费时分别断言状态显示与实际扣费区间，保持 MaxGap 和校准门槛，除非用户明确要求调整。
- 修改区间估算或分段报价时，用同一自然日内两次不同的有效报价验证重置前后均有用量。固定输入，分别核对本机、各成员及合计的全天未舍入结果等于各段之和。缺报价和跨未确认边界的五分钟桶必须能解释未计价数量。验证旧周期不借新价、离线成员补收、重复刷新及历史报价回滚。
- 修改周期识别、预览或报价时，运行 `tests/weekly_cycle_context_regressions.ps1`。固定账号、证据版本和采样截止时间，分别裁切查询左右端点。冲突记录不能成为新起点，区间外样本不能用于计算区间增量。对照含争议前缀的四条和二十五条样本，检查本机与 v3 成员的精确计价边界、真实 Worker 生成的报价和跨进程恢复。
- 改动周周期或套餐报价时，重放已用 100% 时单个成员截止时间偏移后恢复的场景，包括偏移仍在末尾、连续偏移、乱序和重复副本。对照自然到期、提前重置和同截止重置卡。预置旧版误写的周期和团队报价，检查写入失败回滚、重启恢复、预测原价与日期、团队各日覆盖。首个有效采样可以晚于周期起点，重放同步未完成时必须核对训练和验证记录仍完整。未确认的时段不能被成员扣费区间或单独的 5 小时读数跨过。
- 跨进程写入要运行实际发布用的 Worker，检查临时目录里的套餐历史、周期文件和团队报价。模拟返回值只能证明调用方的行为。
- 改动登录识别时，验证 API 冷启动、官方账号切到 API 再切回、第三方提供商和 CC Switch 接管。检查旧窗口退出、后台停止扫描和恢复后的首次上传。独立的 API 记录不能扩大订阅缺口，混合来源和真正缺失的订阅记录仍需保护。
- 改动缺口或滑动校准时，用真实 Worker 和 v3 收发验证未知起点、已知终点、重复副本和整日保护的并集。还要重放一个成员遮住全部样本后跨日、旧版已写初始价、部分补齐、全部恢复和付费纠正。分别断言有效样本、验证样本、沿用价格及原始日期，核对预览与团队报价。
- 对照有、无独立证据的历史样本，连续引入两笔无关首累计并跨日。核对首累计与扫描同槽、同价同总量的用量更正、同一成员同时有缺口和更正、重算前的历史误差。升级失败后核对旧样本、周期参考和团队报价，失败启动新增的文件不得被旧版误读。
- 首笔累计值的逐笔核销要覆盖两次 Worker 启动、乱序或冲突的响应副本，以及升级时缺失、之后原样返回的日志。同步时旧槽与新区间取并集，单纯的保留标记不替代缺口证据。当前和历史误差都要验证组主、成员、档位、周期与计算时间。
- 对同一组逐笔响应，分别延迟首次认证、打断登录连续性、插入其他账号的采样。分开断言缺口范围、已归属用量和能否解除保护。还要检查新快照已到、校准尚未重算时的误差显示。
- 首次累计前超过 512 笔时，跨 Worker 重启检查完整链和跨批重复响应。让同路径日志被覆盖，再让旧页改名返回，核对原时段用量不丢不重。同一笔更正分别直接写入、先清空和先写文件头，中间都要扫描核对，最终只计更正值，保留其余时段。切号再切回要分别读取两个账号的缺口和用量。同步附件超限时，让两种格式各保留一个同日独有槽，核对本机和接收端都没有漏掉。
- 改动缺口或样本复核时，运行 `tests/rule24_calibration_regressions.ps1`。旧样本无证明时，分别让两条独立开放缺口只补齐一条、全部收窄并重启。检查缺口仍保留、证明仅在完整重扫时补建、旧验证不会给替换后的报价打分。官方历史缺整周、一天或一个端点时保留原证明。多副本的用量只计一次，保护区间取并集。离线探针必须先准备账本，再区分已提交报价与只读预览。
- 升级账本规则时，同时验证旧库重算和故障回滚。让新版在临时目录实际写库后再触发安装失败，检查旧版能打开恢复的库、保留 WAL 中已提交的数据并补入新日志。不能只核对程序文件。
- 修改分页识别或归档兼容时，保留真实文件名结构。相同内容分别以单 ID 和 `线程UUID_分页UUID` 写入普通、压缩文件，用实际 Worker 和 v3 收发核对结果。覆盖旧库已有行末坐标但缺分页 ID 的待提交批次、原文件离线且保留旧帧、等价和冲突副本。分别断言缺口范围、逐笔用量、训练与验证阻断以及重启后的结果。只有合成数据通过时，不得宣称成员原库已恢复。
- 异步刷新要覆盖两种完成顺序、切换账号或档位、相同输入重复执行。用可控的暂停点检查首屏和成员数据何时可见，检查重复请求是否触发完整重算。只验证最终画面会漏掉等待和重复工作。
- 改动更新配置、线路选择、自更新或网络/中继地址校验时，必须覆盖以下自动回归并避免靠人工复核：
  - **共享回归**：同时运行 `api_mode_regressions`（验证休眠与旧会话无意外配置写入）、`release_update_regressions`、`self_update_regressions`、`network_helper_regressions`、`network_configuration_regressions`、`usage_sync_regressions`、`test:runtime` 与 `test:doc-links`。
  - **升级兼容**：验证首次安装/升级初始化与已初始化持久化标记；模拟 v3.7.10 旧 IPv6 中继配置升级，确认启用和停用成员均可离线退组并保留原身份路径、交接/历史及 pending 证明，退组写失败保留可重试状态，可重新加入合法组且重入不重计；旧显式 IPv6 网络代理与旧中继需明确提示不兼容且不静默改写网络配置；旧 `release-state.json` 缺少 `archiveSha256` 时须先重新拉取精确授权版本。
  - **禁止代理请求数为零**：显式选择「仅 GitHub」（`direct`）在配置占用、损坏、超大、未知版本、消失及进程重启后均不得回退为 `auto`，且向第三方加速站发出的请求数必须严格为 0；GitHub 发布元信息与 `install.ps1` 严格直连 GitHub（含 raw/API 回环互备），第三方代理不得收到安装脚本请求；旧 IPv6 中继不得产生任何 IPv6 网络请求。
  - **异步乱序与并发**：用可控暂停点和 Playwright 验证配置短锁不阻塞网络检查、页面仅提交变更字段（代理与自定义地址同提）、窗口内顺序保存、按 revision 拦截乱序回执与广播、后台检查不清空草稿、发起窗口关闭仍向其他窗口广播；自更新覆盖后台统一状态与唯一 `taskId`、136 秒仍在下载时主动查状态而非误判失败、状态查询不触发检查或安装、切线重试字节进度重置、窗口重开与重复点击。
  - **全量发布验收**：改动后先执行 `./scripts/sync_and_verify.ps1` 更新镜像，发布前须全量通过 `./scripts/test_all.ps1`（零失败、零跳过，含 Markdown 相对链接检查），标必更前由 `scripts/require_update.ps1` 核验对应 tag 的安装脚本 `$releaseTag`、`$expectedSha256`、GitHub API 资产摘要与实际 ZIP 摘要三者一致。
- 复核委派结果时，主代理独立检查最终差异，重跑原始失败场景，检查对相邻套餐和同步的影响。把真实账号实测、隔离测试和静态推断分开报告。

## 更新清单签名

- 正式发布时遵循 [签名与回退流程](docs/update-manifest-signing.md)。使用 `scripts/release.ps1 -UpdatePins -SignManifest` 生成签名清单，必更版再加 `-ManifestRequired`，通过 `scripts/require_update.ps1` 传入已签名清单和对应公钥。普通版若保留旧的最低必更版本，按文档分步生成并核对最低版本。
- 不输出私钥或恢复码。签名及恢复测试只用隔离密钥。修改签名流程时覆盖 `ps7:manifest_local_key` 和 `ps51:update_manifest_and_diagnostics_regressions`，确认签名、备份恢复和打包 Helper 实际验签通过。

## Windows 验证入口

改动源码后运行 `./scripts/sync_and_verify.ps1` 更新仓库镜像。共享路径的本地回归可在 PowerShell 7 执行以下命令，另加受影响的专项套件。

```powershell
./scripts/test_all.ps1 -Only 'helper:sync_and_verify','test:runtime','test:doc-links','api_mode_regressions','release_update_regressions','self_update_regressions','network_helper_regressions','network_configuration_regressions','ledger_host_login_transitions','ledger_rollback_regressions','machine_ledger_regressions','usage_worker_regressions','calibration_concurrency_regressions','usage_sync_regressions','modeldial_reference_regressions','reference_plan_regressions','local_usage_regressions','recent_usage_regressions','cycle_recovery_regressions','billing_phase_refresh_regressions'
```

`npm run test:ci` 单独运行不覆盖 Windows Worker 或浏览器。新增的 `tests/*_regressions.ps1` 须在 `scripts/test_all.ps1` 注册，浏览器用例放在 `tests/runtime/*.test.cjs`。报告失败和跳过项，未运行的检查不能计入通过。
