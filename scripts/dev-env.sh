#!/bin/sh
# 使用项目内的 Rust 工具链：在仓库根目录执行 `. scripts/dev-env.sh`
AISTATE_REPO="$(cd "$(dirname "${BASH_SOURCE:-$0}")/.." 2>/dev/null && pwd)"
[ -d "$AISTATE_REPO/.toolchain" ] || AISTATE_REPO="$(pwd)"
export RUSTUP_HOME="$AISTATE_REPO/.toolchain/rustup"
export CARGO_HOME="$AISTATE_REPO/.toolchain/cargo"
export PATH="$CARGO_HOME/bin:$PATH"
# rustup 默认下载方式在部分受限环境中无法校验证书，改用 curl
export RUSTUP_USE_CURL=1
