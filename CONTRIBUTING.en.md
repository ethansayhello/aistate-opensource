# Contributing to AIState

[简体中文](CONTRIBUTING.md) · [Getting started](README.en.md) · [File guide](docs/files.en.md)

This repository covers clients, collectors, relay and the Chinese admin console. For sync fixes, explain which platforms and tool versions are affected and how the state should change.

## Local checks

From the root use stable Rust 1.85+ with rustfmt and Clippy, Node.js 20+, npm and Python 3.9+. Apple development also requires Xcode and the relevant simulator runtimes.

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

Server tests use temporary directories and loopback. Exercise HTTP routes with administration enabled and disabled. After Apple client or sync protocol changes, run `python3 scripts/test-daily.py`. Follow `target/daily/latest.txt` to the report and inspect both screenshots, notification order and activity reuse. Simulated pushes cannot verify physical delivery through APNs.

## Conventions

- Format Rust with rustfmt. Keep protocol and event types in the core and tool-specific input handling in adapters.
- Share Swift protocol and display rules under `apps/shared`. Maintain Chinese and English copy. Check long text, light and dark mode, and unpaired devices. The watch is optional.
- Use ES modules and the built-in Node test runner. Validate permissions, origin and input length on admin routes. Test anonymous requests and failures. Keep the console in Chinese.
- Generate test accounts, IDs and tokens in isolated directories. Use example domains, reserved addresses and fictional data. Exclude real credentials, pairing codes and user requests from logs and assertions.

## Before submitting

Keep commits focused. Check `git diff --cached --stat`, then review staged changes and outgoing history. Explain motivation, implementation, coverage and untested cases in the pull request. Add regression cases for state transitions and redacted screenshots for UI changes. Exclude build outputs, signing files, account data and real session samples. Follow the [security policy](SECURITY.en.md) for sensitive issues.

Optionally list private hostnames and team identifiers in `../aistate-local/development/private-values`, one per line. Matching uses case-insensitive ASCII substrings. Keep passwords and keys out of this list.

```bash
git diff --cached --check
python3 scripts/check-secrets.py --staged
python3 scripts/check-secrets.py --history
```
