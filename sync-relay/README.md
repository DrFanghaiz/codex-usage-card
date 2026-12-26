# Codex-bar 用量同步中继

客户端在本地加密用量快照，中继只保存每位成员最近一次上传的 `blob`。两种部署方式提供相同的 v1 API，服务本身没有第三方 npm 运行时依赖。

## 公共更新检查

`GET /v1/update` 无需登录，不读写成员数据。返回 `{"requiredVersion":"3.5.0"}` 或 `{"requiredVersion":null}`，与同步心跳共享一分钟的版本缓存。该接口保留给旧客户端。自 v3.7.11 起，后台助手每五分钟按下载线路读取 GitHub 发布附件中的必更标记。同步心跳仍可提供版本提示，实际安装前由客户端向 GitHub 核实发布信息并校验安装包。

## 防止旧快照覆盖新用量

`GET /v1/groups/{groupId}/snapshots` 的 200 响应包含 `conditionalWrites: true`。客户端向 `PUT /v1/groups/{groupId}/snapshot` 提交 `expectedHash` 时，中继只在该成员当前的 `contentHash` 与之相符时写入。首次上传传 `null`，只允许新建。若其他客户端已抢先更新，中继返回 HTTP 412，保留当前快照、在线状态和扫描回执。客户端应重新拉取并核对用量后再上传。旧客户端省略该字段时仍按原方式写入。

## 扫描时间

快照 GET 的 200 响应可包含 `ownerMemberId`。中继记录建组者身份，并在建组者被撤销时更新 ETag。旧组仅在恰好一名成员与组创建时间戳相同且仍有效时返回该字段，重名或昵称不影响判断。D1 自动补充 `groups.owner_member_id`。客户端缺少该字段时使用本地估算，不能从快照内容推断管理员身份。

新版客户端在快照 GET 请求中可选发送 X-Codex-Scan。中继通过在线状态转发，兼容 200 和 304，快照 ETag 不变。客户端验证该记录与组、成员及加密快照的绑定。普通心跳不能代替扫描。新凭证立即记录首次收件时间。重复心跳不会推进该时间，在线状态仍按两分钟合并写入。

每次成功上传时，中继会一并保存主快照和附件的密文摘要。即便两次上传的用量和毫秒时间相同，密文变化也会更新 ETag，接收方能重新取得匹配的快照。D1 自动补充 `members.scan_receipt`、`members.scan_received_at` 和 `members.snapshot_digest`。升级前的快照沿用原 ETag，直到该成员下一次成功上传。旧客户端可继续使用。

## 首次上传中断后的恢复

首次上传前，客户端可随时间戳为零的 `X-Codex-Scan` 发送 `X-Codex-Join`，其中包含不超过 8192 个字符的加密恢复信息。中继将两者一起保存，后续心跳或重复加入不会覆盖。仅该成员本人的快照 GET 200 响应可带回 `joinBlob`，恢复时应省略 `If-None-Match`。首次成功上传或撤销成员时清除恢复信息。D1 自动补充 `members.join_blob` 列。

## 同步诊断

快照 GET 可附带 `X-Codex-Sync`，格式为版本、错误码和上次完成扫描的 Unix 秒数，使用冒号分隔。例如 `3.4.1:OK:1797728400`。未扫描用 0 表示。只接受固定错误码，不接收日志、路径或异常文本。中继自动补充 `members.sync_status`，同组成员通过 200 或 304 响应读取，管理员也可从成员列表查看。携带活动状态的心跳未上报有效诊断时，清除旧版本号和错误码，普通快照读取保留上次诊断。自报时间不参与计费或延长已验证的用量覆盖。

## 心跳中的必更提示

新版客户端请求 `GET /v1/groups/{groupId}/snapshots` 时附带 `X-Codex-Update-Hint: 1`。中继仅向固定的 GitHub 公开发布地址读取必更标记，不转发成员凭据和用量。最新正式版标记返回 404 时，继续读取独立的 `required-policy` 最低版本指针。每个运行实例按需缓存结果 60 秒，并发请求共用一次查询。查询超时（2 秒）、标记缺失或格式异常时照常同步，省略提示。

成功时，200 和 304 响应均可附带 `X-Codex-Required-Version`。该值不参与 ETag，也不授权安装。无需修改数据库或配置新密钥。旧客户端不请求提示。

## Cloudflare Workers + D1 快速部署

准备一个已登录 Wrangler 的 Cloudflare 账号和密码管理器生成的随机管理员密钥。小组可从免费套餐开始，实际用量受平台配额限制。[D1 入门](https://developers.cloudflare.com/d1/get-started/)

1. 在仓库根目录运行以下命令创建数据库。

   ```sh
   cd sync-relay
   npx wrangler d1 create codex-bar-sync --update-config=false
   ```

2. 将输出的数据库 UUID 填入 `wrangler.toml` 的 `database_id`，绑定名保留为 `DB`。

3. 初始化远程数据库，按提示输入管理员密钥并部署。如果 Wrangler 提示首次创建同名 Worker，确认创建。

   ```sh
   npx wrangler d1 execute codex-bar-sync --remote --file=schema.sql
   npx wrangler secret put ADMIN_SECRET
   npx wrangler deploy
   ```

4. 访问部署输出地址的 `/v1/health`，应返回 `{"ok":true,"version":1}`。管理员使用 `Authorization: Bearer <ADMIN_SECRET>` 调用建组和成员管理接口。[D1 命令](https://developers.cloudflare.com/workers/wrangler/commands/d1/) · [Worker 密钥](https://developers.cloudflare.com/workers/configuration/secrets/)

5. **从旧版中继升级（补充在线/运行中状态列）**：已有 D1 数据库执行一次迁移并重新部署即可，完全向后兼容旧客户端：

   ```sh
   cd sync-relay
   npx wrangler d1 execute codex-bar-sync --remote --file=migrations/0002_presence.sql
   npx wrangler deploy
   ```

## 自托管 Node / VPS

需要 Node.js 18 或更高版本。在仓库根目录运行下面的命令。PowerShell 7 会隐藏输入的管理员密钥。

```powershell
$env:ADMIN_SECRET = Read-Host -MaskInput '管理员密钥'
node sync-relay/src/node-server.mjs --data-file ./relay-data/state.json
```

Linux VPS 可通过服务环境注入 `ADMIN_SECRET`，然后运行以下命令。服务用户需要能写入数据目录。

```sh
node sync-relay/src/node-server.mjs --data-file /var/lib/codex-bar-sync/state.json
```

默认监听 `127.0.0.1:8787`。使用 `HOST`、`PORT`、`DATA_FILE` 或对应的 `--host`、`--port`、`--data-file` 覆盖配置。一个数据文件只供一个进程使用，省略数据文件会在重启后丢失内存中的组、成员和快照。公网访问应通过 HTTPS 反向代理，以保护请求中的 Bearer 令牌。

## 密钥和访问范围

- 加密与解密由客户端完成，解密密钥保留在客户端。服务端仍可见账号哈希、成员标签、时间戳、内容哈希和密文大小。
- 每个组最多有 32 名活跃成员，含建组者。创建成员时只返回一次随机令牌，数据库仅保存其 SHA-256 摘要。所有活跃成员可读本组快照，每人仅能更新自己的快照。
- 撤销成员会同时删除其服务端快照并使旧令牌失效。已经下载到设备的数据仍在设备上。若需更换已分发的解密密钥，应在客户端轮换。

在仓库根目录运行 `node --test tests/sync_relay.test.mjs`。D1 测试使用 Python 3 标准库的 SQLite 执行实际 SQL，需要 SQLite 3.35 或更高版本。部署服务无需 Python。
