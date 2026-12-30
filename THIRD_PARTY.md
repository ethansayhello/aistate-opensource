# 第三方依赖与素材

**简体中文** · [English](THIRD_PARTY.en.md)

[MIT 许可证](LICENSE) 适用于本项目拥有权利的代码。第三方组件保留各自的许可与署名要求。

| 范围 | 清单与核对方法 |
| --- | --- |
| Rust | [Cargo.lock](Cargo.lock) 固定依赖。可用 `cargo metadata --locked --format-version 1` 核对版本及许可字段，并检查各包随附的许可文件。 |
| Node.js | [server/package-lock.json](server/package-lock.json) 固定依赖。安装后查看 `server/node_modules/ws/LICENSE`，再分发时保留相应声明。 |
| 工具图标 | [assets/activity](assets/activity/) 包含兼容工具的标识。发布前逐项确认来源和再分发授权，无法确认时使用自有素材替换。 |

Codex、WorkBuddy、CodeBuddy 和 Apple 产品名称用于标识兼容平台和工具。项目许可证不授予第三方商标使用权。
