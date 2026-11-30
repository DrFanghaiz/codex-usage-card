# ModelDial 周参考数据

用量控件优先读取项目 `main` 分支的 `data/modeldial-weekly-v1.json`。接口使用版本 1、`period: "week"` 和 `source: "modeldial"`。`plans` 与 `apiPlans` 按 Plus、Pro 100、Pro 200 和 Pro 500 存放模型的每周 Token 和 USD 等值，`lastSuccessAt` 为原始数据的核对时间，`catalogSourceUrl` 为数据来源。`legacy` 单独保存旧 Pro 20x 的参考、核对时间和来源。

## 生成与发布

使用当前源码编译 Skill 的 Helper 后，从项目目录运行：

```powershell
powershell.exe -NoProfile -File scripts/export_modeldial_weekly.ps1
```

默认输出 `.runtime-test/modeldial-weekly-v1.json`。生成器和 Helper 共用同一份数据读取与校验逻辑。只有两类参考均通过校验才替换输出。发布订阅数据前确认可再发布范围，再把验收通过的 JSON 放到约定路径。ModelDial 公布的 CC BY 4.0 许可明确覆盖雷达快照。[数据许可](https://modeldial.com/data-license)

## 改版兼容

没有可用快照时，Helper 根据当前页面的模块清单和脚本标签定位同站资源，以明确的周额度字段识别数据。页面默认为月视图时，仍可读取独立的周数据字段。当前套餐要求匹配套餐、月费、模型及 USD 口径。旧 20x 要求独立旧记录或来源明示的迁移和可核验的同模型前序数据。当前 Pro 200 的新模型不会自动归到旧 20x。

候选最多请求 16 个，页面、脚本和 JSON 分别限制在 1 MiB、1.5 MiB 和 512 KiB。过旧、口径不匹配或早于本地核对时间的快照不会覆盖缓存。两个分支独立保留上次成功结果。外部同步仍按 24 小时成功间隔和 1／3／6 小时失败退避运行。
