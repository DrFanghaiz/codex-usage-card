# 用量卡的回归验证

改动套餐、基准、计费、Worker、预览或成员刷新等共享路径时，先确定哪些账号和窗口共用这段逻辑。在实现前用一次性数据复现问题，保留能在修复前失败的行为测试。不要连接真实同步组或改动已安装的 Helper。

- 同时检查单人 Plus、本机 Pro 及启用同步的 Pro。涉及档位时覆盖 Pro 200 旧报价升级、历史日期锁价和切档。涉及计费时分别断言状态显示与实际扣费区间，保持 MaxGap 和校准门槛，除非用户明确要求调整。
- 跨进程写入要运行实际发布用的 Worker，检查临时目录里的套餐历史、周期文件和团队报价。模拟返回值只能证明调用方的行为。
- 改动登录识别时，验证 API 冷启动、官方账号切到 API 再切回、第三方提供商和 CC Switch 接管。检查旧窗口退出、后台停止扫描和恢复后的首次上传。独立的 API 记录不能扩大订阅缺口，混合来源和真正缺失的订阅记录仍需保护。
- 改动缺口或滑动校准时，用真实 Worker 和 v3 收发验证未知起点、已知终点、重复副本和整日保护的并集。还要重放一个成员遮住全部样本后跨日、旧版已写初始价、部分补齐、全部恢复和付费纠正。分别断言有效样本、验证样本、沿用价格及原始日期，核对预览与团队报价。
- 首笔累计值的逐笔核销要覆盖两次 Worker 启动、乱序或冲突的响应副本，以及升级时缺失、之后原样返回的日志。同步时旧槽与新区间取并集，单纯的保留标记不替代缺口证据。当前和历史误差都要验证组主、成员、档位、周期与计算时间。
- 对同一组逐笔响应，分别延迟首次认证、打断登录连续性、插入其他账号的采样。分开断言缺口范围、已归属用量和能否解除保护。还要检查新快照已到、校准尚未重算时的误差显示。
- 升级账本规则时，同时验证旧库重算和故障回滚。让新版在临时目录实际写库后再触发安装失败，检查旧版能打开恢复的库、保留 WAL 中已提交的数据并补入新日志。不能只核对程序文件。
- 异步刷新要覆盖两种完成顺序、切换账号或档位、相同输入重复执行。用可控的暂停点检查首屏和成员数据何时可见，检查重复请求是否触发完整重算。只验证最终画面会漏掉等待和重复工作。
- 复核委派结果时，主代理独立检查最终差异，重跑原始失败场景，检查对相邻套餐和同步的影响。把真实账号实测、隔离测试和静态推断分开报告。

## Windows 验证入口

改动源码后运行 `./scripts/sync_and_verify.ps1` 更新仓库镜像。共享路径的本地回归可在 PowerShell 7 执行以下命令，另加受影响的专项套件。

```powershell
./scripts/test_all.ps1 -Only 'helper:sync_and_verify','test:runtime','api_mode_regressions','ledger_host_login_transitions','ledger_rollback_regressions','machine_ledger_regressions','usage_worker_regressions','calibration_concurrency_regressions','usage_sync_regressions','modeldial_reference_regressions','reference_plan_regressions','local_usage_regressions'
```

`npm run test:ci` 单独运行不覆盖 Windows Worker 或浏览器。新增的 `tests/*_regressions.ps1` 须在 `scripts/test_all.ps1` 注册，浏览器用例放在 `tests/runtime/*.test.cjs`。报告失败和跳过项，未运行的检查不能计入通过。
