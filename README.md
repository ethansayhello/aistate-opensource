<p align="center">
  <img src="assets/branding/aistate-logo-robot.png" width="112" alt="AIState 终端机器人">
</p>

<h1 align="center">AIState</h1>

<p align="center">在 Mac 上运行 AI 编程任务，在 iPhone 锁屏和 Apple Watch 上查看进度。</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT License"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-333333" alt="macOS 13+">
  <img src="https://img.shields.io/badge/iOS-18%2B-3264CE" alt="iOS 18+">
  <img src="https://img.shields.io/badge/watchOS-11%2B-17775B" alt="watchOS 11+">
</p>

<p align="center">
  <a href="https://github.com/ethansayhello/aistate-opensource/releases/latest/download/AIState-arm64.dmg"><strong>↓ 下载 Mac 客户端</strong></a> ·
  <a href="https://github.com/ethansayhello/aistate-opensource/releases/latest/download/AIState-arm64.dmg.sha256">SHA-256 校验</a> ·
  <a href="https://github.com/ethansayhello/aistate-opensource/releases">历史版本</a>
  <br>
  <sub>Apple 芯片 · macOS 13+ · 已签名并通过 Apple 公证</sub>
</p>

官方安装包连接 AIState 官方服务。使用自建中继时，请按下方指南从源码构建。

**简体中文** · [English](README.en.md) · [English file guide](docs/files.en.md)

[应用截图](#跨设备查看任务) · [快速开始](#快速开始) · [设备配对](#设备配对) · [隐私与安全](#隐私与安全) · [自建中继](#自建中继) · [开发与测试](#开发与测试) · [常见问题](#常见问题) · [许可证](#许可证)

AIState 通过本机 Hook 跟踪 **Codex、WorkBuddy 和 CodeBuddy** 的任务。离开电脑后，你可以查看哪项任务还在运行、哪项需要回复，以及已经完成的任务给出了什么结果。需要授权或回答问题时，请回到原工具操作。AIState 只读展示任务状态，不会代替你批准命令。

## 跨设备查看任务

![Mac 菜单栏显示任务进度，iPhone 锁屏显示实时活动，Apple Watch 收到完成通知](docs/screenshots/continuity.jpg)

| 使用场景 | 能看到什么 |
| --- | --- |
| Mac 菜单栏 | 多个工具的当前任务、状态、耗时、调用次数和待处理事项 |
| iPhone | 任务列表、请求与最终回复预览、通知、小组件和锁屏实时活动 |
| Apple Watch | 手表任务列表、智能叠放中的实时活动、表盘复杂功能和通知 |
| 自建管理端 | 服务健康状态、工具、已绑定设备、任务事件和推送回执 |

## 选择运行方式

| 目标 | 需要准备 | 从这里开始 |
| --- | --- | --- |
| 在本机跟踪任务 | Mac、一个受支持的工具 | [构建菜单栏应用](#快速开始) |
| 体验手机界面 | iPhone 或 iOS 模拟器 | [构建手机与手表应用](#构建手机与手表应用)，选择演示模式 |
| 同步到自己的设备 | Mac、iPhone、自建 HTTPS 中继，手表可选 | [部署配置](docs/configuration.md) 和 [设备配对](#设备配对) |
| 参与开发 | Git、Rust、Node.js，Apple 客户端需 Xcode | [贡献指南](CONTRIBUTING.md) 和 [安全说明](SECURITY.md) |

## 开源范围

本仓库包含 Mac、iPhone 和 Apple Watch 客户端、任务采集工具、同步中继、推送网关及中文管理后台。手表和管理后台均可按需启用。

| 服务路径 | 用途 |
| --- | --- |
| `/health` | 检查中继运行状态与推送配置 |
| `/v1/` | 设备注册、配对、任务同步、反馈和使用统计等接口 |
| `/admin/` | 可选管理后台，需先[初始化账户](#可选管理端) |

中继根路径 `/` 返回 `404`。首次部署请访问 `/health` 确认服务是否可用。

仓库不附带托管服务账号、签名证书或推送密钥。未配置中继主机时，客户端默认连接本机回环地址。跨设备使用请参阅[自建中继](#自建中继)。

## 快速开始

在未配对的 iPhone 首页点「体验演示模式」，无需 Mac 即可查看本地示例任务、筛选状态、阅读最终回复并查看待确认操作。演示任务不会写入真实配对、同步到手表或触发通知。点「退出演示」即可返回配对页面。

**只在 Mac 上查看任务**，完成本节即可。无需启动中继、配置 APNs 或连接手机。

详见[首次运行指南](docs/quick-start.md)。仅使用 Mac 需要 Git、Python 3.9+、Rust 1.85+ 稳定版（含 Cargo）和 Xcode。已有源码可跳过前两条命令。开发中继和模拟器时请安装 Node.js 20+ 和 npm，去掉下方的 `--mac-only`。

```bash
git clone https://github.com/ethansayhello/aistate-opensource.git
cd aistate-opensource
bash scripts/setup.sh --mac-only
bash scripts/doctor.sh --mac-only
bash scripts/build-macos.sh
```

构建成功后，脚本会启动 `target/macos/AIState.app`。脚本会先正常退出其他路径下运行的 AIState，包括「应用程序」里的版本。每位用户只运行一个客户端。只需构建时加上 `--build-only`。

1. 点击菜单栏的机器人图标，打开 **连接与设置 → 工具连接 → 添加工具**。
2. 选择已安装的工具，确认配置目录。添加操作会备份并修改该工具的 Hook 配置。
3. 按接入提示在原工具中信任 Hook。例如，在 Codex 中用 `/hooks` 检查配置。
4. 在原工具发起一次简单任务。菜单栏应先显示「运行中」，结束后显示「已完成」。工具连接页的「采集已验证」表示已收到工作事件。

<details>
<summary>使用命令行接入、暂停或移除工具</summary>

CLI 与菜单栏应用共用配置。若已在界面添加工具，可跳过 `add`。只构建 CLI 和 Hook 可运行 `cargo build --workspace --release --locked`。

```bash
export PATH="$PWD/target/release:$PATH"
aistate tools
aistate add codex
aistate show codex
aistate watch
```

按 Ctrl+C 退出观察。实例参数可用显示名称、实例 ID 或其唯一前缀。

| 命令 | 用途 |
| --- | --- |
| `aistate list` / `aistate status` | 查看已接入工具或当前会话 |
| `aistate add workbuddy --dir ~/.workbuddy-ai --name "WorkBuddy · 公司"` | 指定配置目录和实例名 |
| `aistate off codex` / `aistate on codex` | 暂停或恢复采集，保留 Hook |
| `aistate check` / `aistate reinstall codex` | 检查配置或修复接入 |
| `aistate move codex --dir <新目录>` | 迁移工具配置位置 |
| `aistate summary off` | 关闭授权请求操作摘要 |
| `aistate remove codex` | 只移除 AIState 写入的条目 |
| `aistate paths` / `aistate --help` | 查看数据路径或完整命令列表 |

**注意**：`remove --restore-backup` 会用备份覆盖整个配置文件，可能丢失接入后的手动修改。日常移除建议使用普通 `remove`。

</details>

### 构建和公证 Mac 安装包

先配置 `AISTATE_APPLE_TEAM` 和 `AISTATE_RELAY_HOST`，在 Apple 芯片的 Mac 上运行 `bash scripts/release-macos.sh --check`，检查本机打包、挂载及应用签名结构。`LOCAL-ONLY-` 开头的文件仅供本地自检。

正式分发需要团队的 Developer ID Application 证书、私钥和提供给 `notarytool` 的钥匙串描述文件（用 `AISTATE_NOTARY_PROFILE` 指定名称）。`bash scripts/release-macos.sh` 会为应用及两个辅助程序启用强化运行时、签名、提交 DMG 公证并装订票据，检查通过后输出到 `target/distribution/`。

完成公证后，可将 `target/distribution/` 中的 DMG 和对应的 `.sha256` 校验文件发布到自己的下载渠道。

## 设备配对

Mac 负责采集，iPhone 和 Apple Watch 负责展示。跨设备同步需要一台可访问的中继。先按[自建中继](#自建中继)配置主机，使用相同环境重新构建各端，再配对。

```mermaid
flowchart LR
    Tools["Codex / WorkBuddy / CodeBuddy"] -->|Hook| Mac["Mac"]
    Mac -->|HTTPS / WSS| Relay["AIState 中继"]
    Relay -->|HTTPS / WSS| Phone["iPhone"]
    Relay -->|APNs| Phone
    Phone -->|WatchConnectivity| Watch["Apple Watch"]
    Relay -->|HTTPS 只读同步| Watch
```

### 构建手机与手表应用

需要 Python 3 和包含 iOS 18、watchOS 11 或更新 SDK 的 Xcode。真机安装还需 Apple 开发团队、已登记的设备及对应签名权限。

```bash
# 真机签名请先在 .env.local.json 或外部配置中设置 AISTATE_APPLE_TEAM，以下前缀替换为自己的值
export AISTATE_BUNDLE_PREFIX="com.example.aistate"
python3 scripts/generate-apple-project.py
open target/apple/AIState.xcodeproj
```

在 Xcode 中检查各 Target 的签名、App Groups、钥匙串共享和推送能力。选择 `AIStatePhone` 安装到 iPhone，再用 `AIStateWatch` 安装到配对手表。上例生成的手机 Bundle ID 是 `com.example.aistate.phone`。修改项目前缀或团队后需重新生成工程，手动修改生成文件会在下次生成时被覆盖。

### 首次连接

1. Mac 打开 **设置 → 设备管理 → 添加设备**。
2. iPhone 打开 **配对电脑**，扫描 Mac 二维码。核对两端六位数字，一致后在 Mac 确认。
3. 如果使用 Apple Watch，打开已配对手表上的 AIState。手表通过 iPhone 获取任务读取授权，无需再次扫码。不使用手表可跳过此步。
4. 发起一条任务，先核对手机和手表的前台列表，再测试锁屏实时活动与通知。可在 iPhone 设置中按事件类型调整通知和免打扰时段。

Mac 断线后会自动重连，发送最新快照并补发仍有效的提醒。解绑最后一台设备后，Mac 停止跨设备同步。

### 在 iPhone 上查看任务

在任务列表查看各个工具的进度，点开待确认任务了解操作内容，任务结束后直接阅读最终回复。需要授权时，请回到 Mac 上的原工具确认。

| 任务概览 | 待确认操作 | 最终回复 |
| :---: | :---: | :---: |
| ![任务概览](docs/screenshots/iphone-home.jpg) | ![待确认操作](docs/screenshots/iphone-approve.jpg) | ![最终回复](docs/screenshots/iphone-done.jpg) |

### Codex 临时会话

Mac 的「设置 → 任务状态 → 显示 Codex 后台任务」默认关闭，影响本地列表及同步到 iPhone、Apple Watch 的内容。新建会话在启动后立即提交首条请求，且暂时没有标题、会话文件或执行事件时，最多观察 16 秒。发现正常任务证据、工具调用、审批、提问或完成事件后解除等待。期间已中断的临时会话不会触发提醒。此判断依赖事件和文件元数据，打开开关即可跳过过滤。

### 界面语言

Mac 和 iPhone 在「设置 → 语言」中选择「跟随系统」、简体中文或 English。Apple Watch 在任务列表底部选择语言。各设备分别保存偏好，默认跟随系统，中文以外的系统语言使用英文。任务标题、请求和模型回复保留原文。

服务端根据 iPhone 上报的语言发送通知，未上报的旧版本默认使用中文。手表镜像的实时活动跟随 iPhone。管理后台使用简体中文。

### 已完成任务显示时长

iPhone 打开 **设置 → 任务列表 → 已完成任务显示时长**，可选 5 分钟、30 分钟、1 小时、6 小时、12 小时、24 小时（默认）、3 天或 7 天。「已完成」按完成时间从新到旧排列，跨工具和电脑统一排序。时间从任务完成时算起。缩短时长只隐藏记录，调长后能重新看到快照中仍有的记录。此项仅影响 iPhone 的「全部」和「已完成」，不改变 Mac 菜单栏、手表、锁屏实时活动或通知。

Mac 在加密快照中附带最近 7 天可用的已完成会话，每个会话保留最新状态，优先同步较新的记录。记录数量受本机可用事件及快照容量限制。重新打开同一会话后，列表会显示该会话的最新状态。

## 隐私与安全

**配对前请确认中继地址及预览设置。** 请求和最终回复预览默认开启。脱敏无法覆盖所有敏感内容，尤其要留意锁屏展示和会话标题。

| 想达到的效果 | 操作 |
| --- | --- |
| 停止同步请求和回复正文 | 在 Mac 关闭「显示并加密同步请求和回复」 |
| 手机和手表只显示任务名及摘要 | 在 iPhone 关闭「显示用户请求和最终回复」。此项只控制展示，Mac 仍可采集 |
| 保留应用内预览，隐藏锁屏内容 | 在 iPhone 开启「锁屏隐藏请求和任务名」 |
| 停止某个工具的采集 | 关闭 Mac 工具连接页中对应的开关 |

- **任务正文**使用配对密钥加密。Mac 读取本轮请求和完成后的最终回复，分别最多保留 480 和 1,800 个 UTF-8 字节。锁屏只预览请求，最终回复在应用详情内查看。
- **中继可见信息**包括会话标题（最多 96 个字符）、工具类型、任务阶段、运行数量和调用次数。登录后的管理员可查看标题。请避免在标题中写入敏感信息。中继保留最新加密快照，保留期为 24 小时。
- **设备凭证**保存在钥匙串。配对使用一次性秘密和 P-256 密钥协商。手表使用独立的只读密钥和可撤销令牌。锁屏组件通过 App Group 读取派生密钥，隐藏锁屏内容或解绑时移除相应密钥。
- **本机数据**默认位于 `~/.aistate/`，可用 `AISTATE_HOME` 覆盖。工具实例在 `config/instances.json`，事件队列在 `spool/`，运行标记在 `run/`。调试命令 `aistate capture codex on` 会把包含提示词与命令的原始输入写入 `capture/`。用完请立即执行 `aistate capture codex off` 并妥善处理样例。

## 自建中继

### 本地运行

安装 Node.js 20+ 和 npm。以下命令在仓库根目录执行。

```bash
npm ci --prefix server --ignore-scripts
node server/relay.mjs
```

另开终端运行 `curl -fsS http://127.0.0.1:8787/health`。未配置推送时应返回 `{"ok":true,"apns":false}`。此时可以验证前台同步和断线补发。

### 公网部署

1. 以单进程方式运行中继，持久化数据文件及其所在目录。默认路径在构建目录下，正式部署应改到独立数据目录。
2. 在反向代理上配置受信任的 HTTPS 证书，保留请求路径，为 `/v1/ws` 和 `/v1/desktop/ws` 开启 WebSocket Upgrade 与长连接。仅开放代理端口。客户端只允许回环地址使用 HTTP，真机无法通过手机自身的 `127.0.0.1` 访问 Mac。
3. 在构建前设置 `AISTATE_RELAY_HOST`，填写主机名或 IPv4 地址。仅部署根路径时使用 `AISTATE_ENV=production`。重新构建各端并重新扫码，详见[环境配置与迁移](docs/configuration.md)。

| 环境变量 | 默认值或用途 |
| --- | --- |
| `HOST` / `PORT` | `127.0.0.1` / `8787` |
| `AISTATE_RELAY_DATA` | `target/relay/data.json`，相对于服务启动目录 |
| `TRUST_PROXY` | 仅当受信任的代理覆盖客户端传入的地址头时设为 `1` |
| `AISTATE_LOG_SNAPSHOTS` | 设为 `1` 记录快照序号、阶段和运行数量 |
| `APNS_TEAM_ID` / `APNS_KEY_ID` | Apple 团队 ID 和推送密钥 ID |
| `APNS_KEY_FILE` | 服务账户可读的 APNs 私钥文件路径，勿提交 `.p8` 文件 |
| `APNS_TOPIC` | iPhone 主应用 Bundle ID，包括 `.phone` 后缀 |
| `APNS_ENV` | 旧客户端未声明推送环境时的默认值，默认为沙盒。新版按令牌分流，Debug 使用沙盒，App Store 版使用 `production` |

### 可选管理端

中继在启动时读取数据文件旁的 `.admin` 账户文件，缺少该文件时管理端关闭。首次初始化前先停止本地中继，使用服务账户执行以下命令。已有部署请保留原账户文件，先阅读[旧账户迁移](docs/configuration.md#旧账户迁移)。

```bash
umask 077
export AISTATE_RELAY_DATA="${AISTATE_RELAY_DATA:-$PWD/target/relay/data.json}"
private_dir="${AISTATE_LOCAL_DIR:-$PWD/../aistate-local}/development"
mkdir -p "$(dirname "$AISTATE_RELAY_DATA")" "$private_dir"
(set -C; node server/admin.mjs init "${AISTATE_RELAY_DATA}.admin" > "$private_dir/admin-activation.txt") &&
  node server/relay.mjs
```

**没有通用的默认用户名或密码。** 访问 [本机管理端](http://127.0.0.1:8787/admin/)。首次登录从受保护的 `../aistate-local/development/admin-activation.txt` 读取随机用户名、临时密码和激活码，分别对应 JSON 的 `username`、`password` 和 `code`。请先用密码管理器保存用户名。设置至少 12 个字符的新密码后，删除激活码文件。默认会话最长 8 小时，勾选记住登录状态后可保留 30 天。改密会撤销旧会话。

公网访问应使用 HTTPS，限制允许的 Host，由代理覆盖 `X-Real-IP`。管理端保留最近 500 条内存事件，重启后清空。连接和断开只更新设备在线状态。手表授权记录仅代表已授予读取权限。

### 用户统计

在管理中心打开「用户统计」查看今日指标、分平台使用情况、日活趋势和近 30 天明细。统计按北京时间自然日划分，从启用后开始累积。

- **匿名身份** Mac 和 iPhone 首次启动时分别生成随机 UUID，按服务地址保存在本机钥匙串。服务端用设备凭据验证上报，将安装标识与设备绑定并散列。仅在 Mac 确认配对后合并两端身份，回溯合并保留期内的去重人数。手表沿用 iPhone 身份，可选。解绑停止该设备的配对活跃计时，已合并的统计身份不拆分。多人共用、换机或清空钥匙串会影响估算。
- **用户漏斗** 取近 30 个自然日启动过 Mac 的用户，逐步筛出当前已配对或期间有成功配对、配对活跃记录的用户，以及其中今天活跃的用户，展示对应总时长和人均时长。Mac 在菜单栏启动即可计入第一步。每日明细单列启动人数、成功配对人数和全部前台人数（含单独使用的用户），均按用户去重。
- **DAU 和 MAU** 顶部指标覆盖所有配对用户，不要求当天重启 Mac。当天在 Mac 和 iPhone 有效配对期间使用任一端前台即计为日活，月活是当月截至当天的去重人数。
- **时长** 仅计算配对期间手机、手表的前台时间和 Mac 面板或设置窗口处于活动状态的时间。各端每 30 秒及退出前台时尝试上报。跨设备时长相加，同一设备重复区间不累加。断网、系统挂起、旧版本可能造成漏报。
- **推送任务** 按新版 Mac 发送至已配对手机的任务轮次计数。同一轮的状态变化、重发和多手机分发去重。**通知接受** 仅指 Apple 接受可见提醒，失败尝试单列，不代表用户实际收到。静默刷新和实时活动不计入通知数。
- **存储** 统计保存在中继数据旁的 `.usage` 文件中，最长保留 60 个自然日。只保留去重所需的散列、设备最后计时边界及汇总数值，不记录任务内容。统计页面和数据接口均需管理员登录。

### 产品反馈

在 Mac「连接与设置」左下角或 iPhone「设置」中点击「产品反馈」。留言必填，联系方式选填。配对了多个不同服务时可选择反馈目标。iPhone 优先使用配对的服务，未配对时使用构建时配置的地址。

管理员登录后打开「产品反馈」，可按提交时间倒序查看来源、留言和联系方式。反馈通过 HTTPS 提交，服务端以可读形式单独保存在 `<数据文件>.admin.feedback`，不附带任务内容和日志。请限制文件及备份的访问权限。服务最多保存 5,000 条，满后停止接收，需由管理员归档处理。未启用管理端的服务不接收反馈。

## 开发与测试

### 环境选择

配置主机后，Mac 开发构建和 Apple Debug 默认使用 `/test` 前缀。Apple Release 和 Mac 正式分发包使用根路径。只部署了根路径中继时，可用 `AISTATE_ENV=production` 构建对应的客户端。

测试中继应使用独立的数据目录、管理账户和推送密钥。首次切换环境需要重新配对。使用反向代理时，将 `/test/health`、`/test/v1/` 和 `/test/admin/` 去掉 `/test` 前缀后转发给测试实例。具体配置见[测试代理与证书监控](docs/configuration.md#测试代理与证书监控)。

- 已启动的配对模拟器使用 `bash scripts/test-staging.sh <手机模拟器 UDID> <手表模拟器 UDID>`。首次可在 Mac 尚未绑定测试设备时加 `PAIR_SIMULATOR=1`，脚本通过私有临时目录传递邀请，双方独立计算验证码，一致才确认。该流程会重启本地 Mac 开发版。
- `bash scripts/probe-staging.sh` 使用临时设备验证测试服务器上的加密配对、WSS、手表读取和解绑。服务端未配置独立沙盒密钥时不发送 APNs，模拟器通知由日常测试注入。

### 证书监控

`aistate-cert-watch.timer` 每五分钟在本机检查 Nginx 实际提供的 IP、根域名与 www 证书，核对续期服务退出状态和定时器，生成不含私钥的状态文件。中继通过 `AISTATE_CERT_STATUS` 指向该文件。后台将定时检查成功与证书实际更换分开显示。首次采集没有换证时间，后续证书指纹变化时记录。

续期失败、定时器停止、验证异常、超过 24 小时无续期记录、剩余时间不足（IP 两天、域名十四天）会在后台告警，采集器写入系统日志。可用 `journalctl -u aistate-cert-watch.service` 查看。超过 15 分钟没有新快照时，后台另行提示数据过期。

### 代码结构

| 路径 | 职责 |
| --- | --- |
| [crates](crates/) | Rust 核心状态机、工具适配器、Hook 采集程序和 CLI |
| [apps/macos](apps/macos/) | 菜单栏、设备管理、任务标题与加密发送队列 |
| [apps/ios](apps/ios/) · [ios-widgets](apps/ios-widgets/) · [ios-notifications](apps/ios-notifications/) | 手机应用、实时活动、小组件和通知服务扩展 |
| [apps/watch](apps/watch/) · [watch-widgets](apps/watch-widgets/) | 手表应用和复杂功能 |
| [apps/shared](apps/shared/) | 共享协议、加密、钥匙串和跨设备状态 |
| [server](server/) | Node.js 中继、APNs 网关和管理端 |
| [scripts](scripts/) | 构建、工程生成、回归和真机调试辅助脚本 |

### 日常开发默认使用模拟器

准备好 Xcode、iOS 和 watchOS 模拟器运行环境、Rust、Python 3、Node.js 20+ 和 ripgrep。首次运行先安装中继依赖。

```bash
npm ci --prefix server --ignore-scripts
python3 scripts/test-daily.py
# 英文界面回归
AISTATE_TEST_LANGUAGE=en python3 scripts/test-daily.py
```

测试会选择已配对的专用模拟器，优先使用 `AIState WC 26 Phone` 和 `AIState WC 26 Watch`，其次使用 `AIState QA iPhone` 和 `AIState QA Watch`。首次使用可在 Xcode 中创建一对兼容的 iPhone 和 Apple Watch 模拟器，按第二组名称命名。用 `xcrun simctl list pairs` 确认配对。已验证的组合为 iOS 26.2 与 watchOS 26.2。测试结束后会关闭本轮启动的模拟器。

脚本验证三种工具的 Hook、脱敏事件回放、加密中继、配对、任务状态、历史列表、反馈、原生 WatchConnectivity 回执、实时活动复用和通知清理。界面测试使用独立的 `com.aistate.dailyqa.run…` 应用与本机临时中继，每轮使用新的钥匙串访问组，结束后卸载本轮测试应用。测试不向模型提交请求，通知由中继通过 `simctl push` 注入，实时活动从 ActivityKit 读取。

每次运行在 `target/daily/<运行目录>/` 下生成 `report.md`、`results.json`、两端截图、XCTest 结果和日志。失败返回非零退出码。查看最近的报告可执行 `cat "target/daily/$(cat target/daily/latest.txt)/report.md"`。原始日志及测试容器可能含临时配对信息，请勿提交或公开。

重要版本发布前，按下方真机验收流程补测真实 AI 任务、APNs 和系统后台行为。

### 单项测试与持续集成

下列命令与[持续集成流程](.github/workflows/test.yml)对应。完整回归需要 macOS、Xcode、Rust、Python 3、Node.js、npm 和 ripgrep（`rg`）。已有仓库内 Rust 工具链时，可先执行 `. scripts/dev-env.sh`。

```bash
cargo test --locked --workspace
bash scripts/build-macos.sh --build-only
bash scripts/e2e.sh
python3 scripts/test-desktop.py
npm ci --prefix server --ignore-scripts
bash scripts/test-sync.sh
bash scripts/build-apple.sh
```

只测试中继可在安装依赖后运行 `npm test --prefix server`。只构建 Apple 真机版本可在设置签名环境变量后运行 `AISTATE_APPLE_DEVICE=1 bash scripts/build-apple.sh`。

<details>
<summary>模拟器与真机验收</summary>

使用专用测试模拟器，将下列占位符替换为对应 UUID。测试会安装或重启应用。

- `bash scripts/test-apple-ui.sh <iPhone-UUID>` 运行界面测试，结果保存在 `target/apple/ui-test.*/Results.xcresult`。
- `bash scripts/test-watch-native.sh <iPhone-UUID> <Watch-UUID>` 使用已启动的配对模拟器和隔离中继，核对运行中、待确认、已完成三种状态及手表回执。
- `bash scripts/test-watch-link.sh <iPhone-UUID> <Watch-UUID>` 通过模拟器专用加密调试通道验证快照传递与渲染。两端需已安装 Debug 版，手机已配对 Mac。追加 `--native` 恢复原生通道。该结果不能证明 WatchConnectivity 已激活。

真机验收时，先确认手机前台列表能收到任务，再将两端退到后台，锁定手机并让手表佩戴解锁。分别核对锁屏实时活动、智能叠放、通知和再次打开应用后的列表。建议用两条连续短任务检查卡片复用，记录开始与结束时间。APNs 返回 200 只表示 Apple 已接收请求，实际送达和展示需在设备上核对。

</details>

更多背景见[需求文档](AIState需求文档.md)、[技术方案](AIState技术方案.md)和[一期验收记录](一期验收记录.md)。

## 常见问题

**为什么任务完成后卡片还在？**

同一台 Mac 复用一张实时活动。最后一项任务结束后，卡片可保留 5 分钟，期间新任务会复用它。多任务时最多展示两条，其余显示数量。已结束的任务不应继续显示「运行中」。

如果状态未更新，先对照 Mac 菜单栏和手机前台列表。iPhone 会拉取最新快照、清理重复卡片并阻止旧状态覆盖新版本。远程启动后 60 秒未刷新会显示「状态待刷新」。如果任务仍在运行且 90 秒内未收到更新令牌，中继会补发一次启动请求。

**为什么手机收到通知，手表却没显示？**

通知、实时活动和手表应用的同步通道各自独立。检查通知权限、专注模式、手表佩戴与解锁状态，再检查智能叠放和应用列表。WatchConnectivity 可达时手机会发送最新快照并核对回执，恢复连接后会补发。

**「等待你的回复」和「待确认」有什么区别？**

前者表示工具提出了问题，后者表示操作需要审批。Codex 正常结束本轮时，未回答的问题会失效。识别到 Codex 自动审核时，AIState 会保留当前任务状态，不会改变工具的权限策略。

**为什么重新构建后 Mac 又请求钥匙串权限？**

默认构建使用临时签名。可通过 `AISTATE_SIGN_IDENTITY` 指定固定证书，或把 `security find-identity -v -p codesigning` 列出的证书指纹单独一行写入本机 `.env.macos-signing`。分发签名和公证需另行配置。

## 参与贡献

请先阅读[贡献指南](CONTRIBUTING.md)。涉及漏洞或数据泄露时，请按[安全说明](SECURITY.md)私下报告。

报告问题时，请附上系统版本、工具版本、复现步骤、预期结果和实际表现。同步问题请注明设备、前后台状态和事件时间。请先移除日志与截图中的请求正文、密钥、令牌、二维码和设备标识。

提交 Pull Request 时请说明改动范围与验证结果。涉及状态转换的修复请附回归用例。不要提交构建产物、签名文件、账户数据或真实会话样例。

## 许可证

本项目代码采用 [MIT 许可证](LICENSE)，允许商用、修改和再分发。分发软件副本或实质性部分时须保留版权和许可声明。第三方依赖、工具商标及图标的权利归各自权利人所有。详见[第三方说明](THIRD_PARTY.md)。
