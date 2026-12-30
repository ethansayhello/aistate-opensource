# Security policy

[简体中文](SECURITY.md) · [English README](README.en.md)

## Private reports

Use **Security → Report a vulnerability** in the repository. If unavailable, ask a maintainer for a private channel first. Include affected versions, prerequisites, minimal reproduction steps and impact. Never put credentials, personal details, pairing codes, device tokens or full logs in public issues.

## Deployment boundaries

- Run the relay and console with limited privileges. Restrict the data directory to the service account. Administration defaults to off. Delete the temporary password and one-time activation file after setting a new password. Check [migration steps](docs/configuration.en.md#account-migration) before upgrading.
- Expose only a trusted HTTPS proxy. Restrict hosts and overwrite forwarded headers. Separate signing material, admin accounts and data across environments. Keep private keys outside the checkout under restrictive permissions or in Keychain.
- Previews may expose sensitive content on the Lock Screen. Disable them before sharing screenshots. Review [metadata visibility](README.en.md#privacy-and-security), [feedback](README.en.md#feedback) and [usage statistics](README.en.md#usage-statistics). Protect backups too.

## Before publishing

1. Run `python3 scripts/check-secrets.py` and `python3 scripts/check-secrets.py --history` for the working tree and reachable local history. These checks cover common text patterns and sensitive paths and skip binary content. Separately review screenshots, binary metadata, authors, messages, remote branches and tags, release assets and CI logs.
2. Revoke or rotate exposed credentials immediately, inspect access records and revoke related sessions. Earlier commits and copies can retain deleted content.
3. For sensitive history, prefer a reviewed source snapshot in a fresh repository. Retain the original privately. Exclude old branches, tags, object stores and local settings. Coordinate cleanup and independent review with maintainers if history must be preserved.
