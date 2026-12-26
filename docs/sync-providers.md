# 接入新的多人同步方式

目前正式构建只启用现有 HTTP 中继。每个账号同时保留一个组，每个组使用一种同步方式。旧组无需重新加入。测试中的内存实现只在测试进程中存在，不能用于保存真实数据。

## 先确定改动位置

- 沿用现有的组、成员和快照 HTTP 协议，只更换服务端数据库时，在 [中继](../sync-relay/README.md) 侧实现存储。对照 [内存存储](../sync-relay/src/memory-store.mjs) 和 [D1 存储](../sync-relay/src/d1-store.mjs)，保持 [协议处理](../sync-relay/src/handler.mjs) 一致。
- 客户端需要用另一种方式交换数据时，在 [SyncProviders.cs](../native-patch/helper/SyncProviders.cs) 的 `Providers` 中注册一个编译进程序的 `SyncProvider` 实现。参考 [现有中继适配器](../native-patch/helper/RelaySyncProvider.cs) 和 [仅供测试的非网络实现](../tests/lib/MemorySyncProvider.cs)。配置和邀请只能选择已注册的标识。
- [UsageSync.cs](../native-patch/helper/UsageSync.cs) 负责登录检查、组密钥、加密与解密、回执、去重、缓存、退组交接、重试和调度。所有方式共用账本、缺口、计费、校准和团队报价。不要在适配器中再计算一份用量。

## 身份与兼容

| 项目 | 现有中继 | 新方式 |
| --- | --- | --- |
| 选择方式 | 旧配置缺少 `provider` 时读取为 `relay`，保留原 `relayUrl` | 明确使用独立、稳定的 `provider` 标识和规范化后的 `endpoint` |
| 邀请 | 保持 `codexbar-sync://v1/` 和原八个字段 | 使用 `codexbar-sync://v2/` 并携带 `provider`，不接受与邀请冲突的选择 |
| 组标识 | 保留原始组号和旧交接文件路径 | 对外用 `remoteGroupId`，对内用 `ScopedGroup` 根据方式、端点和远端组号生成的 `groupId` |
| 网络 | 后台依赖网络，手动操作仍可使用合法本机回环地址 | 用 `RequiresNetwork` 表明离线时能否读写。官方额度和网站参考数据依然要求联网 |

端点会进入邀请，必须能由不同设备还原为同一个公开标识。设备本地路径、密钥和带凭据的地址不能用作端点。需要设备本地路径时，把公开标识映射到各自的本地配置。`NormalizeEndpoint` 应能重复执行且不访问网络。不要把原始组号用于新方式的团队报价、缓存校验或历史交接。

仅缺少选择字段的旧配置适用兼容逻辑。未知、空值或错误类型会报告 `SYNC_PROVIDER_UNSUPPORTED`，停止收发并保留文件。旧版 IPv6 中继仍可离线退组。窗口提交操作时附带同步方式、组号和自己的成员号。切组后只刷新状态，不能把撤销或退组动作重放到新组。

## 适配器要实现的行为

`SyncTarget` 提供端点、远端组号、本人成员号和本次操作所需的凭据。管理员操作和普通收发使用各自的权限。适配器无需获取组密钥、明文账本、会话正文或其他账号配置。`Describe` 仅返回可展示的字段。

| 操作 | 调用方需要什么 |
| --- | --- |
| `CreateGroup`、`AddMember` | 返回远端组号、成员号和成员凭据。建组另需回传账号摘要。按需实现 `ValidateAdminSecret` |
| `ListMembers`、`RevokeMember` | 返回所属组及成员列表，撤销时确认目标成员和撤销时间。撤销后旧凭据不可再读写。处理退组后重入时保留前任身份的证明 |
| `Read` | 接受 `SnapshotQuery`。全量读取返回 `SnapshotRead(page, revision)`。版本未变或仅心跳时使用 `SnapshotRead(null, null, presence)`，保留已有快照 |
| `Write` | 保存密文、可选的计费附件和内容摘要。校验 `expectedHash`，返回远端组号、成员号、内容摘要和更新时间。只有回执一致才能推进本地上传进度 |

- 全量页含 `groupId`、毫秒时间 `serverTime` 和 `snapshots` 数组，按协议提供 `ownerMemberId`、`conditionalWrites`、`presence` 和本成员专属的 `joinBlob`。最多 32 条快照，成员号唯一。分页存储应先取齐同一版本的所有页。空数组代表确实没有快照，读取失败要报告错误。
- 版本标识由适配器定义，沿用磁盘字段 `etag`。快照、附件或撤销影响读取结果时必须使旧版本失效。心跳可单独更新在线状态，不能推进完整同步时间。扫描凭证与其首次收件时间必须对应，同一凭证重复发送不能延长覆盖范围。
- 新实现应在同一个原子操作中比较旧摘要并写入。`expectedHash == null` 只允许首次创建。冲突返回 `SyncError("LOCAL_USAGE_UNAVAILABLE", "CONFLICT")`，保留已确认进度和待上传内容。只有实际保证原子条件写入时才能声明 `conditionalWrites`。旧中继的写前复查仍有并发窗口。
- 接入具体服务时需落实权限撤销、条件写入、超时、大小限制和错误映射。若底层只有文件复制能力，还需解决并发写入和成员身份问题，不能仅复制一个共享 JSON 文件就视为已完成同步。

## 验收

1. 在 [同步专项](../tests/usage_sync_regressions.ps1) 中沿用 [双端场景](../tests/lib/SyncProviderChecks.cs)，用临时目录和合成日志验证建组、邀请、双向收发、心跳、撤销、退组重入和重复计量。让两个端点故意返回相同的组号和成员号，校验缓存、报价、后台任务、旧窗口和交接文件相互隔离。
2. 验证未知方式零请求、错组与重复成员拒收、写入冲突后重试、认证失效和断网恢复。保留旧版邀请、旧缓存、旧中继和 IPv6 离线退组回归。新实现还需验证其实际存储的跨进程并发与故障恢复。
3. 正式开放新方式前，同步更新 [设置入口](../native-patch/ui/sync-settings.js)、[诊断脚本](../scripts/doctor_usage_card.ps1) 的识别规则和 [隐私说明](../PRIVACY.md)。按 [项目体检计划](project-health.md) 更新镜像并运行完整回归。

若需额外核对上传对象经过 Worker 序列化后是否保持一致，可在仓库根目录运行下列命令。该模式在测试进程内往返序列化，真实子进程的读写由 [Worker 专项](../tests/usage_worker_regressions.ps1) 验证。

```powershell
$previous = $env:CARD_WORKER_TEST
try {
    $env:CARD_WORKER_TEST = '1'
    ./scripts/test_all.ps1 -Only 'usage_sync_regressions'
} finally {
    $env:CARD_WORKER_TEST = $previous
}
```
