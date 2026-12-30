# First run on macOS

[简体中文](quick-start.md) · [Overview](../README.en.md) · [Configuration](configuration.en.md)

## Track a task on your Mac

Install Git, Python 3.9+, stable Rust 1.85+ with Cargo, and Xcode. Launch Xcode once to finish setup. Full setup also requires Node.js 20+ and npm. Setup leaves system tools and AI tool hooks alone. No hosted account is required.

```bash
git clone https://github.com/ethansayhello/aistate-opensource.git
cd aistate-opensource
bash scripts/setup.sh
bash scripts/doctor.sh
bash scripts/build-macos.sh
```

For Mac only, add `--mac-only` to both setup and doctor to skip Node.js. Setup fetches locked dependencies. Full setup rebuilds `server/node_modules` with `npm ci`. Reruns preserve your settings. Use `bash scripts/build-macos.sh --build-only` to compile without launching.

1. Click the menu bar robot, open settings and choose Add AI Tool under tool connections.
2. Select an installed Codex, WorkBuddy or CodeBuddy instance. Confirm its configuration folder, enable hooks and follow the tool's trust prompts.
3. Start a small task in the tool. Check the running and completed states in the menu bar.

## Choose where to keep settings

Defaults are `http://127.0.0.1:8787` and ad hoc signing. Mac monitoring and the iPhone demo work without a relay. Each build setting comes from the first available source in this order: the matching environment variable, project `.env.local.json`, external `../aistate-local/development/.env.local.json`, then the default. Omit a key to inherit it. An explicit empty string keeps the field empty.

- **Project**. Setup creates a Git-ignored copy of the [blank template](../.env.local.example.json) unless an external file already exists. To override just one field, create a JSON file with only that key in the checkout.
- **External**. Start with `bash scripts/setup.sh --external`. Set `AISTATE_LOCAL_DIR` to an absolute path outside the repository to change the base directory. Existing project settings still take precedence.
- **Temporary override**. For a self-hosted relay at the HTTPS root, replace the example hostname below. Development builds default to the `/test` path.

```bash
export AISTATE_RELAY_HOST=relay.example.org
export AISTATE_ENV=production
bash scripts/build-macos.sh --build-only
python3 scripts/generate-apple-project.py
```

The host is visible in the app. Never enter passwords, tokens or keys. See [configuration](configuration.en.md) for signing and administration. Regenerate the project and rebuild after changing settings. Doctor reports sources and presence only.

## Verify on simulators

Run full setup, install ripgrep and install iOS and watchOS runtimes in Xcode. Create a dedicated compatible pair named `AIState QA iPhone` and `AIState QA Watch`. iOS 26.2 and watchOS 26.2 have been tested.

```bash
bash scripts/doctor.sh --simulators
python3 scripts/test-daily.py
cat "target/daily/$(cat target/daily/latest.txt)/report.md"
```

The suite starts an isolated relay and checks collection, sync, notifications and screenshots. No Apple team or APNs key is required. Simulated pushes do not prove physical delivery. To try only the phone demo, run `python3 scripts/generate-apple-project.py`, open the printed project in Xcode, run AIStatePhone on an iPhone simulator and choose demo mode.

If doctor reports FAIL, install the missing tool or correct your settings. After starting the [local relay](../README.en.md#self-hosting), check `/health`. A 404 at the root is expected.
