"""Check source files for common credential leaks. Never print matched values."""

import argparse
import ipaddress
import re
import subprocess
import sys
from pathlib import Path

from project_config import LOCAL, check_template

PRIVATE_PATH = re.compile(
    r"(?:^|/)(?:(?:aistate-local|cer|key|secrets|private|target|assets/app-store|\.toolchain)/.*|\.env(?:\..*)?|id_(?:rsa|ed25519)|private-values|password|activation|(?:legacy-)?admin-activation\.txt|"
    r"relay\.json|credentials\.json|\.npmrc|\.netrc|.*\.(?:pem|p8|key|p12|pfx|cer|certSigningRequest|"
    r"mobileprovision|provisionprofile|jks|keystore|kdbx|admin|feedback|usage|sqlite3?|db|env|keychain-db|xcarchive|ipa|dmg|zip|log))$",
    re.I,
)
IPV4 = re.compile(rb"(?<![\w.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![\w.])")
EXAMPLE_NETS = tuple(ipaddress.ip_network(net) for net in (
    "192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24",
))


def has_deployment_ip(line):
    for literal in IPV4.findall(line):
        try:
            ip = ipaddress.IPv4Address(literal.decode())
        except ipaddress.AddressValueError:
            continue
        if not (ip.is_loopback or ip.is_unspecified or any(ip in net for net in EXAMPLE_NETS)):
            return True
    return False


RULES = {
    "embedded username": rb"""\busername["']?\s*[:=]\s*["'][a-zA-Z0-9_.@-]+["']""",
    "embedded deployment setting": rb"""\b(?:AISTATE_(?:RELAY_HOST|DOWNLOAD_HOST|SSH_USER|APPLE_TEAM|CERT_DOMAIN)|APNS_(?:KEY_ID|TEAM_ID))["']?\s*[:=]\s*["']?(?![\w.-]*example\.(?:org|com|net)\b|192\.0\.2\.)[a-z0-9][a-z0-9_.-]{2,}""",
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


def index_sources():
    # Read the index, even when a staged secret has since been edited out on disk.
    for row in git("ls-files", "--stage", "-z").split(b"\0"):
        if not row:
            continue
        info, path = row.split(b"\t", 1)
        mode, oid, stage = info.split()
        if stage != b"0" or mode not in (b"100644", b"100755"):
            raise SystemExit("Review unresolved files, submodules and symlinks separately")
        yield path.decode(), "", git("cat-file", "blob", oid)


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
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--staged", action="store_true", help="Check the exact Git index")
    mode.add_argument("--history", action="store_true", help="Check reachable Git objects")
    args = parser.parse_args()
    # Keep checking older per-clone lists during migration.
    local_file = Path(git("rev-parse", "--git-path", "info/private-values").decode().strip())
    blocked = set()
    for source in (LOCAL / "development/private-values", local_file):
        try:
            values = source.read_bytes()
        except FileNotFoundError:
            continue
        blocked.update(v.strip().lower() for v in values.splitlines() if v.strip())
    count = findings = 0
    entries = index_sources() if args.staged else sources(args.history)
    for path, oid, data in entries:
        count += 1
        if path == ".env.local.example.json":
            check_template(data)
        elif PRIVATE_PATH.search(path) and path != ".env.example":
            print(oid, path, "sensitive filename")
            findings += 1
        if blocked:
            content = data.lower()
            if any(v in content or v in path.lower().encode() for v in blocked):
                print(oid, "private local value detected")
                findings += 1
                continue
        if b"\0" in data:
            continue
        for number, line in enumerate(data.splitlines(), 1):
            if has_deployment_ip(line):
                print(oid, f"{path}:{number}", "deployment IP")
                findings += 1
            for name, pattern in PATTERNS.items():
                if pattern.search(line):
                    print(oid, f"{path}:{number}", name)
                    findings += 1
    print(f"Checked {count} entries, {findings} findings")
    return int(findings > 0)


if __name__ == "__main__":
    sys.exit(main())
