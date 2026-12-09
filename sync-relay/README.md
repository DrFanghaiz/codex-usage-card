# Codex-bar 用量同步中继

客户端在本地加密用量快照，中继只保存每位成员最近一次上传的 `blob`。两种部署方式提供相同的 v1 API，服务本身没有第三方 npm 运行时依赖。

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
