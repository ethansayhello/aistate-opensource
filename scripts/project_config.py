"""Load allowlisted build settings. Never evaluate shell files or print values in diagnostics."""

import json
import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LOCAL = Path(os.environ.get("AISTATE_LOCAL_DIR", ROOT.parent / "aistate-local")).expanduser()
if not LOCAL.is_absolute() or LOCAL.resolve().is_relative_to(ROOT):
    raise SystemExit("AISTATE_LOCAL_DIR must be an absolute path outside the checkout")
CONFIGS = (ROOT / ".env.local.json", LOCAL / "development/.env.local.json")
SIGNING = (ROOT / ".env.macos-signing", LOCAL / "signing/.env.macos-signing")
TEMPLATE_KEYS = ("AISTATE_RELAY_HOST", "AISTATE_APPLE_TEAM", "AISTATE_NOTARY_PROFILE")
KEYS = TEMPLATE_KEYS + ("AISTATE_DOWNLOAD_HOST", "AISTATE_MAC_ENV")


def unique_settings(pairs):
    config = dict(pairs)
    if len(config) != len(pairs):
        raise SystemExit("Duplicate key in configuration")
    return config


def check_template(data):
    try:
        if json.loads(data, object_pairs_hook=unique_settings) == dict.fromkeys(TEMPLATE_KEYS, ""):
            return
    except ValueError:
        pass
    raise SystemExit("The public configuration template must contain only the three empty settings")


def read(path):
    if path.is_symlink():
        raise SystemExit(f"Refusing symbolic link for {path.name}")
    try:
        return path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return None
    except (OSError, UnicodeError):
        raise SystemExit(f"Cannot read {path.name}") from None


def validate(key, value):
    if not isinstance(value, str) or any(ord(c) < 32 for c in value):
        raise SystemExit(f"Invalid {key}")
    if key in ("AISTATE_RELAY_HOST", "AISTATE_DOWNLOAD_HOST") and value:
        if len(value) > 253 or any(
            not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", label)
            for label in value.split(".")
        ):
            raise SystemExit(f"Invalid host in {key}")
    if key == "AISTATE_MAC_ENV" and value not in ("", "test", "production"):
        raise SystemExit("AISTATE_MAC_ENV must be test or production")
    if key == "AISTATE_APPLE_TEAM" and value and not re.fullmatch("[A-Z0-9]{10}", value):
        raise SystemExit("Expected a ten-character Apple team ID")
    return value


def settings(path):
    raw = read(path)
    if raw is None:
        return {}
    try:
        config = json.loads(raw, object_pairs_hook=unique_settings)
    except ValueError:
        raise SystemExit("Invalid JSON in .env.local.json") from None
    if not isinstance(config, dict) or config.keys() - set(KEYS):
        raise SystemExit("Invalid or unknown setting in .env.local.json")
    return {key: validate(key, value) for key, value in config.items()}


def resolve(variable):
    signing = variable == "AISTATE_SIGN_IDENTITY"
    if not signing and variable not in KEYS:
        raise SystemExit("Unknown setting")
    if variable in os.environ and (not signing or os.environ[variable]):
        return validate(variable, os.environ[variable]), "environment"
    for name, path in zip(("project", "external"), SIGNING if signing else CONFIGS):
        if signing:
            raw = read(path)
            if raw is not None:
                if not re.fullmatch(r"[0-9A-Fa-f]{40}", raw.strip()):
                    raise SystemExit("Invalid certificate fingerprint in .env.macos-signing")
                return raw.strip(), name
        else:
            config = settings(path)
            if variable in config:
                return config[variable], name
    return "", "default"


def setting(variable):
    return resolve(variable)[0]


def relay_host():
    return setting("AISTATE_RELAY_HOST")


def initialize(external):
    target = CONFIGS[int(external)]
    if any(path.exists() for path in CONFIGS) and not external:
        print("Keeping existing configuration")
        return
    data = (ROOT / ".env.local.example.json").read_bytes()
    check_template(data)
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        with target.open("xb") as stream:
            stream.write(data)
    except FileExistsError:
        print("Keeping existing configuration")
    else:
        print("Created external configuration" if external else "Created project .env.local.json")


if __name__ == "__main__":
    option = sys.argv[1] if len(sys.argv) > 1 else "AISTATE_RELAY_HOST"
    if option in ("--init", "--init-external"):
        os.umask(0o077)
        initialize(option == "--init-external")
    elif option == "--check":
        for key in (*KEYS, "AISTATE_SIGN_IDENTITY"):
            value, source = resolve(key)
            print(f"{key}: {source} ({'set' if value else 'empty'})")
    else:
        print(setting(option))
