# AIState project instructions

[简体中文](AGENTS.md) · [English README](README.en.md)

After changing Mac client code, UI, resources or bundled components, run `bash scripts/build-macos.sh`. A successful build quits running AIState instances across installation paths for this user and launches the updated version. Verify the client and background collector restarted. For CI or a headless session, run `bash scripts/build-macos.sh --build-only`.

## Default testing

- For feature changes run `python3 scripts/test-daily.py` on isolated paired iPhone and Apple Watch simulators. Follow `target/daily/latest.txt` to the report. Review notification state and both sets of screenshots. Preserve failure logs and investigate failures. Keep native simulator coverage even when testing hardware or the encrypted debug link.
- Keep daily tests off the production relay and preserve hardware pairings. Avoid routine phone unlock requests. Mac changes still require the build and collection checks above.
- Before important releases or when explicitly requested, test real tasks and APNs on physical devices. Check background and Lock Screen behavior, alerts with the watch worn and locked, Smart Stack and sync latency. Simulated notifications do not establish APNs delivery.

## Server environments

Server updates target staging by default. Deploy to production only when explicitly requested. Never copy staging data, pairings or admin credentials to production.

Development builds use staging. Daily tests use an isolated local relay. Release builds use production configuration and must exclude simulator pairing files and test keys.

## Public development

- Develop reusable features and fixes here. Maintain public-safe code, tests, examples and bilingual documentation. Keep site code, store submission sources and deployment-specific operations separate.
- Configure endpoints, team and account identifiers outside source. Only use allowlisted client settings. Keep passwords, private keys, tokens and production data out of Git and client bundles. Use synthetic fixtures and reserved addresses.
- Review the staged diff and run `python3 scripts/check-secrets.py --staged` before committing. Run `python3 scripts/check-secrets.py --history` before pushing. Inspect binaries, screenshots, authors and messages manually.
