# Self-hosting and upgrades

[简体中文](configuration.md) · [English README](../README.en.md) · [File guide](files.en.md)

For Mac-only monitoring or the phone demo, skip public deployment. Otherwise [start the relay](../README.en.md#self-hosting) and check its local `/health` response before configuring clients.

## Local build settings

See [first run](quick-start.en.md). The [reader](../scripts/project_config.py) resolves each key in order from the environment, checkout `.env.local.json`, external `../aistate-local/development/.env.local.json`, then defaults. Omit a key to inherit it. Empty strings override lower layers. Use `bash scripts/setup.sh` or `bash scripts/setup.sh --external`. Use an absolute `AISTATE_LOCAL_DIR` outside the checkout to relocate the external files. Existing settings are preserved.

For local Mac signing, set `AISTATE_SIGN_IDENTITY` or store a certificate fingerprint in the project `.env.macos-signing` or external `signing/.env.macos-signing`, in that order. Use mode 700 for private directories and 600 for files. The example below creates an external file. Keep credentials out of both build files.

| Key | Meaning |
| --- | --- |
| `AISTATE_RELAY_HOST` | Public hostname or IPv4 address, without scheme, port, path or credentials. Anyone can read it in the app's Info.plist |
| `AISTATE_DOWNLOAD_HOST` | Optional Mac download website for the unpaired iPhone screen. Enter the host only. |
| `AISTATE_APPLE_TEAM` | Team for Apple project signing and Mac distribution |
| `AISTATE_NOTARY_PROFILE` | Name of the local Keychain profile for notarization |

If the file exists, edit it in place. For a new file, replace the example hostname and run from the repository root.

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

The server does not load the client's JSON. Set [relay variables](../README.en.md#public-deployment) in a restricted service environment file. Point `APNS_KEY_FILE` to a server-only key or omit it to disable push. Keep administrator accounts with server data. Package reviewed source files only, excluding local settings and Git metadata.

## Client builds

For a relay at the HTTPS root, run both builds in the same terminal. Replace the sample host or omit the first line if you configured it in JSON.

```bash
export AISTATE_RELAY_HOST=relay.example.org
export AISTATE_ENV=production
bash scripts/build-macos.sh --build-only
python3 scripts/generate-apple-project.py
```

The unpaired iPhone app links to the latest GitHub release by default. To offer your own Mac download page, export `AISTATE_DOWNLOAD_HOST=downloads.example.org` before generating the project. The app opens the HTTPS root of that host. Pairing and sync still use the relay host.

| Build | Address with the example host |
| --- | --- |
| Mac development and Apple Debug by default | `https://relay.example.org/test` |
| Development with `AISTATE_ENV=production`, Apple Release and Mac distribution | `https://relay.example.org` |
| No host configured | `http://127.0.0.1:8787` on the device itself |

Set `"AISTATE_MAC_ENV": "production"` or `"test"` in local JSON to keep Mac rebuilds on the paired phone’s environment. An explicit `AISTATE_ENV` takes precedence. Each environment has separate pairings and delivery queues. This Mac preference does not affect iPhone, Watch, isolated daily runs or distribution builds.

Use environment variables for `AISTATE_ENV` and `AISTATE_BUNDLE_PREFIX`. For hardware builds also set the team and enable the capabilities for each target in your Apple developer account. Regenerate the project, rebuild and pair again after changing hosts. Match the six digits before confirming. Run a non-sensitive task and verify running, waiting for reply and completed states. Use the [isolated suite](../README.en.md#development-and-testing) for routine work.

## Account migration

For new installations follow [initialization](../README.en.md#administration). Use `umask 077` and redirect initialization output to a new private file outside the repository. Never print credentials to the terminal or pass them through CI logs, chat or command arguments.

1. Stop the old service. Privately back up the data and matching `.admin` file. Preserve existing accounts. For an installation never activated, quarantine the old account offline before reinitializing and discard its activation material.
2. If an activated legacy file lacks `username`, choose a username and set `AISTATE_ADMIN_USERNAME` in the private server environment. The staging unit reads `/etc/aistate-test/admin.env`. Restrict it to the system administrator. Without this setting the legacy admin API returns 503 while relay sync remains available.
3. Restart and sign in with the chosen username and existing password. Change the password immediately to at least 12 characters. This revokes other sessions. After login persists the username, remove the migration variable, restart and verify login again. The variable cannot reset stored credentials.

## Staging

Use separate data, accounts, cookies and push keys for staging and production. The [Nginx snippet](../server/deploy/test-location.inc) expects a test relay at `127.0.0.1:18789` with `AISTATE_STAGE=test` and `TRUST_PROXY=1`. Restrict access to the trusted proxy. Replace `__RELAY_HOST__` and include the snippet inside the appropriate HTTPS `server` block. Define this WebSocket mapping at `http` scope.

```nginx
map $http_upgrade $aistate_connection {
    default upgrade;
    '' close;
}
```

Run `nginx -t` before enabling changes. Check `/test/health` and `/test/admin/`. The proxy removes the test prefix and forwards only the test session cookie to the admin route. Paths on one host share a browser origin. Use separate hosts for stronger isolation.

- `bash scripts/probe-staging.sh` checks encrypted pairing, WSS, read-only watch access and revocation with temporary devices. Use a separate sandbox key for staging push.
- `bash scripts/test-staging.sh <phone-UDID> <watch-UDID>` targets a booted simulator pair. For a Mac without a test pairing, prefix with `PAIR_SIMULATOR=1` to exchange an invitation in a private temporary directory and compare the independently computed codes. This restarts the Mac development app.

## Certificate monitoring

Adapt [service templates](../server/deploy/) to local paths, users and data directories. Create a private server-side `certificates.env`. Configure the same `AISTATE_RELAY_HOST` for the IP certificate and/or `AISTATE_CERT_DOMAIN` for domain certificates on the collector and relay. Set `AISTATE_CERT_STATUS` on the relay to the collector's output path. Verify renewal unit names in the [collector](../server/certificates.mjs).

Every five minutes the timer checks the certificates Nginx serves for the IP, apex and www, renewal exit results and timers. The status file excludes private keys. The first sample establishes a baseline. A changed fingerprint records replacement separately from a successful check.

Inspect `journalctl -u aistate-cert-watch.service` for failed renewal, stopped timers, verification errors, gaps over 24 hours or low remaining validity (two days for IP and fourteen for domains). The console also warns about snapshots older than 15 minutes.
