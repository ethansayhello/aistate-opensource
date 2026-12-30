# 参与 AIState

**简体中文** · [English](CONTRIBUTING.en.md)

首次构建请从 [README](README.md) 开始。主仓库维护客户端、采集工具、中继与中文管理后台。修复同步问题时，请说明影响的平台、工具版本和预期状态转换。

## 本地检查

在项目根目录执行。需要稳定版 Rust 1.85+ 和 rustfmt、Clippy，Node.js 20+、npm 及 Python 3.9+。Apple 平台需要 Xcode 和对应的模拟器运行时。

```bash
npm ci --prefix server --ignore-scripts
python3 scripts/test-project-config.py
python3 scripts/test-check-secrets.py
python3 scripts/check-secrets.py
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --locked -- -D warnings
cargo test --workspace --locked
npm test --prefix server
git diff --check
```

服务端单测在临时目录和回环地址运行。涉及 HTTP 路由时，请同时验证启用与关闭管理后台两种场景。修改 Apple 客户端或同步协议后，执行 `python3 scripts/test-daily.py`。报告路径由 `target/daily/latest.txt` 指示。检查手机和手表截图、通知顺序及实时活动复用。模拟推送无法证明 APNs 真机送达。

## 编码约定

- Rust 使用 rustfmt。协议与事件模型放在核心库，工具适配器只处理各自的输入差异。
- Swift 的通用协议和展示规则优先放入 `apps/shared`。保留中英文文案，测试长文本、深浅色及未配对状态。手表为可选设备。
- Node.js 使用 ES 模块和内置测试框架。新增管理 API 应校验权限、请求来源和输入长度，覆盖匿名请求和失败路径。后台界面使用中文。
- 在隔离目录内生成测试账号、设备标识与令牌。样例使用示例域名、保留地址和虚构数据。日志及失败断言不得包含实际凭据、配对码或用户请求。

## 提交前

按功能拆分提交，避免夹带批量格式化和无关资源。用 `git diff --cached --stat` 复核新增文件，再逐项检查暂存差异及本次提交历史。Pull Request 说明原因、方案、测试范围和未验证项。界面变更附脱敏截图。涉及安全问题请遵循 [SECURITY.md](SECURITY.md)。

可在本地 `../aistate-local/development/private-values` 中逐行列出需拦截的主机名、团队标识等非公开字符串，请勿写入密码或密钥。检查器按子串匹配，忽略英文大小写。

```bash
git diff --cached --check
python3 scripts/check-secrets.py --staged
python3 scripts/check-secrets.py --history
```
