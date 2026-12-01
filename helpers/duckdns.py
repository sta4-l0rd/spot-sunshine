"""Safe DuckDNS HTTPS updater and DNS resolver helper.

Security guarantees:
- Token is read from a 0600 file in memory only.
- Token is NEVER placed in process argv, shell commands, logs, or exceptions.
- EC2 public IPv4 is ALWAYS sent explicitly in `ip=` so DuckDNS never records the laptop's IP.
"""

from __future__ import annotations

import ipaddress
import os
import socket
import stat
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Callable

DUCKDNS_UPDATE_URL = "https://www.duckdns.org/update"


class DuckDNSError(RuntimeError):
    """Raised when DuckDNS update, token loading, or verification fails."""


def redact_secret(text: str, secret: str) -> str:
    if secret:
        return text.replace(secret, "[REDACTED]")
    return text


def subdomain_from_hostname(hostname: str) -> str:
    host = hostname.strip().lower().rstrip(".")
    suffix = ".duckdns.org"
    if not host.endswith(suffix) or len(host) <= len(suffix):
        raise DuckDNSError(f"Invalid DuckDNS hostname: {hostname}")
    return host[: -len(suffix)]


def read_token_file(token_file: str | Path, *, enforce_permissions: bool = True) -> str:
    path = Path(token_file).expanduser()
    if not path.is_file():
        raise DuckDNSError(f"DuckDNS token file not found: {path}")
    if enforce_permissions:
        p_mode = stat.S_IMODE(path.parent.stat().st_mode)
        f_mode = stat.S_IMODE(path.stat().st_mode)
        if p_mode & 0o077:
            raise DuckDNSError(f"DuckDNS directory {path.parent} permissions too open ({oct(p_mode)}); require 0700")
        if f_mode & 0o077:
            raise DuckDNSError(f"DuckDNS token file {path} permissions too open ({oct(f_mode)}); require 0600")
    token = path.read_text(encoding="utf-8").strip()
    if not token:
        raise DuckDNSError(f"DuckDNS token file is empty: {path}")
    return token


def _http_get(url: str, timeout: float = 15.0) -> str:
    req = urllib.request.Request(url, method="GET", headers={"User-Agent": "cloud-gaming-cli/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read().decode("utf-8", errors="replace").strip()


def update_duckdns_ip(
    hostname: str,
    token: str,
    ec2_public_ipv4: str,
    *,
    http_get: Callable[[str], str] = _http_get,
) -> str:
    """Publish explicit EC2 public IPv4 to DuckDNS. Never omits `ip=`."""
    try:
        ip_obj = ipaddress.IPv4Address(ec2_public_ipv4)
    except ValueError as exc:
        raise DuckDNSError(f"Invalid EC2 IPv4 address for DuckDNS update: {ec2_public_ipv4}") from exc
    if ip_obj.is_private or ip_obj.is_loopback:
        raise DuckDNSError(f"Refusing to publish non-public IPv4 {ec2_public_ipv4} to DuckDNS")

    sub = subdomain_from_hostname(hostname)
    query = urllib.parse.urlencode(
        {
            "domains": sub,
            "token": token,
            "ip": str(ip_obj),
            "verbose": "true",
        }
    )
    url = f"{DUCKDNS_UPDATE_URL}?{query}"
    try:
        body = http_get(url)
    except Exception as exc:
        raise DuckDNSError(f"DuckDNS HTTPS update failed: {redact_secret(str(exc), token)}") from None

    lines = [ln.strip() for ln in body.splitlines() if ln.strip()]
    if not lines or lines[0] != "OK":
        safe_body = redact_secret(body, token)
        raise DuckDNSError(f"DuckDNS update rejected (response={safe_body!r})")
    return body


def clear_duckdns_record(
    hostname: str,
    token: str,
    *,
    http_get: Callable[[str], str] = _http_get,
) -> str:
    """Clear A and AAAA records on a dedicated DuckDNS hostname using clear=true."""
    sub = subdomain_from_hostname(hostname)
    query = urllib.parse.urlencode(
        {
            "domains": sub,
            "token": token,
            "clear": "true",
            "verbose": "true",
        }
    )
    url = f"{DUCKDNS_UPDATE_URL}?{query}"
    try:
        body = http_get(url)
    except Exception as exc:
        raise DuckDNSError(f"DuckDNS clear failed: {redact_secret(str(exc), token)}") from None

    lines = [ln.strip() for ln in body.splitlines() if ln.strip()]
    if not lines or lines[0] != "OK":
        safe_body = redact_secret(body, token)
        raise DuckDNSError(f"DuckDNS clear rejected (response={safe_body!r})")
    return body


def resolve_ipv4(hostname: str) -> list[str]:
    """Resolve IPv4 A records for hostname using system resolver."""
    infos = socket.getaddrinfo(hostname, None, family=socket.AF_INET, type=socket.SOCK_STREAM)
    return sorted({info[4][0] for info in infos})


def verify_dns_matches(
    hostname: str,
    expected_ipv4: str,
    *,
    timeout_seconds: int = 90,
    poll_interval: float = 3.0,
    resolver: Callable[[str], list[str]] = resolve_ipv4,
    sleep_fn: Callable[[float], None] = time.sleep,
) -> str:
    """Poll system resolver until hostname resolves exclusively to expected_ipv4 or timeout expires."""
    deadline = time.monotonic() + max(timeout_seconds, 1)
    last_seen: list[str] = []
    last_err = ""
    while True:
        try:
            addrs = resolver(hostname)
            last_seen = addrs
            if addrs == [expected_ipv4]:
                return expected_ipv4
        except OSError as exc:
            last_err = str(exc)
        if time.monotonic() >= deadline:
            break
        sleep_fn(poll_interval)
    raise DuckDNSError(
        f"DNS verification timed out for {hostname}: expected [{expected_ipv4}], observed {last_seen or last_err}"
    )


def main(argv: list[str]) -> int:
    if len(argv) < 4:
        print("usage: python3 -m helpers.duckdns <update|clear|resolve|verify> <hostname> <token_file_or_-> [ip] [timeout]", file=sys.stderr)
        return 2
    cmd, hostname, token_file = argv[1], argv[2], argv[3]
    try:
        if cmd == "resolve":
            addrs = resolve_ipv4(hostname)
            if not addrs:
                raise DuckDNSError(f"No IPv4 A record for {hostname}")
            print(addrs[0])
            return 0
        token = read_token_file(token_file)
        if cmd == "update":
            if len(argv) < 5:
                raise DuckDNSError("Missing EC2 IPv4 argument")
            ec2_ip = argv[4]
            timeout_s = int(argv[5]) if len(argv) > 5 else 90
            update_duckdns_ip(hostname, token, ec2_ip)
            verify_dns_matches(hostname, ec2_ip, timeout_seconds=timeout_s)
            print(ec2_ip)
            return 0
        if cmd == "clear":
            clear_duckdns_record(hostname, token)
            print("CLEARED")
            return 0
        if cmd == "verify":
            if len(argv) < 5:
                raise DuckDNSError("Missing expected IPv4 argument")
            timeout_s = int(argv[5]) if len(argv) > 5 else 90
            print(verify_dns_matches(hostname, argv[4], timeout_seconds=timeout_s))
            return 0
    except DuckDNSError as exc:
        print(f"DUCKDNS ERROR: {exc}", file=sys.stderr)
        return 1
    print(f"Unknown subcommand: {cmd}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))

