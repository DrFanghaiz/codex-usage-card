# ModelDial 周参考数据

助手直接匿名读取 ModelDial 的订阅页。项目尚未启用 GitHub 快照，自动检查和手动重试均跳过该请求。快照导出和校验仍可用于离线核对。

接口使用版本 1、`period: "week"` 和 `source: "modeldial"`。`plans` 与 `apiPlans` 按 Plus、Pro 100、Pro 200 和 Pro 500 存放模型的每周 Token 和 USD 等值，`lastSuccessAt` 为原始数据的核对时间，`catalogSourceUrl` 为数据来源。`legacy` 单独保存旧 Pro 20x 的参考、核对时间和来源。

## 生成与发布

使用当前源码编译 Skill 的 Helper 后，从项目目录运行：

```powershell
powershell.exe -NoProfile -File scripts/export_modeldial_weekly.ps1
```

默认输出 `.runtime-test/modeldial-weekly-v1.json`。生成器和 Helper 共用同一份数据读取与校验逻辑。只有两类参考均通过校验才替换输出。发布订阅数据前确认可再发布范围，再把验收通过的 JSON 放到约定路径。ModelDial 公布的 CC BY 4.0 许可明确覆盖雷达快照。[数据许可](https://modeldial.com/data-license)

## 多来源核对

维护者可以用 Python 3.11 及以上版本核对公开数据。先生成上面的周参考文件，再在仓库根目录运行以下命令。

```powershell
python scripts/diagnostics/audit_weekly_references.py --online --modeldial .runtime-test/modeldial-weekly-v1.json
```

省略 `--modeldial` 时只核对外部来源。离线核对可用 `--aicharts` 和 `--valuerank` 指定本地公开 JSON，无需 `--online`。工具向标准输出写 JSON 报告，不读取安装目录、登录信息、账本或同步组，结果不进入报价、滑动校准或客户端更新。

- [AICharts](https://aicharts.io/api/subscriptions) 仅取 Codex 的周美元汇总，保留样本覆盖、周期数及子代理口径。检查 `partialMeter` 和来源说明，不能仅凭置信标签判定完整一周。
- [ValueRank](https://valuerank.alolabs.dev/data/) 只用于追溯原始来源、模型、证据日期和推算标记。保留不同出处，合并相同来源记录。月度换算不能直接填入周价。
- [Wokey](https://wokey.ai/codex-usage-limits?lang=zh) 由维护者手动核对套餐、样本区间和模型构成。混合模型的周美元中位数及排除缓存的 Token 数不参与单模型定价。

`sources` 给出各来源的状态，`coverage` 按套餐、模型列出可核对的字段。核对时间、整包日期和样本日期分开，未知的样本日期留空。相同模型名也可能采用不同速度或子代理范围，不能据此自动平均或换价。当前没有已通过独立周期验证的替代报价。

已知计量规则调整日期时，加 `--since YYYY-MM-DD` 可逐条标记证据日期。字段 `dateScope` 为 `older` 表示早于调整日，`in_range` 表示当天或以后，`unknown` 表示无法核实。命中缓存也会重新判断，下载成功不代表证据仍适用。

仅 `--online` 会匿名访问以上两个 JSON 接口。各自的核对记录和 ETag 保存在 `.runtime-test/reference-audit`，可用 `--cache-dir` 修改。某一源失败时，报告保留其上次成功记录并标为 `stale`，无缓存时标为 `error`。其他源仍会核对，整个命令返回 1。客户端不会发出这些请求。

## 改版兼容

助手 根据当前页面的模块清单和脚本标签定位同站资源，以明确的周额度字段识别数据。页面默认为月视图时，仍可读取独立的周数据字段。当前套餐要求匹配套餐、月费、模型及 USD 口径。旧 20x 要求独立旧记录或来源明示的迁移和可核验的同模型前序数据。当前 Pro 200 的新模型不会自动归到旧 20x。

订阅页和脚本分块读至文件末尾，整份文件和模块清单均无固定长度上限。优先从 SubscriptionPage 清单末尾提取去重的同源脚本地址，再补充脚本标签中的地址，最多请求 16 个候选。跳过无关套餐和模型，保留目标记录并检查后续冲突。下载的脚本只按文本解析。

单个目标片段最多 65,536 个字符，网页和脚本保留的相关内容分别最多 1,048,576 和 4,194,304 个字符。导入的 JSON 快照最多 524,288 个字符，本地缓存读取上限为 524,288 字节。网络请求仍有超时限制。

## 刷新与故障提示

当前套餐与旧版参考独立保留上次成功结果。当前套餐核对成功后间隔 24 小时检查，失败后依次等待 1、3、6 小时。手动重试保留 10 秒间隔，等待期间可继续查看本地统计或切换时间范围。新请求取代旧请求，过期回复不会覆盖当前结果。

设置页会显示网络异常、未找到数据源或校验失败。无法归类的错误和旧缓存仍显示更新失败。鼠标悬停可查看上次成功、上次尝试和下次检查时间。
