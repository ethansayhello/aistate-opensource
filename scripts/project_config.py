"""Read allowlisted settings without executing a local shell configuration."""

import json
import os
import re
import sys
from pathlib import Path

CONFIG = Path(__file__).resolve().parent.parent / ".env.local.json"
KEYS = {
    "AISTATE_RELAY_HOST", "AISTATE_APPLE_TEAM",
    "AISTATE_NOTARY_PROFILE",
}


def setting(variable):
    if variable not in KEYS:
        raise SystemExit("Unknown setting")
    value = os.environ.get(variable)
    if value is None:
        try:
            config = json.loads(CONFIG.read_text(encoding="utf-8"))
        except FileNotFoundError:
            config = {}
        except (OSError, ValueError):
            raise SystemExit("Cannot read .env.local.json") from None
        if not isinstance(config, dict) or config.keys() - KEYS:
            raise SystemExit("Invalid or unknown setting in .env.local.json")
        value = config.get(variable, "")
    if not isinstance(value, str) or any(ord(c) < 32 for c in value):
        raise SystemExit(f"Invalid {variable}")
    if variable == "AISTATE_RELAY_HOST" and value:
        if len(value) > 253 or any(
            not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", label)
            for label in value.split(".")
        ):
            raise SystemExit(f"Invalid host in {variable}")
    return value


def relay_host():
    return setting("AISTATE_RELAY_HOST")


if __name__ == "__main__":
    print(setting(sys.argv[1]) if len(sys.argv) > 1 else relay_host())
