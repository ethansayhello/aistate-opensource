# 自建环境与升级

**简体中文** · [English](configuration.en.md)

仅使用 Mac 菜单栏或手机演示模式可以跳过公网配置。自建服务请先按 [README](../README.md#自建中继) 启动 Node.js 中继，确认回环地址的 `/health` 响应正常。

## 本地配置文件

参阅[首次运行指南](quick-start.md)。[配置读取脚本](../scripts/project_config.py)按字段查找同名环境变量、项目根目录 `.env.local.json`、外部 `../aistate-local/development/.env.local.json` 和默认值。省略字段会继续查找，空字符串会覆盖下层。使用 `bash scripts/setup.sh` 或 `bash scripts/setup.sh --external` 初始化，已有文件会保留。可将 `AISTATE_LOCAL_DIR` 设为仓库外的绝对路径。

Mac 本地签名依次读取 `AISTATE_SIGN_IDENTITY`、项目内 `.env.macos-signing` 和外部 `signing/.env.macos-signing`。签名文件仅写一个证书指纹。私有目录权限设为 700，文件设为 600。下方演示创建外部文件。请勿在构建配置中保存密码、令牌或密钥。

首次配置可在项目根目录执行以下命令。若文件已存在，请直接编辑原文件。示例主机仅用于说明，投入使用前请替换。

```bash
(
  umask 077
  set -C
  base="${AISTATE_LOCAL_DIR:-$PWD/../aistate-local}"
  mkdir -p "$base/development" "$base/signing"
  cat > "$base/development/.env.local.json" <<'JSON'
{
  "AISTATE_RELAY_HOST": "relay.example.org"
}
JSON
)
python3 scripts/project_config.py >/dev/null
```

服务端独立运行，不读取客户端的 JSON。请通过服务管理器的受限环境文件配置 [中继参数](../README.md#公网部署)。将 `APNS_KEY_FILE` 指向私钥文件。后台账户存储在数据目录中，初始登录凭据单独生成，不能在客户端构建文件中配置。打包时只选取已审核的源码，不要直接压缩整个工作目录。

## 构建客户端

以下示例假设自建中继位于 HTTPS 根路径。请把示例主机替换为自己的地址。在同一终端执行，确保所有构建拿到一致的配置。

```bash
export AISTATE_RELAY_HOST=relay.example.org
export AISTATE_ENV=production
bash scripts/build-macos.sh --build-only
python3 scripts/generate-apple-project.py
```

- iPhone 未配对时默认显示 GitHub 最新发布页。若要改用自己的 Mac 下载页，请在本地 JSON 配置中添加 `"AISTATE_DOWNLOAD_HOST": "downloads.example.org"`，也可以通过同名环境变量设置。App 将打开该主机的 HTTPS 根页面，配对和同步地址保持不变。
- 主机只填写域名或 IPv4，不含协议、端口、路径和认证信息。构建脚本会把主机写入应用的 Info.plist。任何人都能查看该值。
- Mac 可在本地 JSON 中设置 `"AISTATE_MAC_ENV": "production"` 或 `"test"`，让重建沿用与手机配对的环境。命令行 `AISTATE_ENV` 优先。两套环境的配对和发送队列独立。此项不改变手机、手表、日常模拟器回归或发布包。
- 开发构建默认选择 `test`，对应 `https://relay.example.org/test`。根路径部署要显式选择 `production`。正式 Mac 发布脚本和 Apple Release 使用根路径。未配置主机时客户端默认使用 `http://127.0.0.1:8787`。真机上的回环地址指向设备自身。
- 可通过本地配置文件保存主机名。切换主机后重新生成工程、构建并重新配对。不要把含有本地配置的 `.git` 目录打包。
- 真机签名需自行设置 `AISTATE_APPLE_TEAM` 和 `AISTATE_BUNDLE_PREFIX`。在开发者账号中为各 Target 配置对应能力。APNs 私钥仅由服务端读取。无需推送时不设置 `APNS_KEY_FILE`。
- 在两端确认配对数字一致后，发起一条不含隐私信息的任务，核对运行、待回复和完成状态。日常回归使用隔离服务，执行方式见[贡献指南](../CONTRIBUTING.md)。

## 旧账户迁移

新安装按 [管理端初始化](../README.md#可选管理端) 生成独立凭据。初始化命令禁止直接向终端输出。设置 `umask 077` 并将标准输出重定向至仓库外的私有新文件。不要通过 CI 日志、聊天或命令行参数传递登录凭据。

1. 停止旧服务并在受保护的目录备份数据和同名 `.admin` 文件。不要覆盖已有账户。未完成首次激活的旧安装建议在离线状态下隔离旧账户文件后重新初始化，弃用旧激活材料。
2. 已激活的旧账户文件若缺少 `username`，在中继服务的私有环境配置中设置 `AISTATE_ADMIN_USERNAME`，值由部署者自行选择。测试服务模板读取 `/etc/aistate-test/admin.env`。建议文件仅由系统管理员读写。未配置时后台 API 返回 503，中继仍可同步。
3. 重启中继，以所选用户名和原密码登录并立即改密。新密码至少 12 个字符。改密会撤销其他会话。成功登录写回用户名后可移除迁移变量，重启后再次确认能登录。配置变量无法重置已存储的用户名或密码。

## 客户端构建配置

| 本地配置字段或同名环境变量 | 用途 |
| --- | --- |
| AISTATE_RELAY_HOST | 客户端连接的中继主机 |
| AISTATE_APPLE_TEAM | Mac 分发和 Apple 工程签名团队 |
| AISTATE_NOTARY_PROFILE | 本机钥匙串中的公证描述文件名称 |

## 测试代理与证书监控

[测试代理配置片段](../server/deploy/test-location.inc) 假设中继监听 `127.0.0.1:18789`，且已设置 `AISTATE_STAGE=test` 和 `TRUST_PROXY=1`。请仅允许可信代理访问该端口。将模板中的 `__RELAY_HOST__` 替换为实际主机名，放入对应的 Nginx HTTPS `server` 块。在 `http` 块中定义 WebSocket 连接映射。

```nginx
map $http_upgrade $aistate_connection {
    default upgrade;
    '' close;
}
```

先用 `nginx -t` 校验配置。启用后检查 `/test/health` 和 `/test/admin/`。管理入口只转发测试实例的会话 Cookie。测试和生产应独立保存账户、数据文件、推送密钥及会话。路径隔离仍共享浏览器源，需要更强隔离时使用独立主机。

[服务配置示例](../server/deploy/) 需根据本机安装路径、服务用户和数据目录调整。启用证书监控时，在服务端创建 `certificates.env`，为采集器和中继设置相同的 `AISTATE_RELAY_HOST`（IP 证书）与 `AISTATE_CERT_DOMAIN`（域名证书），按需选填其中一项或两项。中继另需设置 `AISTATE_CERT_STATUS` 指向采集结果。请核对 [采集器](../server/certificates.mjs) 中的续期服务名称与本机一致。
