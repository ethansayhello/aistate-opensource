# AIState 技术方案

**简体中文** · [English](docs/design.en.md)

> 历史文档，记录当时的设计或验证范围。当前构建、环境配置与安全要求见 [README](README.md)、[配置指南](docs/configuration.md) 和 [安全说明](SECURITY.md)。

| 项目 | 内容 |
| --- | --- |
| 文档版本 | v0.2（一期只做状态显示和提醒，远程确认调整到二期） |
| 编写日期 | 2026-12-23 |
| 对应需求 | 《AIState需求文档.md》v0.3 |
| 调研依据 | 本机 `~/.codex`、`~/.workbuddy`、`~/.codebuddy` 的配置（只读）；Codex、CodeBuddy、WorkBuddy、Claude Code 的官方 Hook 文档；Apple ActivityKit、watchOS 通知的官方文档 |

> **范围调整（v0.2）**：一期只做状态显示和提醒，不做远程确认。本文中标注"**（二期）**"的章节为远程确认的设计，一期不实现，但一期的设计要为它留好扩展点（见 1.4）。

---

## 1. 结论摘要

### 1.1 核心技术决定

| 领域 | 决定 |
| --- | --- |
| 电脑端 | **Tauri 2**（Rust 核心 + Web 界面），同一套代码支持 macOS 和 Windows；常驻菜单栏/托盘 |
| Hook 采集程序 | 用 **Rust 编译的独立小程序 `aistate-hook`**，不依赖 node 或 Python，启动约 5 毫秒；一期所有事件（包括授权请求）都只写本地队列、立即返回；二期授权请求改为通过本机进程间通信等待决定 |
| 云端中继 | **Rust（axum）** 服务：WebSocket 转发 + APNs 推送；PostgreSQL 存设备信息，Redis 存在线状态和离线消息；只转发密文 |
| 手机和手表 | 原生 **SwiftUI**：iPhone App、通知服务扩展、实时活动和小组件扩展、watchOS App（含通知界面和表盘复杂功能），共用一个 Swift 包 |
| 加密 | 统一使用 **P-256**（iPhone 和手表的密钥可以放进 Secure Enclave）：ECDH + HKDF 派生内容密钥，AES-256-GCM 加密；二期再加上用 ECDSA 签名授权决定 |
| 授权请求（一期） | PermissionRequest 只作为提醒：采集程序记录事件后立即返回，不输出决定，确认交给工具自己的界面 |
| 授权回传（二期） | 在工具的 PermissionRequest Hook 里**阻塞等待**电脑端常驻进程返回的决定，再按各工具的格式输出 `allow` 或 `deny` |

### 1.2 调研中最重要的发现

1. **Codex 能完整支持远程授权**：PermissionRequest Hook 可以返回 `hookSpecificOutput.decision.behavior` = `allow` 或 `deny`；没有 Hook 给出决定时，回到 Codex 原本的确认提示。
2. **Hook 需要用户在工具里"信任"一次**：Codex 按 Hook 定义的哈希记录信任，新增或修改的 Hook 要在 `/hooks`（或桌面版"设置 > Hooks"）中审查后才会运行；CodeBuddy Code 在外部修改 Hook 后，也要在 `/hooks` 面板审查才生效。因此：
   - 添加工具后，要引导用户去工具里完成一次信任；
   - **Hook 命令字符串必须长期不变**，否则每次升级都要重新信任。
3. **"一直等待"受工具超时上限约束**：Codex 默认 600 秒，CodeBuddy 和 WorkBuddy 默认 60 秒，都可以按 Hook 设置，但官方文档没有写上限，也没有"不限时"选项。方案是设成工具允许的最大值，到时间后退回工具自己的确认界面。这影响的是二期，但**一期写入 Hook 时就要用这个最终值**（见 1.4），所以上限仍放在 M0 验证。
4. **CodeBuddy 有两种形态，共用一个配置文件**：CodeBuddy IDE 和 CodeBuddy Code CLI 都读 `~/.codebuddy/settings.json`。
   - CLI 支持 PermissionRequest，有 27 种以上事件；
   - IDE 文档只列了 7 种事件，**没有 PermissionRequest**，传给 Hook 的工具名也不同（如 `execute_command`）。
   - 一期 CodeBuddy IDE 只能**显示状态**，远程授权暂不支持，具体可行性待 M0 验证。
5. **WorkBuddy 桌面版**可上报 `PermissionRequest`。一期只展示待确认状态，桌面版能否接受 Hook 返回的审批决定需要单独验证。
6. **各工具对 Hook 输出的要求不同**：CodeBuddy 会把部分事件的非 JSON 输出加进模型上下文，所以 Hook 默认必须**什么都不输出**；只有返回授权决定时才输出 JSON。
7. **实时活动的推送内容是明文**：系统直接处理实时活动的推送，App 不能像普通通知那样先解密，所以推送里只能放不敏感的字段，项目名等敏感信息要用其他方式带过去（见 8.4）。
8. **手表上的授权按钮**：用 watchOS 通知的"可交互动态界面"实现，按钮直接执行手表 App 的代码，由手表自己签名并发送决定，不依赖 iPhone 的后台按钮。

### 1.3 各工具能做到什么

| 工具 | 一期：显示状态 | 一期：待确认提醒 | 二期：远程确认 | 结论依据 |
| --- | --- | --- | --- | --- |
| Codex（CLI 和桌面版） | ✓ | ✓（PermissionRequest） | ✓ | 官方文档明确支持返回决定；二期前验证桌面版行为 |
| CodeBuddy Code CLI | ✓ | ✓（PermissionRequest） | 预计 ✓ | 兼容 Claude Code 的 PermissionRequest 格式；二期前验证 |
| WorkBuddy 桌面版 | ✓ | ✓（PermissionRequest） | 待定 | 能否返回决定需实测 |
| CodeBuddy IDE | ✓ | 待 M0 确认（文档没有 PermissionRequest，看能否从其他事件推断） | ✗ | 文档只列了 7 种事件 |

一期不做远程确认后，**三种工具在一期的能力基本一致**，不再受"能否返回决定"的限制，一期风险明显降低。

### 1.4 一期要为二期留好的扩展点

| 扩展点 | 一期的做法 | 原因 |
| --- | --- | --- |
| Hook 定义 | 一期写入 PermissionRequest Hook 时，**超时值就设为二期需要的最大值**，命令字符串也按最终格式写好 | Codex、CodeBuddy 会在 Hook 定义变化后要求用户重新信任；这样二期只替换 `aistate-hook` 程序，用户不用再确认一次 |
| 采集程序 | `aistate-hook` 中预留授权处理分支，一期直接走"写队列、立即返回" | 二期只改这个分支 |
| 适配器接口 | `capabilities()`、`approval_view()`、`decision_output()` 一期就定义好；一期只用 `approval_view()` 生成提醒内容 | 二期不改接口 |
| 消息协议 | `approval_request` 一期就使用（作为提醒内容，`remote_decision_supported=false`）；`approval_decision` 二期使用 | 手机和手表的界面二期只需要加按钮 |
| 手表通知界面 | 一期用自定义长视图显示提醒内容（不可交互）；二期改为可交互并加按钮 | 共用一套界面 |
| 设备密钥 | 一期只生成普通签名密钥和协商密钥；确认专用密钥（`P_approve`、`W_approve`）二期补充，补充后通过"设备密钥更新"消息登记到电脑 | 不影响一期配对 |

---

## 2. 调研详情

### 2.1 Hook 配置与事件采集

| 配置文件 | 接入要点 |
| --- | --- |
| `~/.codex/hooks.json` | 注册会话、用户输入、工具调用、权限请求、子代理和结束事件。`SessionEnd` 和 `Interrupt` 的超时上限为 3 秒。 |
| `~/.codex/config.toml` | Codex 用 `trusted_hash` 记录用户已信任的 Hook。配置变更后可能需要用户重新确认。 |
| `~/.workbuddy/settings.json` | 识别权限请求、提问通知、工具调用失败和任务结束等事件。 |
| `~/.codebuddy/settings.json` | 同一事件可以有多个 Hook。安装时保留原有条目及顺序，卸载时只移除 AIState 自己的条目。 |

写入前备份原配置，使用文件锁避免并发写入。采集程序按以下规则处理输入。

- **字段白名单**：只保留 `event`、`ts`、`session_id`、`tool_name`、`permission_mode`、`notification_type`、`call_id`、`turn_id`、`tool_key`（参数的 SHA-256 值）、`tool_outcome`、`final_stop_reason` 等；
- **队列有上限**：stdin 最多读 1MB，单条事件不超过 16KB，队列文件 512KB 后轮转；加锁最多等 1.5 秒（Windows 上并发锁需要重试 `EPERM`/`EACCES`）；
- **输出**：仅采集事件时，Codex 和 CodeBuddy 保持标准输出为空，WorkBuddy 返回 `{}`，由工具自身处理审批；
- **子代理事件**：CodeBuddy 的子代理事件（带 `agent_id`、`parent_session_id` 或 `is_subagent`）直接忽略；
- **对话提问的识别**：WorkBuddy 中，`notification_type: permission_prompt` 且消息为 "needs your permission to use AskUserQuestion" 时，实际是 AI 在对话中提问，不是授权请求；
- **Windows**：输入开头可能带 UTF-8 BOM，需要去掉。

### 2.2 三种工具的 Hook 能力

| 项目 | Codex | CodeBuddy Code CLI | CodeBuddy IDE | WorkBuddy 桌面版 |
| --- | --- | --- | --- | --- |
| 用户级配置 | `$CODEX_HOME/hooks.json`（默认 `~/.codex`）；也可写在 `config.toml` 的 `[hooks]` 中 | `~/.codebuddy/settings.json` 的 `hooks` | 同左（与 CLI 共用） | `~/.workbuddy/settings.json` 的 `hooks`（有的版本目录为 `.workbuddy-ai`） |
| 事件数量 | 14 种 | 27 种以上 | 7 种 | 本机注册了 11 种 |
| 授权请求事件 | PermissionRequest（只在需要确认时触发） | PermissionRequest（"权限对话框出现时"） | 无 | PermissionRequest |
| 返回决定的格式 | `hookSpecificOutput.decision.behavior`：`allow`/`deny`（附 `message`）；多个 Hook 时任一 `deny` 优先；都不决定就显示原本的确认提示 | 兼容 Claude Code：`hookSpecificOutput.decision.behavior`（**待验证**） | 只有 PreToolUse 的 `permissionDecision`：`allow`/`deny`/`ask` | 待验证 |
| 默认超时 | 600 秒（SessionEnd 和 Interrupt 最多 3 秒） | 60 秒 | 60 秒 | 60 秒 |
| 超时上限 | 文档未说明 | 文档未说明 | 文档未说明 | 文档未说明 |
| 超时或失败时 | 本次 Hook 记为失败并继续，授权回到原本的提示 | 同左 | 同左 | 同左 |
| AI 对话提问 | 工具 `request_user_input`（通过 PreToolUse 看到）；**Codex 没有 Notification 事件** | Notification（`idle_prompt`、`elicitation_dialog`）、`AskUserQuestion` 工具 | 不明确 | Notification `permission_prompt` + `AskUserQuestion` |
| 任务结束 | Stop（带 `last_assistant_message`） | Stop、StopFailure | Stop | Stop、FinalStop、StopFailure |
| 中断 | Interrupt | SessionEnd 等 | 不明确 | 不明确 |
| 信任或审查 | 按哈希信任；新增或修改要在 `/hooks` 中审查 | 外部修改要在 `/hooks` 面板审查后生效 | 文档写"重启 Agent 或开新会话"生效 | 不明确 |
| 输出要求 | 退出码 0 且没有输出 = 成功 | 非 JSON 输出可能进入模型上下文，**必须保持不输出** | 同左 | 返回空 JSON 对象 `{}` |
| Windows | 有 `commandWindows` 字段 | Hook 命令**强制用 Git Bash 执行** | 不明确 | 不明确 |

### 2.3 对方案的影响

| 发现 | 方案中的处理 |
| --- | --- |
| Hook 定义变化后需要重新信任 | Hook 命令固定为 `<固定路径>/aistate-hook <工具> <事件> --instance <ID>`；**升级应用只替换程序文件，不改命令字符串和超时值** |
| 写入 Hook 后需要用户在工具里信任 | 接入清单依次显示「已启用」「等待在工具中确认」「等待首次任务」。收到首条真实事件后标记为「已验证」（T-06、T-48） |
| 等待授权时，工具自己的确认界面可能不出现 | 电脑端菜单栏同时弹出这个授权请求（R-10），在电脑前也能直接处理 |
| 超时上限 | 授权 Hook 的超时设为各工具允许的最大值（M0 测出来后写进适配器）；超时后退回工具自己的确认 |
| CodeBuddy 有两种形态 | 一个配置目录对应一个工具实例；按 `tool_name` 风格等特征区分会话来自 IDE 还是 CLI，并按来源决定能否远程授权 |
| 保留已有 Hook | 只追加带 AIState 标记的条目，不修改其他 Hook 的命令、匹配条件或审批决定 |
| CodeBuddy 会把输出加进模型上下文 | `aistate-hook` 默认什么都不输出，只有返回授权决定时才输出 JSON |

### 2.4 iOS 和 watchOS 的能力与限制

| 能力 | 结论 | 对方案的影响 |
| --- | --- | --- |
| 推送启动实时活动 | iOS 17.2 起支持；App 没在运行也能由服务端启动 | 电脑上开始任务时，由云端推送启动实时活动；**最低系统改为 iOS 17.2** |
| 实时活动的限制 | 每个 App 同时最多 5 个；单个最长运行 8 小时，结束后在锁屏最多保留 4 小时；每次推送不超过 4KB；有更新频率预算（优先级 5 不占预算） | **每台电脑只用 1 个汇总的实时活动**；已用时长由界面本地计时（`Text(timerInterval:)`），不靠推送；到 8 小时前自动重建 |
| 实时活动的推送内容 | 由系统直接处理，App 不能先解密 | 推送里只放状态、数量、时间等不敏感字段，外加一小段密文，由扩展用共享密钥解密（M0 验证） |
| 手表显示实时活动 | watchOS 11 起，iPhone 的实时活动自动出现在手表的智能叠放中；可以用 `.small` 尺寸单独设计手表布局 | 满足"有任务时默认显示状态" |
| 手表上的可操作通知 | 从 iPhone 转发的通知：前台类按钮在手表上执行，**后台类按钮回到 iPhone 上执行**；手表 App 的"可交互动态界面"可以放自己的按钮，直接调用手表 App 的代码 | 授权弹窗用可交互动态界面，由手表自己签名并发送决定 |
| 通知的显示与转发 | iPhone 解锁并在使用时，通知只在 iPhone 上显示；iPhone 锁屏时转到手表 | 和需求 W-21 一致 |
| 时效性通知 | 需要 Time Sensitive 能力和用户授权 | 授权请求使用 `interruption-level: time-sensitive` |
| Secure Enclave | iPhone 和 Apple Watch 都支持 P-256 签名和密钥协商；**不支持 Ed25519** | 全套协议统一用 P-256 |

---

## 3. 总体架构

```
┌──────────────────────────────── 电脑（macOS，后续 Windows） ────────────────────────────────┐
│                                                                                           │
│  Codex / CodeBuddy / WorkBuddy                                                            │
│     │  stdin JSON                                                                          │
│     ▼                                                                                      │
│  aistate-hook（Rust 小程序，每次 Hook 启动一次）                                             │
│     ├─ 所有事件（一期含授权请求）──追加写入──▶ ~/.aistate/spool/<实例>/events.spool            │
│     └─ （二期）PermissionRequest ──本机套接字或命名管道（阻塞等待）──┐                           │
│                                                                   ▼                         │
│  aistate-daemon（Tauri 应用的后台核心，常驻）                                                  │
│     ├─ 工具管理：写入、校验、移除 Hook，备份，开关                                              │
│     ├─ 队列读取：监听文件变化，按读取位置增量读                                                │
│     ├─ 状态机：按"工具实例 + 会话"维护状态                                                     │
│     ├─ 待确认提醒（一期）；授权代理（二期）：挂起请求、接收决定、回给 Hook、审计                    │
│     ├─ 加密：配对、密钥、加解密、验签                                                          │
│     ├─ 中继客户端：WebSocket 长连接、断线重连、离线补发                                         │
│     └─ SQLite：会话、请求、审计、设备                                                         │
│  界面（WebView）：菜单栏或托盘面板、连接页、设置、配对二维码（二期：授权弹窗）                     │
└──────────────────────────────────────────┬────────────────────────────────────────────────┘
                                           │ WSS（信封明文只有路由信息，内容端到端加密）
                         ┌─────────────────▼──────────────────┐
                         │ aistate-relay（Rust / axum）         │
                         │  设备认证、配对、消息转发             │
                         │  离线队列（Redis，24 小时）           │
                         │  APNs：普通通知、实时活动、后台推送    │
                         │  PostgreSQL：设备、公钥、推送令牌      │
                         └───────┬──────────────────┬─────────┘
                       APNs 推送 │                  │ WSS（App 在前台时）；二期：HTTPS 提交决定
                ┌────────────────▼───────┐   ┌──────▼────────────────────────────┐
                │ iPhone                  │   │ Apple Watch                        │
                │ · App（SwiftUI）         │◀─▶│ · 智能叠放中的实时活动（系统自动）    │
                │ · 通知服务扩展：解密      │WC │ · 手表 App：会话列表                 │
                │ · 实时活动和小组件扩展     │   │ · 通知界面：待确认提醒（二期加按钮）   │
                │ · 共享 App Group 和钥匙串  │   │ · 表盘复杂功能（WidgetKit）          │
                └─────────────────────────┘   └───────────────────────────────────┘
```

**三条主要数据流：**

1. **状态**：Hook → 本地队列 → 状态机 → 加密快照 → 中继 → App（WebSocket）或推送（通知、实时活动）。
2. **待确认提醒（一期）**：PermissionRequest Hook 生成提醒内容并写入队列，立即返回 → 状态机 → 加密请求 → 中继 → 普通通知（iPhone 或转发到手表）、实时活动切换为"需要确认"；同一会话出现后续事件后，撤回提醒。
3. **授权决定（二期）**：PermissionRequest Hook 通过本机套接字等待 → 手表或 iPhone 签名 → 中继（HTTPS）→ 电脑端验签 → 本机套接字 → Hook 输出 `allow`/`deny` → AI 工具继续执行；同时通知所有设备"已处理"。

---

## 4. 技术选型

| 组件 | 选择 | 考虑过的方案 | 理由 |
| --- | --- | --- | --- |
| 电脑端框架 | Tauri 2 | Electron；Swift 原生 + 以后另写 Windows 版；Python + pywebview | 一套代码覆盖 macOS 和 Windows（满足 X-01）；使用系统自带 WebView，内存小（满足 ≤80MB 的目标）；Rust 核心可以和 Hook 程序、中继共用协议代码；托盘、开机自启、自动更新、单实例都有官方插件 |
| 电脑端界面 | React + TypeScript | Svelte | 团队熟悉度高，组件生态好 |
| Hook 程序 | Rust 静态编译的独立程序 | 捆绑 Node.js 运行脚本；Python | 启动约 5 毫秒，远低于 node 的 40～80 毫秒，满足 Hook 耗时 P95 ≤ 50 毫秒；不依赖运行时，不怕被杀毒软件拦截解释器 |
| 本机进程间通信 | macOS 用 Unix 套接字（权限 0600）；Windows 用命名管道（只允许当前用户访问） | 本机 TCP 端口 | 不占端口，靠文件权限隔离其他用户 |
| 本地存储 | SQLite（rusqlite） | JSON 文件 | 会话、审计、请求需要查询和事务 |
| 文件监听 | `notify` 库（macOS FSEvents，Windows ReadDirectoryChangesW）+ 每 2 秒轮询兜底 | 只轮询 | 低延迟，有兜底 |
| 安全存储 | `keyring` 库（macOS 钥匙串，Windows 凭据管理器） | 自己加密的文件 | 满足 7.3 节的安全要求 |
| 中继服务 | Rust：axum + tokio-tungstenite + a2（APNs） | Go；Node.js | 和电脑端共用协议与加密代码；长连接性能好 |
| 中继存储 | PostgreSQL（设备、配对关系、令牌）+ Redis（在线状态、离线队列、限流） | 只用 SQLite | 支持多实例横向扩展 |
| iOS 和 watchOS | SwiftUI、ActivityKit、WidgetKit、UserNotifications、WatchConnectivity、CryptoKit、LocalAuthentication | Flutter 或 React Native | 实时活动、通知扩展、手表通知界面、Secure Enclave 都需要原生开发 |
| 跨语言加密的一致性 | 用 Rust 生成的测试向量同时在 Swift 中校验 | — | 防止两端实现不一致 |

---

## 5. 电脑端设计

### 5.1 进程与模块

```
AIState.app（Tauri）
├─ 主进程（Rust）
│  ├─ core/adapters/     codex.rs  codebuddy.rs  workbuddy.rs（每个工具一个适配器）
│  ├─ core/installer/    写入、校验、移除 Hook；备份；查找默认目录
│  ├─ core/spool/        读队列、记录读取位置、处理轮转
│  ├─ core/state/        会话状态机、汇总、限流
│  ├─ core/approval/     授权代理、套接字服务、摘要、危险操作识别
│  ├─ core/crypto/       P-256、HKDF、AES-GCM、签名、配对
│  ├─ core/relay/        WebSocket 客户端、离线补发、推送参数
│  ├─ core/store/        SQLite
│  └─ platform/{macos,windows}/  开机自启、钥匙串、路径、命令引号、通知
├─ 界面（WebView）：托盘面板、连接页、实例详情、设置、配对、授权弹窗
└─ 附带程序：aistate-hook（每次启动时与 ~/.aistate/bin/ 中的版本比较，不一致就覆盖）
```

### 5.2 目录约定

| 用途 | macOS | Windows |
| --- | --- | --- |
| Hook 程序（**路径固定，不含空格**） | `~/.aistate/bin/aistate-hook` | `%LOCALAPPDATA%\AIState\bin\aistate-hook.exe` |
| 事件队列 | `~/.aistate/spool/<实例ID>/events.spool` | `%LOCALAPPDATA%\AIState\spool\<实例ID>\events.spool` |
| 实例开关标记 | `~/.aistate/run/off/<实例ID>`（文件存在即表示关闭） | 同左，放在 `%LOCALAPPDATA%` 下 |
| 进程间通信 | `~/.aistate/run/daemon.sock` | `\\.\pipe\aistate-<用户SID>` |
| 数据库和应用数据 | `~/Library/Application Support/AIState/` | `%APPDATA%\AIState\` |

> 与需求 X-04 的差异：Hook 相关文件放在 `~/.aistate`，原因是 Hook 命令里的路径不能有空格（`Application Support` 带空格，各工具 shell 的转义规则不一致）。应用数据仍然按 X-04 存放。

### 5.3 Hook 写入

**写入的 Hook 示例（Codex，`~/.codex/hooks.json`）：**

```json
{
  "hooks": {
    "PermissionRequest": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "/Users/demo/.aistate/bin/aistate-hook codex PermissionRequest --instance inst_codex_01",
            "timeout": 86400,
            "statusMessage": "等待 AIState 确认（也可在菜单栏处理）"
          }
        ]
      }
    ],
    "Stop": [
      {
        "hooks": [
          {
            "type": "command",
            "command": "/Users/demo/.aistate/bin/aistate-hook codex Stop --instance inst_codex_01",
            "timeout": 10
          }
        ]
      }
    ]
  }
}
```

> `timeout: 86400` 只是占位值，M0 测出各工具的上限后写进适配器常量，此后**不再修改**。

**写入规则：**

1. **事件选择**：按适配器声明注册。
   - Codex：除 `PreModelRequest`、`PostModelRequest`、`PreCompact`、`PostCompact` 外全部注册；
   - CodeBuddy 和 WorkBuddy：SessionStart、SessionEnd、UserPromptSubmit、PreToolUse、PostToolUse、PostToolUseFailure、PermissionRequest、Notification、Stop、StopFailure、SubagentStop（WorkBuddy 再加 FinalStop）。
2. **识别自己的条目**：靠命令里的固定路径 `…/.aistate/bin/aistate-hook` 加 `--instance <ID>`。JSON 里不加自定义字段，以免改变 Codex 的哈希、或被工具判为格式错误。
3. **安全写入**：先备份为 `<文件>.aistate-backup-<UTC时间>.bak`，再读取、合并、写临时文件、`fsync`、原子替换，全程持有文件锁。格式错误时拒绝写入（T-16）。
4. **保留其他 Hook**：只在对应事件的数组里追加一组；不改动其他工具或用户写的 Hook。
5. **命令永不变**：同一实例的命令字符串和超时值固定，应用升级不改写；要改就只能视为新实例，重新引导信任。
6. **校验（T-53）**：每 5 分钟、以及应用启动时，检查 AIState 的条目是否还在、是否被改动。缺失时状态改为"Hook 丢失"。
7. **信任引导**：
   - Codex：写入后在界面提示"请在 Codex 中执行 `/hooks` 并信任 AIState 的 Hook（桌面版：设置 > Hooks）"；
   - CodeBuddy CLI：提示"在 `/hooks` 面板审查"；
   - **不替用户写入 Codex 的 `trusted_hash`**：这样会绕过工具的安全审查，不应该做；
   - 收到该实例的第一条事件后，状态自动变为"已验证"；
   - Codex 的"在工具中确认"步骤可以通过**只读**检查 `config.toml` 的 `[hooks.state]` 中是否有 AIState 条目对应的 `trusted_hash` 来自动打勾（条目的键格式为 `<文件>:<事件>:<序号>:<序号>`，需在 M0 确认能否可靠对应到我们的条目）；检测不了就等收到首条事件再打勾。

**移除（T-46）：** 删除命令中带 `--instance <ID>` 的条目；如果用户选择"从备份恢复"，就整体还原备份文件。

**开关（T-07、T-08）：** 关闭时创建 `run/off/<ID>` 标记文件，Hook 程序检查到就立即退出（只是一次文件检查，约 0.1 毫秒）；打开时删除标记。不改动工具的配置文件，所以不会触发重新信任。

### 5.4 `aistate-hook` 采集程序

调用方式：`aistate-hook <工具> <事件> --instance <实例ID>`

```
1. 检查 run/off/<实例> 是否存在；存在就退出（码 0，不输出）
2. 从 stdin 读取最多 1MB，去掉开头的 BOM，解析 JSON；失败就退出（码 0，不输出）
3. 调用适配器规则：
   - 过滤子代理事件，按 session_id、turn_id 校验
   - 按白名单投影字段，工具参数只算 SHA-256
4. 如果是 PermissionRequest（一期）：
   - 调用适配器的 approval_view() 生成提醒内容（操作类型、摘要、涉及文件，见 5.8）；
     存在 run/no-summary 标记（用户关闭了摘要，D-15）时只保留操作类型
   - 把提醒内容放进这条事件的 approval 字段，然后按第 5 步写入；原始参数不落盘
5. 加锁追加写入 spool（单条不超过 16KB，文件超过 512KB 轮转，锁最多等 1.5 秒）
   尝试向 daemon.sock 发一个"有新数据"的提示（非阻塞，失败就忽略）
   退出码 0；stdout 按适配器规则（Codex 和 CodeBuddy 不输出；WorkBuddy 输出 {}，待 M0 确认）
   一期所有事件都在这里结束，不返回任何授权决定
6. （二期）如果是 PermissionRequest 且实例开启了远程授权：改为进入授权流程（见 5.7），
   阻塞等待决定
任何异常：静默退出，不输出，不返回任何决定（D-13）
```

一期中，"待确认"何时结束，由常驻进程根据**同一会话的后续事件**判断：出现 PostToolUse、PostToolUseFailure、下一次 PreToolUse、Stop、Interrupt、SessionEnd 等事件，就认为用户已在电脑上处理，撤回手机和手表上的提醒。各工具在允许或拒绝后分别会产生哪些事件，需要 M0 核实。

**事件投影字段**（`instance_id` 区分工具实例，`source_variant` 区分事件来源）：

```json
{
  "v": 1, "ts": 1766479512345, "source": "codex", "instance_id": "inst_codex_01",
  "source_variant": "cli",
  "event": "PreToolUse", "session_id": "…", "turn_id": "…", "agent_id": null,
  "tool_name": "Bash", "call_id": "…", "tool_key": "sha256:…",
  "permission_mode": "default", "notification_type": null,
  "tool_outcome": null, "final_stop_reason": null, "cwd_name": "aistate"
}
```

`cwd` 只保留最后一级目录名作为项目名，不保留完整路径。

### 5.5 适配器

每个工具一个适配器，统一实现下面的接口（Rust trait）：

```rust
trait ToolAdapter {
    fn tool_type(&self) -> ToolType;
    fn default_dirs(&self, os: Os) -> Vec<DirCandidate>;      // 默认目录，如 CODEX_HOME → ~/.codex
    fn signature_files(&self) -> &[&str];                     // 特征文件，用来判断目录是否正确
    fn hook_file(&self) -> HookFileSpec;                      // 文件名、JSON 路径、格式
    fn events(&self) -> &[HookEventSpec];                     // 注册的事件和各自的超时
    fn command_template(&self, os: Os) -> CommandTemplate;    // 命令格式，含 Windows 写法
    fn capabilities(&self) -> Capabilities;                   // 能否返回决定、超时上限、是否有风险字段
    fn stdout_when_silent(&self) -> &'static str;             // 不返回决定时输出什么（"" 或 "{}"）
    fn project(&self, event: &str, input: &Value) -> Option<Projected>;  // 字段投影
    fn normalize(&self, p: &Projected) -> Vec<StdEvent>;      // 转成标准事件（见 5.6）
    fn approval_view(&self, input: &Value) -> ApprovalView;   // 授权内容：操作类型、摘要、文件、风险
    fn decision_output(&self, d: Decision) -> String;         // 按工具格式输出决定
}
```

**各适配器的要点：**

| 适配器 | 要点 |
| --- | --- |
| Codex | `request_user_input` 工具出现在 PreToolUse 时，标准化为"等待你的回复"（R-15）；`Interrupt` 表示中断（R-05 ②）；`apply_patch` 的参数要解析补丁头（`*** Delete File:`、`*** Update File:`、`*** Add File:`、`*** Move to:`）得到文件列表和操作类型；决定输出 `{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}` |
| CodeBuddy | 默认不输出；忽略子代理事件；按 `tool_name` 风格判断来源（`execute_command`、`write_to_file` 等 → IDE；`Bash`、`Write` → CLI）；Notification 中 `permission_prompt` 表示授权提醒（与 PermissionRequest 按时间去重），`idle_prompt` 和 `AskUserQuestion` 表示等待回复；在 IDE 中 `capabilities.remote_decision = false` |
| WorkBuddy | 默认目录按 `.workbuddy` → `.workbuddy-ai` 的顺序查找；结合通知类型和消息内容识别 `AskUserQuestion` 提问；`FinalStop` 和 `StopFailure` 表示结束和失败；能否返回决定由 M0 结论决定 |

### 5.6 标准事件与状态机

**适配器输出的标准事件：**

`session_started`、`prompt_submitted`、`tool_started`、`tool_finished(ok|failed)`、`approval_requested`、`approval_resolved`、`waiting_reply`、`turn_completed`、`turn_failed`、`interrupted`、`session_ended`

**状态机**（"工具实例 + 会话"为一个单元，与需求第 6 章对应）：

```
             prompt_submitted / tool_*                 approval_requested
  Idle ─────────────────────────────▶ Running ───────────────────────────▶ AwaitingApproval
   ▲                                   │  ▲                                    │
   │ session_started                   │  └──── approval_resolved / tool_* ────┘
   │                                   │
   │                 turn_completed    ▼        waiting_reply
   └──────────────────────────── Completed ◀───────────── （显示"等待你的回复"）
                       turn_failed → Error;  interrupted → Idle;  session_ended → Ended
  Running 超过 30 分钟没有事件 → Stale（AwaitingApproval 不会变成 Stale，D-22）
```

**汇总与限流：**

- 全局汇总：运行中数量、待授权数量、"最需关注的会话"（优先级：待授权 > 出错 > 运行中 > 已完成），供菜单栏图标、实时活动和复杂功能使用。
- 推送限流：
  - 状态变化（进入待授权、完成、出错）立即推；
  - 工具调用次数等计数最多 30 秒推一次，使用 APNs 优先级 5（不占用实时活动的预算）；
  - 已用时长不推送，由界面本地计时。

**队列读取（D-20）：**

- 记录 `(文件 inode/文件ID, 读取位置, 前 64 字节的哈希)`；
- 发现轮转后先读完 `.1` 文件的剩余部分，再从新文件开头读；
- 发现截断时从头读，用事件的 `(ts, session_id, event, call_id)` 去重。

### 5.7 授权代理（二期）

> 一期不实现本节内容。一期的待确认提醒见 5.4 第 4 步，结束判断见 5.4 末尾的说明。

**时序：**

```
AI 工具           aistate-hook              daemon（授权代理）              中继 / 手机 / 手表
  │ PermissionRequest │                          │                                  │
  │──stdin JSON──────▶│                          │                                  │
  │                   │ 检查开关、远程授权设置      │                                  │
  │                   │──连接 daemon.sock───────▶│ 失败：静默退出 → 工具显示原本的确认 │
  │                   │──请求（含原始参数）───────▶│ 生成 request_id；生成摘要和风险标记 │
  │                   │                          │ 写入 SQLite（待处理）               │
  │                   │                          │──加密请求 + 推送参数─────────────▶│ 通知 / 实时活动 / 手表弹窗
  │                   │                          │ 菜单栏弹出授权窗口（R-10）           │
  │                   │◀──每 15 秒心跳───────────▶│                                  │
  │      （阻塞等待，没有 AIState 自己的超时）        │                                  │
  │                   │                          │◀──签名后的决定（HTTPS → WSS）───────│
  │                   │                          │ 验签、检查是否用过、是否仍待处理     │
  │                   │◀──决定：allow / deny──────│──关闭请求（"已在手表上处理"）─────▶│ 所有设备撤回
  │◀──stdout JSON─────│ 退出码 0                  │ 写审计日志                          │
```

**请求结束的几种情况（R-05）：**

| 情况 | 识别方法 | 处理 |
| --- | --- | --- |
| 有设备做出决定 | 收到有效决定 | 回给 Hook；其他设备撤回，并显示"已在 X 上处理" |
| 用户在工具里中断，或工具超时结束了 Hook 进程 | 套接字断开（Hook 进程退出）；或收到同一会话的 `interrupted`、`session_ended` | 标记为失效；所有设备撤回，显示"请求已失效" |
| 电脑端常驻进程退出或崩溃 | Hook 读到连接结束 | Hook 静默退出（不输出）→ 工具显示原本的确认 |
| 电脑端常驻进程重启 | 重启后待处理的请求还在数据库里，但对应的 Hook 已经断开 | 标记为失效并撤回（Hook 会因连接断开而退出，工具回到原本的确认） |

**定期提醒（R-13）：** 待处理请求每 10 分钟重新推送一次（复用同一个 `apns-collapse-id`，避免通知越堆越多）。如果适配器声明的超时上限有限，在到期前 2 分钟再提醒一次："即将回到电脑上处理"。

**多设备抢答（R-06）：** 授权代理按"同一 `request_id` 第一个有效决定生效"处理，后到的决定返回 `already_resolved`。

### 5.8 操作摘要与危险操作识别（一期用于提醒内容，二期用于确认）

| 工具调用 | 操作类型 | 摘要内容 |
| --- | --- | --- |
| `Bash` / `execute_command` / Codex shell | `run_command`；命中删除规则时为 `delete_files` | 命令的前 120 个字符；能解析出的文件参数（最多 5 个）和总数 |
| `apply_patch`（Codex） | 根据补丁头判断：`delete_files`、`modify_files`、`create_files`、`move_files` | 每类的文件数量和前 5 个路径 |
| `Write` / `write_to_file` | 文件已存在时为 `overwrite_file`，否则为 `create_file` | 文件路径 |
| `Edit` / `replace_in_file` | `modify_files` | 文件路径 |
| MCP 工具 / 网络工具 | `mcp_call` / `network` | 工具名，以及参数的前 120 个字符 |

**删除类命令的识别规则（一期只用于醒目显示，二期再加上二次确认；都不会拦截）：**

`rm`、`rmdir`、`unlink`、`git rm`、`git clean`、`find … -delete`、`shred`、`del`、`erase`、`Remove-Item`、`rd`、`mv`（标记为移动）、`> 文件`（标记为覆盖）。

工具自己提供的风险字段（如果有）原样放进 `tool_risk_raw`，并据此设置 `high_risk`（R-07）。

### 5.9 本地数据表（SQLite）

| 表 | 主要字段 |
| --- | --- |
| `instances` | id、工具类型、显示名称、配置目录、目录来源、真实路径、是否开启、是否允许远程授权、状态、最近事件时间 |
| `sessions` | 实例、会话 ID、来源（CLI 或 IDE）、项目名、状态、开始时间、工具调用次数、最近工具、最近事件时间 |
| `approvals` | request_id、实例、会话、操作类型、摘要、是否危险、状态（一期：待处理、已在电脑上处理；二期增加：已允许、已拒绝、已失效）、创建时间、处理时间、处理设备 |
| `audit_log` | （二期）时间、设备、实例、操作类型、决定、request_id（R-08） |
| `devices` | 设备 ID、类型（iPhone 或手表）、所属 iPhone、签名公钥（普通；二期增加确认专用）、协商公钥、配对时间、是否已撤销 |
| `spool_cursors` | 实例、文件 ID、读取位置、前缀哈希 |
| `outbox` | 待发送的密文和推送参数（断网时缓存，D-33） |

### 5.10 Windows 适配要点（M6）

| 项目 | 做法 |
| --- | --- |
| Codex | 用 `commandWindows` 写 Windows 命令：`"C:\\Users\\<用户>\\AppData\\Local\\AIState\\bin\\aistate-hook.exe" codex Stop --instance …` |
| CodeBuddy 和 WorkBuddy | Hook 命令由 **Git Bash** 执行：路径写成 `'/c/Users/<用户>/AppData/Local/AIState/bin/aistate-hook.exe'`，并检测 Git Bash 是否已安装 |
| 文件锁 | 锁文件遇到 `EPERM`/`EACCES` 时，在 1.5 秒内重试；轮转时处理"文件正在使用" |
| 进程间通信 | 命名管道，安全描述符只允许当前用户 |
| 杀毒软件 | `aistate-hook.exe` 和安装包都做代码签名；在排查文档中说明如何加入白名单 |

---

## 6. 云端中继

### 6.1 职责

1. 设备注册和认证：保存公钥，用签名质询登录，签发 1 小时有效的令牌；
2. 配对：撮合电脑和手机，转发配对消息（见 7.2）；
3. 消息转发：电脑 ↔ 手机或手表；对方离线时放进离线队列（保留 24 小时）；
4. 推送：按电脑提供的推送参数，调用 APNs（普通通知、实时活动、后台推送）；
5. 推送令牌管理：普通推送令牌、实时活动启动令牌、实时活动更新令牌；APNs 返回 410 时清理失效令牌。

**中继看不到：** 项目名、命令、摘要、会话内容。
**中继能看到：** 设备 ID、配对关系、消息大小和时间、推送类型、实时活动的不敏感字段（见 8.4）。

### 6.2 接口

| 接口 | 说明 |
| --- | --- |
| `POST /v1/devices` | 注册设备（公钥、平台）；返回设备 ID |
| `POST /v1/auth/challenge`、`POST /v1/auth/token` | 签名质询登录 |
| `POST /v1/pairings`、`POST /v1/pairings/{id}/join`、`POST /v1/pairings/{id}/confirm` | 配对三步 |
| `GET /v1/ws` | WebSocket 长连接（电脑一直连着；App 在前台时连） |
| `PUT /v1/devices/{id}/push-tokens` | 上报 APNs 令牌：`alert`、`la_start`、`la_update:<activity>` |
| `POST /v1/messages` | 发送加密信封（手表和 iPhone 在后台时用） |
| `POST /v1/decisions` | （二期）提交授权决定；**最多等电脑确认 5 秒**，同步返回 `accepted` / `already_resolved` / `invalid` / `desktop_offline` |
| `GET /v1/inbox` | 拉取离线消息 |
| `DELETE /v1/devices/{id}` | 解绑，令牌立即失效（C-06） |

### 6.3 信封格式

```json
{
  "v": 1,
  "id": "msg_01JH…",
  "from": "dev_mac_01",
  "to": ["dev_iphone_01", "dev_watch_01"],
  "kind": "e2e",
  "ct": "<base64: nonce || 密文 || tag>",
  "push": {
    "type": "alert",
    "priority": 10,
    "interruption": "time-sensitive",
    "collapse_id": "apr_9f2c",
    "category": "APPROVAL",
    "thread": "s_7a1e",
    "la": null
  }
}
```

- `push` 由电脑端填写，中继只照着执行；`la` 是实时活动推送需要的明文字段（见 8.4）。
- 每个接收设备的 `ct` 用各自的密钥分别加密；手表和 iPhone 共用同一个内容密钥（见 7.3）时可以合并为一份。

### 6.4 部署

- **实例**：容器化部署；中继本身无状态，可以水平扩展；WebSocket 按设备 ID 一致性哈希路由，或用 Redis 发布订阅在多个实例之间广播。
- **地域**：大陆用户为主时，选择靠近大陆、并且能稳定访问 APNs 的地域（如中国香港）；如需部署在大陆，要另外评估备案和 APNs 的连通性。
- **APNs**：用 `.p8` 令牌认证，密钥存放在云厂商的密钥管理服务中；区分开发环境和生产环境。
- **监控**：消息端到端延迟、APNs 失败率、在线设备数、离线队列长度。

---

## 7. 安全与加密

### 7.1 密钥

| 设备 | 密钥 | 存放位置 | 用途 |
| --- | --- | --- | --- |
| 电脑 | `D_sig`（P-256 签名） | 钥匙串 / 凭据管理器 | 登录中继，签名发出的消息 |
| 电脑 | `D_ka`（P-256 密钥协商） | 同上 | 和每台手机派生内容密钥 |
| iPhone | `P_sig`（普通签名） | Secure Enclave，仅限本机 | 登录、签名"取消"等普通消息 |
| iPhone | `P_approve`（确认专用签名，**二期**） | Secure Enclave，**需要 `.userPresence`**（Face ID、Touch ID 或密码） | 只用来签"确认"（R-03） |
| iPhone | `P_ka`（密钥协商） | Secure Enclave | 派生内容密钥 |
| 手表 | `W_sig`；`W_approve`（**二期**） | Secure Enclave，`WhenUnlockedThisDeviceOnly`（手表解锁时才能用；取下手表后会自动锁定） | 签名普通消息；二期签名"确认" |
| 共享 | `K_content`、`K_la` | iPhone 和手表的共享钥匙串（App Group，首次解锁后可读） | 通知服务扩展解密、实时活动扩展解密、手表 App 解密 |

### 7.2 配对流程

```
1. 电脑：POST /v1/pairings → 获得 pairing_id；生成一次性密钥 t（32 字节，5 分钟有效）
   二维码：aistate://pair?r=<中继地址>&p=<pairing_id>&pk=<D_ka 公钥>&sig=<D_sig 公钥>&t=<t>
2. iPhone 扫码：生成 P_sig、P_ka（二期再生成 P_approve，通过"设备密钥更新"消息登记）
   join：把（公钥 + 设备名）用 ECDH(P_ka 临时密钥, D_ka) 加密，附上 HMAC(t, …) → 中继 → 电脑
3. 双方计算 6 位核对码 = HKDF(D_ka 公钥 ‖ P_ka 公钥 ‖ pairing_id) 取模 10^6，分别显示
4. 用户在电脑上确认两边数字一致 → confirm（电脑签名）
5. 双方派生：K_content = HKDF(ECDH(D_ka, P_ka), "aistate/content/v1")
            K_la      = HKDF(ECDH(D_ka, P_ka), "aistate/la/v1")
6. （二期）询问是否开启远程授权（R-09），默认按用户的选择设置
7. 手表：手表 App 生成 W_sig（二期再生成 W_approve），通过 WatchConnectivity 把公钥交给 iPhone；
   iPhone 用 P_sig 签名一条"添加手表设备"消息发给电脑，电脑把手表登记为该 iPhone 的子设备；
   iPhone 把 K_content 和 K_la 通过 WatchConnectivity 交给手表，存进手表钥匙串
```

### 7.3 内容加密

- 算法：AES-256-GCM；12 字节随机 nonce；附加数据（AAD）为 `"aistate/v1|" + type + "|" + from + "|" + to_group + "|" + id`。
- 各类消息的加密方式：
  - 状态快照、授权请求、关闭通知：用 `K_content` 加密；
  - 实时活动的密文小字段：用 `K_la` 单独加密，泄露后影响范围更小。
- 一期不做前向保密：重新配对就会更换密钥。以后可以加入定期换钥。

### 7.4 授权决定的签名和防重放（R-04，二期）

```json
{
  "request_id": "apr_01JH…",
  "decision": "allow",
  "device_id": "dev_watch_01",
  "decided_at": 1766479520,
  "nonce": "b5f1…",
  "key": "approve",
  "sig": "<ECDSA-P256-SHA256(规范化 JSON)>"
}
```

**电脑端校验：**

1. 设备已登记且未撤销；
2. `allow` 必须用确认专用密钥签名，`deny` 用任一密钥签名都可以；
3. 签名有效；
4. `nonce` 没有用过；
5. `|当前时间 - decided_at| ≤ 300 秒`；
6. 请求仍然待处理；
7. 实例开启了远程授权，且（开启 R-07a 时）`high_risk` 不能远程 `allow`。

**为什么不信任中继：** 中继可能被攻破，但它伪造不了决定，因为没有设备私钥。

### 7.5 隐私边界

| 数据 | 电脑本地 | 中继 | APNs / 锁屏 | App 内 / 手表弹窗 |
| --- | --- | --- | --- | --- |
| 提示词、代码、工具输出 | 不采集 | — | — | — |
| 完整命令和参数 | 只在采集程序的内存中（二期还在授权代理的内存中），用来生成摘要，不落盘 | 不经过 | 不经过 | — |
| 操作摘要（前 120 个字符、前 5 个文件） | 保存在队列和数据库（二期还用于审计） | 只有密文 | **不显示** | 显示（D-15） |
| 项目名、工具名 | 保存 | 只有密文 | 实时活动中显示（可通过 I-16 隐藏） | 显示 |
| 状态、数量、时间 | 保存 | 明文（实时活动推送需要） | 显示 | 显示 |

---

## 8. iPhone 端设计

### 8.1 工程结构

| Target | 内容 |
| --- | --- |
| `AIStateKit`（Swift 包） | 协议模型、加密（CryptoKit）、中继客户端、存储（App Group 中的 SQLite 或 SwiftData） |
| `AIState`（App） | 首页、会话详情、待确认列表和待确认卡片（一期只显示，二期加按钮）、配对、设置、历史 |
| `NotificationService`（通知服务扩展） | 用 `K_content` 解密普通通知，替换标题和正文；把最新状态写进 App Group，供 App 和小组件使用 |
| `Widgets`（WidgetKit） | 实时活动（锁屏、灵动岛、手表 `.small` 尺寸）、主屏幕和锁屏小组件 |
| `AIStateWatch`（watchOS App） | 见第 9 节 |

### 8.2 数据同步

- **App 在前台**：连接中继的 WebSocket，实时接收加密快照和授权请求。
- **App 在后台**：靠普通通知（经通知服务扩展解密）和实时活动推送；每次打开 App 时先调用 `GET /v1/inbox` 补齐离线消息。
- **后台推送**（`content-available`）只用来撤回通知、刷新小组件，不保证一定送达，不能用于关键流程。

### 8.3 通知

| 类型 | 推送参数 | 解密后显示 |
| --- | --- | --- |
| 授权请求 | `category=APPROVAL`、`interruption-level=time-sensitive`、`apns-collapse-id=<请求>`、`thread-id=<不透明会话编号>` | 标题："aistate · Codex 请求删除文件"；正文："请回到电脑上确认"（二期改为"需要你确认，点按查看"；锁屏不显示摘要，I-11） |
| 等待回复 | `category=INFO`、默认级别 | "aistate · Codex 在等待你的回复" |
| 完成 / 出错 / 可能已停止 | `category=INFO` | "aistate · Codex 已完成（用时 18 分钟）" |
| 撤回 | **再发一条相同 `apns-collapse-id` 的通知**，`interruption-level=passive`，不响铃 | 一期："已在电脑上处理"；二期另有"已在 Apple Watch 上确认""请求已失效"。App 拿到后台时间时再调用 `removeDeliveredNotifications` 彻底删除 |

- 推送原文的 `alert` 固定为通用文字"有新的任务动态"，真正的内容放在自定义字段 `e`（密文）中；解密失败时就显示这段通用文字。
- iOS 端的 `APPROVAL` 类别**不注册任何操作按钮**：iPhone 锁屏上不出现"确认"（I-14），点击后通过 `aistate://approval/<request_id>` 打开 App 的待确认卡片（I-13）。

### 8.4 实时活动

**设计原则：**

- 每台已配对的电脑只有一个汇总实时活动；
- 推送内容只放不敏感的字段，外加一小段密文；
- 时长由界面本地计时，不靠推送更新。

```swift
struct AIStateActivityAttributes: ActivityAttributes {
    var machineRef: String          // 不透明编号；电脑名称从 App Group 中查
    struct ContentState: Codable, Hashable {
        var phase: Phase            // idle | running | approval | done | error
        var running: Int            // 运行中的会话数
        var approvals: Int          // 待确认的数量
        var focusSource: String?    // "codex" | "codebuddy" | "workbuddy"（不敏感）
        var focusStartedAt: Date?   // 本地计时的起点
        var toolCalls: Int?
        var e: String?              // K_la 加密的 {project, instanceName, actionType}，最多约 200 字节
    }
}
```

**解密与显示：**

- 实时活动扩展从共享钥匙串读取 `K_la`，解密 `e` 并显示项目名；
- 解密失败或开启了"锁屏时隐藏项目名"（I-16）时，显示通用文字"Codex · 运行中"；
- 这种做法需要在 M0 中验证（实时活动扩展能否读取共享钥匙串）。不可行时的备选：只显示工具名和状态，项目名只在 App 内显示。

**生命周期：**

| 时机 | 动作 |
| --- | --- |
| 电脑上第一个会话开始运行 | App 在前台时直接本地启动；不在前台时，电脑让中继用"实时活动启动令牌"推送启动（iOS 17.2 及以上），App 被唤醒后上报这个实时活动的更新令牌 |
| 状态变化 | 优先级 10 推送 |
| 计数变化 | 最多 30 秒推一次，优先级 5 |
| 所有会话结束 | 发送结束推送，显示最终结果，保留 5 分钟（I-15） |
| 运行满 7 小时 50 分钟 | 先结束再用推送重新启动，避开 8 小时上限 |
| 用户关闭了"频繁更新" | 读取 `frequentPushesEnabled` 并报给电脑端，电脑端调低更新频率 |

点击实时活动时打开 `widgetURL`：`aistate://session/<不透明编号>`；处于待确认状态时打开 `aistate://approval/<最早的请求>`（I-13）。

### 8.5 App 内待确认卡片与授权

**一期：** 待确认卡片显示项目、工具、操作类型、摘要、已等待时长；删除、移动、覆盖文件这类操作用红色突出（I-04a）；底部提示"请回到电脑上确认"，没有按钮。收到"已在电脑上处理"后卡片消失。

**二期：** 卡片加上按钮：

1. 危险操作用红色突出（I-07）。
2. 点"确认"：
   - 危险操作先弹出二次确认；
   - 再用 `P_approve` 签名，系统自动要求 Face ID；
   - 调用 `POST /v1/decisions`，根据返回结果显示提示（I-06）。
3. 点"取消"：用 `P_sig` 签名，不需要验证身份。

---

## 9. Apple Watch 设计

| 功能 | 实现 |
| --- | --- |
| 有任务时默认显示状态（W-01、W-02） | 系统自动把 iPhone 的实时活动显示在手表智能叠放中；用 `.supplementalActivityFamilies([.small])` 单独设计手表布局；待确认时切换为橙色 |
| 状态列表（W-04） | 手表 App 用 SwiftUI 实现；数据来源：iPhone 通过 WatchConnectivity 同步过来；手表能独立联网时直接调用中继 `GET /v1/inbox`（W-22） |
| 待确认提醒（一期，W-10、W-13 至 W-15） | `WKNotificationScene(controller: ApprovalNotificationController.self, category: "APPROVAL")`，**一期 `isInteractive = false`**：自定义长视图显示项目、工具、操作和摘要，删除类操作用红色，底部提示"请回到电脑上确认" |
| 授权弹窗（二期，W-11、W-12、W-16） | 同一个通知界面改为 `isInteractive = true`，加上"确认"和"取消"按钮；危险操作在界面里再确认一次 |
| 按下按钮后（二期） | 用 `W_approve` 或 `W_sig` 签名 → 先用 `URLSession` 直接发 `POST /v1/decisions`（经 iPhone 蓝牙代理或 Wi-Fi），10 秒内没成功就改用 `WCSession.sendMessage` 交给 iPhone 转发 → 根据结果显示"已确认，任务继续执行"等提示 |
| 解锁与佩戴（二期，W-11） | 签名密钥设为"解锁时才能用"：手表锁定时签名会失败，界面显示"请在 iPhone 上处理"。佩戴检测会在取下手表时自动锁定，因此满足"已解锁且佩戴" |
| 撤回（W-13） | 相同 `apns-collapse-id` 的替换通知会同步更新到手表；如果手表 App 正在显示提醒，收到"已处理"消息后刷新界面 |
| 表盘复杂功能（W-05） | 用 WidgetKit 实现；数据来自手表 App 的共享容器；iPhone 收到状态变化并有后台时间时，用 `transferCurrentComplicationUserInfo` 推送更新（每天有次数限制，只在待确认、出错这类关键变化时使用）。复杂功能只做汇总，实时状态以实时活动为准 |
| 不同提醒的震动（W-20） | 待确认使用时效性通知并带声音；完成类使用普通级别 |

**（二期）为什么不用系统的通知按钮：** 从 iPhone 转发到手表的通知，点后台类按钮时代码会在 **iPhone** 上执行，这时无法确认是"手表已解锁且戴在手上"，也很难在手表上显示结果；而可交互动态界面中的按钮直接执行手表 App 的代码，可以在手表上签名并立即显示结果。

---

## 10. 消息类型（加密内容）

| type | 方向 | 主要字段 |
| --- | --- | --- |
| `snapshot` | 电脑 → 手机 | machine、sessions[]（实例、名称、项目、状态、开始时间、计数、最近事件时间）、汇总 |
| `approval_request` | 电脑 → 手机、手表 | 见需求文档 8.5 节；另加 `waited_since`；一期 `remote_decision_supported=false` |
| `approval_closed` | 电脑 → 手机、手表 | request_id、结果（一期：`handled_on_desktop`；二期增加 `allowed`/`denied`/`invalid`）、处理设备的名称 |
| `approval_decision` | （二期）手机、手表 → 电脑 | 见 7.4 |
| `notice` | 电脑 → 手机 | kind（`completed`/`failed`/`waiting_reply`/`stale`）、会话、用时 |
| `device_add` | iPhone → 电脑 | 手表的公钥，由 iPhone 签名 |
| `settings_sync` | 双向 | 通知偏好（I-24）、隐私设置、`frequentPushesEnabled` |

所有消息都带 `v`（版本）。接收端忽略不认识的字段，保证向前兼容。

---

## 11. 关键流程

### 11.1 一期：Codex 删除文件前，手表提醒，回电脑确认（验收 6a）

```
1. Codex 准备执行 apply_patch（包含 *** Delete File: src/old/a.ts 等 3 个文件），需要用户确认，
   触发 PermissionRequest
2. aistate-hook 用适配器解析出 delete_files ×3，把提醒内容写进事件，追加到队列，立即退出（不输出）；
   Codex 照常显示自己的确认界面
3. 常驻进程读到事件：会话状态变为"待授权"，生成 request_id；推送：
   - 时效性通知（category=APPROVAL），iPhone 锁屏时转发到手表
   - 实时活动切换为 approval（优先级 10）
4. 手表强震动，显示："aistate · Codex 请求删除 3 个文件"、src/old/a.ts …，以及"请回到电脑上确认"
5. 用户回到电脑，在 Codex 中点"允许"
6. Codex 执行删除，触发 PostToolUse → 常驻进程判断"已在电脑上处理"，发出 approval_closed；
   iPhone 和手表上的通知被替换为"已在电脑上处理"；实时活动恢复为 running
```

### 11.1b 二期：在手表上直接确认

```
1. Codex 准备执行 apply_patch（包含 *** Delete File: src/old/a.ts 等 3 个文件），需要用户确认，
   触发 PermissionRequest
2. aistate-hook 把请求交给常驻进程；常驻进程解析出 delete_files ×3，判定为危险，生成 request_id
3. 常驻进程推送：
   - 时效性通知（category=APPROVAL），iPhone 锁屏时转发到手表
   - 实时活动切换为 approval（优先级 10）
   - 电脑菜单栏弹出授权窗口
4. 手表强震动，显示："aistate · Codex 请求删除 3 个文件"，以及 src/old/a.ts …
5. 用户点"确认"，再点"确定删除？" → 手表用 W_approve 签名 → POST /v1/decisions
6. 中继通过 WebSocket 转给电脑 → 验签通过 → 回复 aistate-hook：allow
   aistate-hook 输出 {"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}
7. Codex 执行删除；常驻进程发出 approval_closed；iPhone 上的通知被替换为"已在 Apple Watch 上确认"；
   菜单栏弹窗关闭；实时活动恢复为 running
8. 手表显示"已确认，任务继续执行"（这时 POST 请求同步返回了 accepted）
```

### 11.2 用户在 Codex 里中断任务

- **一期**：Codex 触发 `Interrupt` → 常驻进程把该会话的待确认请求标记为已结束 → 所有设备上的提醒被撤回。
- **二期**：Codex 触发 `Interrupt`，同时结束正在等待的 PermissionRequest Hook 进程（需验证）→ 常驻进程发现套接字断开 → 请求标记为失效 → 所有设备上的通知被替换为"请求已失效"，手表弹窗关闭。

### 11.3 电脑断网

- 普通事件照常写进本地队列；状态机继续更新；`outbox` 只保留每个会话的最新快照，以及所有提醒类消息。
- 网络恢复后按时间顺序补发；过期的中间状态合并为最终状态（7.2 节可靠性要求）。
- 断网期间出现的授权请求，恢复后如果仍在等待，再推送到手机（二期：断网期间在菜单栏照常处理）。

---

## 12. 性能与可靠性

| 指标 | 目标 | 做法 |
| --- | --- | --- |
| Hook 耗时 P95（一期所有事件） | ≤ 50 毫秒（预计约 5 毫秒） | Rust 静态程序；一次追加写入；通知常驻进程的方式是非阻塞的 |
| 事件到手机通知 P95 | ≤ 3 秒 | 文件监听加提示，常驻进程收到后约 10 毫秒内读取；WebSocket 长连接；APNs 优先级 10 |
| 授权决定回到工具 P95（二期） | ≤ 3 秒 | 手表或 iPhone 直接用 HTTPS 提交；中继通过 WebSocket 下发；本机套接字回给 Hook |
| 电脑端常驻内存 | ≤ 80MB | 窗口关闭时释放 WebView；Rust 核心约 20MB |
| 手表耗电 | 不轮询 | 靠推送和实时活动驱动 |
| 不影响 AI 工具 | 任何故障都放行 | Hook 遇到任何异常都静默退出码 0；一期从不返回决定；二期授权等不到决定时，交回工具自己的确认 |

---

## 13. 对需求文档的修改建议

| 需求 | 建议修改 | 原因 |
| --- | --- | --- |
| T-06、T-15、T-48 | **已采纳**。在工具详情抽屉内展示接入步骤和当前进度 | Codex 和 CodeBuddy 都要求用户审查 Hook |
| T-50 | ~~补充："Hook 命令字符串和超时值一经写入长期不变"~~ **已采纳**（v0.3，并要求一期就按二期需要设定超时值） | 定义变化会触发重新信任 |
| R-01 | ~~补充："一直等待以工具允许的超时上限为准"~~ **已采纳**（v0.3，R-01 移到二期） | 文档没有"不限时"选项 |
| 1.3 一期工具支持 | 写明：CodeBuddy IDE 的待确认提醒能否实现以 M0 结论为准；二期远程确认时，CodeBuddy IDE 只做提醒，WorkBuddy 以二期前的验证结论为准 | IDE 没有 PermissionRequest；WorkBuddy 未经验证 |
| 7.4 兼容性 | ~~iOS 最低版本改为 17.2~~ **已采纳**（v0.3） | 用推送启动实时活动需要 17.2 |
| X-04 | Hook 程序、队列和运行时文件放在 `~/.aistate`（Windows 为 `%LOCALAPPDATA%\AIState`） | Hook 命令里的路径不能有空格 |
| I-22、W-13 | 写明撤回方式：先用一条相同标识的通知替换为"已处理"，再在有条件时删除 | iOS 不保证能在后台直接删除已送达的通知 |
| W-05 | 写明表盘复杂功能是"近实时"，实时状态以智能叠放中的实时活动为准 | 复杂功能的更新次数有限 |
| D-14 | 队列改为每个工具实例一个文件 | 避免多个实例抢同一把锁 |

---

## 14. M0 技术验证清单（2 周）

**一期必做（M0）：**

| # | 验证项 | 方法 | 通过标准 | 不通过时的备选 |
| --- | --- | --- | --- | --- |
| 1 | 三种工具的事件采集：各事件的真实输入字段、子代理事件、会话 ID 是否稳定 | 写只记录的测试 Hook，实际跑任务 | 能区分运行中、待确认、完成、出错、中断、对话提问 | 用相邻事件推断，界面标明"推断状态" |
| 2 | **用户在电脑上允许或拒绝后，各工具分别产生哪些事件** | 分别点允许和拒绝，记录事件顺序 | 能可靠判断"已在电脑上处理"，用于撤回提醒 | 下一次任何事件或会话结束时撤回 |
| 3 | 各工具 PermissionRequest Hook 的**超时上限** | 依次设置 3600、86400、604800 秒，观察是否被接受、是否报错 | 记录每个工具能接受的最大值，一期写入 Hook 时就用它（T-50） | 用能接受的最大值 |
| 4 | Codex 的信任流程 | 写入后启动 Codex 命令行版和桌面版 | 出现 Hooks need review，信任后运行；之后替换 `aistate-hook` 程序文件**不会**触发重新信任 | — |
| 5 | Codex 的信任记录能否只读检测（接入步骤自动打勾） | 读取 `config.toml` 的 `[hooks.state]` | 能对应到 AIState 的条目 | 收到首条事件时再打勾 |
| 6 | CodeBuddy 命令行版和 IDE：事件列表、`/hooks` 审查、不输出是否可以、能否区分来源 | 实测 | 记录 | IDE 只显示状态，不做待确认提醒 |
| 7 | WorkBuddy 桌面版：Hook 改动后需要重启还是审查、什么都不输出是否可以、配置目录（`.workbuddy` 或 `.workbuddy-ai`） | 实测 | 记录 | — |
| 8 | 实时活动由推送启动（App 已被结束运行） | 真机测试 | 3 秒内出现；App 被唤醒并上报更新令牌 | App 被打开时再本地启动 |
| 9 | 实时活动扩展能否读取共享钥匙串，解密 `e` 字段 | 真机测试 | 能显示项目名 | 锁屏只显示工具名和状态 |
| 10 | watchOS 11 智能叠放中自动显示实时活动、`.small` 布局、点击后的行为 | 真机测试 | 有任务时抬腕就能看到 | 引导用户手动添加 |
| 11 | 手表自定义通知长视图（不可交互）显示提醒内容 | 真机，iPhone 锁屏场景 | 显示项目、工具和摘要 | 使用系统默认长视图 |
| 12 | 用相同 `apns-collapse-id` 替换已送达的通知（iPhone 和手表） | 真机测试 | 两端都被替换 | 改用后台推送删除 |
| 13 | Hook 程序耗时 | 用 hyperfine 测 1000 次 | P95 ≤ 50 毫秒 | — |
| 14 | 端到端延迟 | 在电脑上打时间戳，对比手机收到的时间 | P95 ≤ 3 秒 | 调整中继部署地域 |

**二期开发前再做：**

| # | 验证项 | 方法 | 通过标准 | 不通过时的备选 |
| --- | --- | --- | --- | --- |
| 15 | Codex 命令行版和桌面版：PermissionRequest 返回 `allow`/`deny` 是否生效 | 测试 Hook 分别返回两种决定 | allow 时不再提示，直接执行；deny 时不执行，模型收到 `message` | 该形态只做提醒 |
| 16 | Codex 在 Hook 等待期间是否还显示原本的确认；中断时是否结束 Hook 进程 | 观察界面，在等待期间中断 | 记录行为 | 依靠菜单栏弹窗（R-10）；用 Interrupt 判断失效 |
| 17 | CodeBuddy 命令行版、WorkBuddy 的决定格式是否生效 | 测试 `hookSpecificOutput.decision.behavior` | 生效 | 只做提醒 |
| 18 | CodeBuddy IDE 能否用 PreToolUse 的 allow/deny 实现远程确认 | 实测 | 评估是否与 IDE 自己的确认冲突 | 只做提醒 |
| 19 | 手表可交互通知界面：按钮执行、签名密钥能否使用、URLSession 能否成功 | 真机测试 | 从点击到电脑收到决定 ≤ 3 秒 | 改用 WatchConnectivity 交给 iPhone 转发 |

**M0 的产出：** 填写完整的工具能力矩阵（替换 2.2 节中"待验证"的项目）；每个工具的真实 Hook 输入样例（脱敏后放进测试数据目录 `fixtures/`）；各工具授权 Hook 的超时值（写进适配器常量）；确定一期支持的工具范围。

### 14.1 M0 实测记录：Codex 桌面版（2026-12-23）

在本机 ChatGPT 桌面版的 Codex 中，用 `aistate` 命令行接入 `~/.codex` 后实测。真实事件和原始输入的结构已脱敏，放在 `crates/aistate-core/tests/fixtures/`，并有回放测试。

| 验证项 | 结论 |
| --- | --- |
| Hook 信任（第 4 项） | 写入后在 Codex 中信任即可运行；Codex 桌面版与命令行共用 `~/.codex/hooks.json` |
| 信任记录检测（第 5 项） | 可行：`config.toml` 中键为 `[hooks.state."<hooks.json 绝对路径>:<事件蛇形名>:<分组序号>:<条目序号>"]`，与 AIState 写入的位置一致 |
| 事件采集（第 1 项） | SessionStart、UserPromptSubmit、PreToolUse、PostToolUse、PermissionRequest、Stop、SessionEnd 均正常；关闭对话时发 SessionEnd |
| 允许后的事件（第 2 项） | PreToolUse → PermissionRequest → （用户允许）→ PostToolUse，提醒在 PostToolUse 时撤回 |
| 拒绝后的事件（第 2 项） | PreToolUse → PermissionRequest → （用户拒绝）→ Stop，**没有 PostToolUse**；提醒在 Stop（或下一次工具调用）时撤回 |
| 授权请求的输入结构 | **没有 `tool_use_id`**（PreToolUse、PostToolUse 有 `exec-…` 编号），只能按先后顺序对应；`tool_input` 比普通调用多 `description`（Codex 生成的请求说明，如“是否允许使用网络访问百度以获取页面标题？”）和 `sandbox_permissions: "require_escalated"` |
| 提权前的沙箱尝试 | 需要提权的命令会先在沙箱里执行一次（PreToolUse/PostToolUse），失败后再发 PermissionRequest |
| 工具执行结果 | Bash 的 `tool_response` 是纯文本输出，没有退出码，**无法判断执行是否失败**；工具失败次数统计对 Codex 不可用 |
| AI 在对话中提问 | 使用 `request_user_input_async`：工具约 50 毫秒就返回（`tool_response` 带 `accepted`），等待状态持续到用户回复或本轮终止，正常 Stop 后显示“已完成” |
| 权限档位 | 每个事件带 `permission_mode`；会话选“完全访问”时为 `bypassPermissions`，此时不会出现授权请求 |
| 采集程序耗时 | 发布版 P50 12.3 毫秒、P95 15.0 毫秒 |

**仍待验证：** 授权 Hook 的超时上限（第 3 项）；CodeBuddy、WorkBuddy 的同类验证（第 6、7 项）；iOS 和 watchOS 相关各项（第 8～12 项）。

---

## 15. 测试方案

| 层级 | 内容 |
| --- | --- |
| 单元测试 | 适配器投影和标准化（用真实样例做快照测试）；状态机（基于属性的测试）；队列读取（轮转、截断、并发）；补丁解析；删除命令识别；加密（Rust 和 Swift 共用测试向量） |
| 集成测试 | 模拟各工具的调用顺序来运行 `aistate-hook`；待确认提醒的生成与撤回（允许、拒绝、中断、会话结束）；Hook 写入、合并、移除（含多组已有 Hook 的模拟配置）；二期增加授权代理的所有结束情况 |
| 端到端测试 | 中继 + 模拟 APNs + 模拟 iPhone 客户端，跑通配对、快照、待确认提醒、撤回、离线补发；二期增加授权决定 |
| 真机测试 | 第 14 节的第 8 至 14 项转为回归用例；覆盖 iPhone 锁屏和解锁、手表戴上和取下、断网；二期增加多设备抢答 |
| 兼容测试 | 每个工具记录已验证的版本范围；工具升级后在持续集成中用新版本跑一遍 Hook 样例 |
| 持续集成 | macOS 和 Windows 上都跑核心层的测试（X-06）；iOS 跑 XCTest 和 UI 测试 |

---

## 16. 风险

| 风险 | 影响 | 对策 |
| --- | --- | --- |
| 一期判断"已在电脑上处理"依赖后续事件 | 拒绝后工具不立即产生新事件时，提醒撤回会延迟 | M0 第 2 项；会话出现任何新事件或结束都撤回 |
| 一期写入的 Hook 超时值不合适，二期要改 | 二期升级时用户要重新信任 Hook | M0 第 3 项测出上限，一期就写入最终值 |
| （二期）Codex 桌面版或 WorkBuddy 不接受 Hook 返回的决定 | 这些工具无法远程授权 | 第 15、17 项；在适配器中声明能力，界面上如实说明 |
| （二期）工具超时上限较短（例如 600 秒） | 无法做到"一直等" | 超时后退回工具自己的确认；到期前提醒；向用户说明 |
| 工具升级后 Hook 格式变化，或配置被覆盖 | 采集失效 | 定期校验配置；兼容性持续集成；标记为"Hook 丢失"并提示 |
| 用户忘记在工具里信任 Hook | 收不到事件 | "等待在工具中确认"状态、接入步骤清单和"怎样完成确认"帮助；长时间未验证就提醒 |
| 实时活动扩展不能解密 | 锁屏不显示项目名 | 退回只显示工具名的方案（M0 第 9 项） |
| 推送预算和实时活动 8 小时上限 | 显示中断 | 优先级 5 和 10 搭配使用；本地计时；到时自动重建 |
| 中继被攻破 | 泄露元数据 | 内容端到端加密；最小化中继保存的数据；二期决定需要设备签名 |
| 多个进程同时写配置文件 | 写入冲突 | 文件锁 + 原子替换 + 写入前后校验 |

---

## 17. 人员与排期建议

| 角色 | 人数 | 负责 |
| --- | --- | --- |
| Rust / 电脑端 | 1～2 | 核心层、Hook 程序、适配器、Tauri 界面、中继 |
| iOS / watchOS | 1～2 | App、扩展、手表 App、加密实现 |
| 产品 / 测试 | 0.5～1 | M0 实测、真机回归、各工具版本跟踪 |

按需求文档的里程碑，一期共约 13 周：M0 验证 2 周 → M1 电脑端 3 周 → M2 云端与 iPhone 4 周 → M3 手表 2 周 → M4 内测 2 周。去掉远程确认后，一期比原计划少约 3 周。

其中 **M0 第 1 至 7 项的结论决定一期支持哪些工具，以及写入 Hook 的最终格式**，应最先完成。二期（M5 远程确认，约 4～5 周）开始前，先完成第 15 至 19 项验证。
