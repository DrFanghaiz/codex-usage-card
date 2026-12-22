# Codex Usage Card 隐私政策

Codex Usage Card 是第三方 Windows 工具。后台助手在本机统计用量，不向项目维护者或同步中继上传对话正文、原始会话日志或 Codex 登录凭据。

## 本机处理

助手读取 Codex 会话和归档日志、登录状态与配置，在本机保存用量索引、模型统计、额度采样和设置。它通过仅监听本机的调试端口在 Codex 窗口中显示卡片。手动复制或导出的统计由你保管。

## 联网请求

所访问的服务及你使用的代理可能看到 IP 地址、请求时间等连接信息。部分请求会携带工具版本。

| 功能 | 目的地和发送内容 |
| --- | --- |
| 官方额度 | 使用受支持的官方登录时，助手向 ChatGPT 的额度接口发送当前登录的访问令牌和账号 ID，以查询剩余额度。参见 [OpenAI 隐私政策](https://openai.com/policies/privacy-policy/)。 |
| 额度估算 | 助手从 [ModelDial](https://modeldial.com/subscriptions?period=week&view=insights) 获取公开参考数据，在本机计算估算值。请求不附带你的用量或登录凭据。 |
| 安装和更新 | 助手通过 [Cloudflare](https://www.cloudflare.com/privacypolicy/) 托管的项目中继查询必更版本，并从 [GitHub](https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement) 获取发布信息、安装脚本和发布包。即使未加入同步组，助手也会检查更新并自动安装经校验的必更版本。查询必更版本无需提交成员信息。 |
| 可选的多人同步 | 创建或加入同步组后，成员通过组指定的中继交换加密用量汇总、额度采样和在线状态。组内成员可以查看共享统计。中继可见账号哈希、成员标签、时间戳、版本、同步状态、内容哈希和密文大小。请先确认中继运营方及其隐私政策。 |

## 停止共享与清理数据

可以在卡片设置中停用同步或退出同步组。管理员移除成员后，[项目中继](sync-relay/README.md)会删除其服务端快照，其他成员已下载的副本仍可能保留。关闭同步不会停止独立更新检查。

[卸载后台助手](README.md#命令行自检代理配置与卸载)可停止后台请求。默认卸载保留配置、历史采样和备份。需要进一步清理时，请先备份所需数据并查看卸载选项。卸载不会删除原始 Codex 会话日志。

如有疑问，请联系[项目维护者](https://github.com/DrFanghaiz)。请勿在公开问题中粘贴登录凭据、邀请码或原始日志。
