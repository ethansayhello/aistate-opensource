# 第一次运行 AIState

[English](quick-start.en.md) · [项目首页](../README.md) · [配置与部署](configuration.md)

## 在 Mac 上看第一个任务

准备 Git、Python 3.9+、Rust 1.85+ 稳定版（含 Cargo）和 Xcode。打开一次 Xcode 完成初次设置。完整初始化还需要 Node.js 20+ 和 npm。脚本不会安装系统工具、修改 AI 工具的 Hook 或连接托管服务。

```bash
git clone https://github.com/ethansayhello/aistate-opensource.git
cd aistate-opensource
bash scripts/setup.sh
bash scripts/doctor.sh
bash scripts/build-macos.sh
```

只用 Mac 时，给 setup 和 doctor 都加上 `--mac-only`，无需 Node.js。首次初始化按锁文件下载依赖，完整模式用 `npm ci` 重建 `server/node_modules`。重复运行保留现有配置。只编译、不启动可用 `bash scripts/build-macos.sh --build-only`。

1. 点击菜单栏机器人，进入「连接与设置 → 工具连接 → 添加工具」。
2. 选择已安装的 Codex、WorkBuddy 或 CodeBuddy。确认目录后启用 Hook，按原工具提示完成信任。
3. 在原工具发起一个简单任务，查看菜单栏中的运行与完成状态。

## 配置怎么选

未配置时使用本机 `http://127.0.0.1:8787` 和临时签名。查看 Mac 任务或 iPhone 演示无需启动中继。构建时按字段依次使用同名环境变量、项目内 `.env.local.json`、外部 `../aistate-local/development/.env.local.json` 和默认值。缺少的字段会向下查找。显式空字符串会保留空值。

- **项目内**。首次运行 setup 会从[空白模板](../.env.local.example.json)创建 Git 忽略的配置。已有外部文件时直接复用。如需单独覆盖某个字段，在项目根目录创建只含该字段的 JSON。
- **外部**。首次运行可用 `bash scripts/setup.sh --external`。将 `AISTATE_LOCAL_DIR` 设为仓库外的绝对路径可更换目录。已有项目配置仍优先。
- **临时覆盖**。下面的示例为部署在 HTTPS 根路径的自建中继生成工程。请先替换示例域名。默认开发构建使用测试路径 `/test`。

```bash
export AISTATE_RELAY_HOST=relay.example.org
export AISTATE_ENV=production
bash scripts/build-macos.sh --build-only
python3 scripts/generate-apple-project.py
```

主机会写入应用包。不要填写密码、令牌或密钥。签名与自建后台见[配置说明](configuration.md)。每次修改构建配置后需重新生成工程并构建。doctor 只显示配置来源和是否已设置。

## 在模拟器上验证

完成完整初始化，在 Xcode 安装 iOS 和 watchOS 模拟器运行时，并安装 ripgrep。创建兼容的专用配对，分别命名为 `AIState QA iPhone` 和 `AIState QA Watch`。已验证 iOS 26.2 和 watchOS 26.2。

```bash
bash scripts/doctor.sh --simulators
python3 scripts/test-daily.py
cat "target/daily/$(cat target/daily/latest.txt)/report.md"
```

回归自动启动隔离中继，覆盖工具采集、同步、通知和截图。无需 Apple 开发团队或 APNs 密钥。模拟推送不能验证真实设备送达。只想体验手机界面时，可运行 `python3 scripts/generate-apple-project.py`，在 Xcode 打开输出的工程，选择 iPhone 模拟器运行 AIStatePhone，点击「体验演示模式」。

如果 doctor 报错，请按 FAIL 项补齐依赖或修正配置。启动[本地中继](../README.md#自建中继)后访问 `/health`，根路径返回 404 属于正常情况。
