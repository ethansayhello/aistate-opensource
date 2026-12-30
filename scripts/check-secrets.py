"""Check source files for common credential leaks. Never print matched values."""

import argparse
import re
import subprocess
import sys
from pathlib import Path

PRIVATE_PATH = re.compile(
    r"(?:^|/)(?:\.env(?:\..*)?|id_(?:rsa|ed25519)|activation|admin-activation\.txt|"
    r"relay\.json|credentials\.json|\.npmrc|\.netrc|.*\.(?:pem|p8|key|p12|pfx|cer|"
    r"mobileprovision|provisionprofile|jks|keystore|kdbx|admin|feedback|usage|sqlite3?))$",
    re.I,
)
RULES = {
    "embedded username": rb"""\busername["']?\s*[:=]\s*["'][a-zA-Z0-9_.@-]+["']""",
    "embedded deployment setting": rb"""\b(?:AISTATE_(?:RELAY_HOST|SSH_USER|APPLE_TEAM|CERT_DOMAIN)|APNS_(?:KEY_ID|TEAM_ID))["']?\s*[:=]\s*["']?(?![\w.-]*example\.(?:org|com|net)\b|192\.0\.2\.)[a-z0-9][a-z0-9_.-]{2,}""",
    "private key": rb"-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----",
    "access token": rb"\b(?:AKIA[A-Z0-9]{16}|gh[pousr]_[\w]{30,}|github_pat_[\w]{30,}|sk-[\w-]{24,}|xox[baprs]-[\w-]{20,})",
    "URL credentials": rb"\w+://[^\s/@:]+:[^\s/@]+@",
    "literal credential": rb"""\b(?:password|passwd|secret|api[_-]?key|access[_-]?token|client[_-]?secret|private[_-]?key)\b["']?\s*[:=]\s*["'][^"'\r\n]{6,}["']""",
    "password derivation literal": rb"""\b(?:derive|scrypt|scryptSync)\(\s*["'][^"']+["']""",
    "environment credential": rb"^\s*(?:export\s+)?[\w]*?(?:password|secret|api_key|token)\s*=\s*[a-z0-9_+./=-]{10,}\s*$",
    "personal home": rb"/(?:Users|home)/(?!(?:a|u|x|demo|user|example|runner)/)[\w.-]+/",
}
PATTERNS = {key: re.compile(pattern, re.I) for key, pattern in RULES.items()}


def git(*args):
    return subprocess.check_output(["git", *args])


def sources(history):
    if history:
        for entry in git("rev-list", "--objects", "--all").splitlines():
            oid, _, path = entry.partition(b" ")
            kind = git("cat-file", "-t", oid).strip()
            if kind in (b"blob", b"commit"):
                yield path.decode(errors="replace"), oid[:10].decode(), git("cat-file", "-p", oid)
    else:
        for raw in git("ls-files", "-co", "--exclude-standard", "-z").split(b"\0"):
            if not raw:
                continue
            path = Path(raw.decode())
            if path.is_symlink():
                raise SystemExit(f"Review symlink separately: {path}")
            if path.is_file():
                yield str(path), "", path.read_bytes()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--history", action="store_true", help="Check reachable Git objects")
    args = parser.parse_args()
    count = findings = 0
    for path, oid, data in sources(args.history):
        count += 1
        if PRIVATE_PATH.search(path) and Path(path).name != ".env.example":
            print(oid, path, "sensitive filename")
            findings += 1
        if b"\0" in data:
            continue
        for number, line in enumerate(data.splitlines(), 1):
            for name, pattern in PATTERNS.items():
                if pattern.search(line):
                    print(oid, f"{path}:{number}", name)
                    findings += 1
    print(f"Checked {count} entries, {findings} findings")
    return int(findings > 0)


if __name__ == "__main__":
    sys.exit(main())
