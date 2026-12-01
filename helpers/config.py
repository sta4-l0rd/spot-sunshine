"""Strict TOML configuration loader and validator for cloud-gaming."""

from __future__ import annotations

import ipaddress
import json
import os
import re
import subprocess
import sys
import tomllib
from pathlib import Path
from typing import Any

EXPECTED_SCHEMA_VERSION = 1
SUPPORTED_OS_RELEASES = ("24.04", "26.04")
ALLOWED_SSH_KEY_TYPES = (
    "ssh-ed25519",
    "ssh-rsa",
    "ecdsa-sha2-nistp256",
    "ecdsa-sha2-nistp384",
    "ecdsa-sha2-nistp521",
    "sk-ssh-ed25519@openssh.com",
    "sk-ecdsa-sha2-nistp256@openssh.com",
)
WG_KEY_RE = re.compile(r"^[A-Za-z0-9+/]{43}=$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
REGION_RE = re.compile(r"^[a-z]{2}-[a-z-]+-[0-9]+$")
IFACE_RE = re.compile(r"^[a-zA-Z0-9_-]{1,15}$")
RESOLUTION_RE = re.compile(r"^[1-9][0-9]{2,3}x[1-9][0-9]{2,3}$")
SUBDOMAIN_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$")

ALLOWED_KEYS: dict[str, set[str]] = {
    "aws": {"region", "profile", "availability_zone", "vpc_id", "subnet_id"},
    "instance": {
        "type",
        "market",
        "spot_request_type",
        "interruption_behavior",
        "os_release",
        "ami_parameter",
        "ami_lock_policy",
    },
    "storage": {
        "size_gib",
        "type",
        "encrypted",
        "volume_type_baseline_iops",
        "volume_type_baseline_throughput",
        "delete_on_termination",
    },
    "desktop": {"environment", "display_server", "resolution", "auto_login"},
    "gaming": {"steam_enabled", "sunshine_enabled"},
    "sunshine": {
        "bind_address",
        "upnp",
        "ipv4_only",
        "web_ui_port",
        "https_port",
        "http_port",
        "rtsp_port",
        "video_udp_port",
        "control_udp_port",
        "audio_udp_port",
        "microphone_enabled",
    },
    "wireguard": {
        "enabled",
        "interface",
        "port",
        "subnet",
        "server_address",
        "client_address",
        "client_allowed_ips",
        "persistent_keepalive",
        "mtu",
    },
    "duckdns": {
        "enabled",
        "hostname",
        "dedicated_hostname_confirmed",
        "token_file",
        "clear_on_pause",
        "clear_on_destroy",
        "dns_wait_seconds",
    },
    "ssh": {"enabled", "public_key_file", "listen_address"},
    "backup": {"manual_snapshots_enabled", "retain_on_destroy"},
    "provisioning": {
        "bundle_url",
        "bundle_sha256",
        "phase_timeout_seconds",
        "max_phase_retries",
    },
    "network": {
        "public_ingress_protocol",
        "public_ingress_port",
        "wireguard_source_ipv4",
        "ssh_vpn_only",
        "sunshine_vpn_only",
        "assign_public_ipv4",
        "assign_ipv6",
    },
    "cli": {"auto_connect_vpn", "operation_timeout_seconds"},
    "versions": {"lock_file", "allow_unlocked_deploy"},
}


class ConfigError(ValueError):
    """Raised when config.toml fails schema or security validation."""


def default_config_path() -> Path:
    """Return the default user config path or local repo config.toml if explicitly present."""
    env_path = os.environ.get("CLOUD_GAMING_CONFIG")
    if env_path:
        return Path(env_path).expanduser()
    xdg = Path(os.environ.get("XDG_CONFIG_HOME", "~/.config")).expanduser()
    return xdg / "gaming" / "config.toml"


def _expand(path_str: str) -> str:
    return str(Path(path_str).expanduser())


def _require_bool(val: Any, name: str) -> bool:
    if not isinstance(val, bool):
        raise ConfigError(f"{name} must be a boolean")
    return val


def _require_int(val: Any, name: str, minimum: int = 0, maximum: int = 65535) -> int:
    if isinstance(val, bool) or not isinstance(val, int):
        raise ConfigError(f"{name} must be an integer")
    if val < minimum or val > maximum:
        raise ConfigError(f"{name} must be between {minimum} and {maximum}")
    return val


def _require_str(val: Any, name: str, allow_empty: bool = False) -> str:
    if not isinstance(val, str):
        raise ConfigError(f"{name} must be a string")
    if not allow_empty and not val.strip():
        raise ConfigError(f"{name} must not be empty")
    return val.strip()


def validate_ssh_public_key_line(line: str) -> str:
    """Validate an OpenSSH public key line; never accept private key material."""
    stripped = line.strip()
    if not stripped or "PRIVATE KEY" in stripped:
        raise ConfigError("SSH public key file is empty or contains private key material")
    if "\n" in stripped or "\r" in stripped:
        raise ConfigError("SSH public key must be a single line")
    parts = stripped.split()
    if len(parts) < 2:
        raise ConfigError("SSH public key must have '<type> <base64> [comment]' format")
    key_type, key_b64 = parts[0], parts[1]
    if key_type not in ALLOWED_SSH_KEY_TYPES:
        raise ConfigError(f"Unsupported SSH public key type: {key_type}")
    if not re.fullmatch(r"[A-Za-z0-9+/=]+", key_b64):
        raise ConfigError("Invalid base64 characters in SSH public key")
    # Reject shell metacharacters even in optional comment fields.
    if any(ch in stripped for ch in ("`", "$", ";", "|", "&", ">", "<", "\\")):
        raise ConfigError("SSH public key line contains disallowed shell metacharacters")
    return stripped


def validate_ssh_public_key_file(path_str: str) -> str:
    """Read and validate ONLY the configured SSH public-key file."""
    path = Path(path_str).expanduser()
    if path.suffix != ".pub":
        raise ConfigError(f"ssh.public_key_file must point to a .pub file, got: {path}")
    if not path.is_file():
        raise ConfigError(f"SSH public key file not found: {path}")
    lines = [ln.strip() for ln in path.read_text(encoding="utf-8").splitlines() if ln.strip() and not ln.strip().startswith("#")]
    if len(lines) != 1:
        raise ConfigError(f"Expected exactly one public key line in {path}, found {len(lines)}")
    return validate_ssh_public_key_line(lines[0])


def validate_wireguard_public_key(key: str) -> str:
    """Validate a WireGuard base64 curve25519 public key."""
    cleaned = key.strip()
    if not WG_KEY_RE.fullmatch(cleaned):
        raise ConfigError("Invalid WireGuard public key format")
    return cleaned


def validate_bundle_url(url: str) -> str:
    """Require an immutable HTTPS release artifact URL (reject moving branches or /latest)."""
    lowered = url.lower()
    if not lowered.startswith("https://"):
        raise ConfigError("provisioning.bundle_url must use https://")
    if "<" in url or ">" in url:
        raise ConfigError("provisioning.bundle_url still contains placeholder characters")
    forbidden_markers = ("/latest", "/refs/heads/", "/archive/main", "/archive/master")
    if any(marker in lowered for marker in forbidden_markers):
        raise ConfigError(
            f"provisioning.bundle_url must point to a pinned immutable release asset, not a moving URL: {url}"
        )
    return url


def expected_ami_parameter(os_release: str) -> str:
    """Return Canonical's public SSM parameter path for the given Ubuntu release."""
    if os_release not in SUPPORTED_OS_RELEASES:
        raise ConfigError(f"Unsupported os_release: {os_release}")
    return f"/aws/service/canonical/ubuntu/server/{os_release}/stable/current/amd64/hvm/ebs-gp3/ami-id"


def validate_config(raw: dict[str, Any], *, strict_placeholders: bool = True) -> dict[str, Any]:
    """Validate parsed TOML dict and return normalized configuration."""
    if not isinstance(raw, dict):
        raise ConfigError("Config root must be a TOML table")

    unknown_top = set(raw.keys()) - (set(ALLOWED_KEYS.keys()) | {"schema_version"})
    if unknown_top:
        raise ConfigError(f"Unknown top-level config keys/sections: {sorted(unknown_top)}")

    schema_version = _require_int(raw.get("schema_version"), "schema_version", 1, 100)
    if schema_version != EXPECTED_SCHEMA_VERSION:
        raise ConfigError(f"Unsupported schema_version {schema_version}; expected {EXPECTED_SCHEMA_VERSION}")

    for section, allowed in ALLOWED_KEYS.items():
        if section not in raw or not isinstance(raw[section], dict):
            raise ConfigError(f"Missing required config section [{section}]")
        extra = set(raw[section].keys()) - allowed
        if extra:
            raise ConfigError(f"Unknown config keys in [{section}]: {sorted(extra)}")

    cfg: dict[str, Any] = json.loads(json.dumps(raw))  # deep copy plain JSON types

    # [aws]
    aws = cfg["aws"]
    region = _require_str(aws.get("region"), "aws.region")
    if strict_placeholders and ("<" in region or not REGION_RE.fullmatch(region)):
        raise ConfigError(f"Invalid aws.region: {region}")
    aws["region"] = region
    aws["profile"] = _require_str(aws.get("profile", ""), "aws.profile", allow_empty=True)
    az = _require_str(aws.get("availability_zone", ""), "aws.availability_zone", allow_empty=True)
    if strict_placeholders and "<" in az:
        az = ""  # allow auto-select on first create only when explicitly unset, never placeholder text
        raise ConfigError("aws.availability_zone contains placeholder text; set an AZ or empty string ''")
    if az and not az.startswith(region):
        raise ConfigError(f"aws.availability_zone ({az}) does not belong to aws.region ({region})")
    aws["availability_zone"] = az
    aws["vpc_id"] = _require_str(aws.get("vpc_id", ""), "aws.vpc_id", allow_empty=True)
    aws["subnet_id"] = _require_str(aws.get("subnet_id", ""), "aws.subnet_id", allow_empty=True)

    # [instance]
    inst = cfg["instance"]
    if inst.get("type") != "g4dn.xlarge":
        raise ConfigError("instance.type must be 'g4dn.xlarge' for this single-GPU Spot design")
    if inst.get("market") != "spot":
        raise ConfigError("instance.market must be 'spot'")
    if inst.get("spot_request_type") != "persistent":
        raise ConfigError("instance.spot_request_type must be 'persistent'")
    if inst.get("interruption_behavior") != "stop":
        raise ConfigError("instance.interruption_behavior must be 'stop'")
    os_release = _require_str(inst.get("os_release"), "instance.os_release")
    expected_param = expected_ami_parameter(os_release)
    if inst.get("ami_parameter") != expected_param:
        raise ConfigError(
            f"instance.ami_parameter ({inst.get('ami_parameter')}) inconsistent with os_release {os_release}; "
            f"expected {expected_param}"
        )
    if inst.get("ami_lock_policy") != "locked":
        raise ConfigError("instance.ami_lock_policy must be 'locked'")

    # [storage]
    st = cfg["storage"]
    _require_int(st.get("size_gib"), "storage.size_gib", 30, 16384)
    if st.get("type") != "gp3":
        raise ConfigError("storage.type must be 'gp3'")
    if _require_bool(st.get("encrypted"), "storage.encrypted") is not True:
        raise ConfigError("storage.encrypted must be true")
    if _require_int(st.get("volume_type_baseline_iops"), "storage.volume_type_baseline_iops", 3000, 3000) != 3000:
        raise ConfigError("storage.volume_type_baseline_iops must stay at baseline 3000")
    if _require_int(st.get("volume_type_baseline_throughput"), "storage.volume_type_baseline_throughput", 125, 125) != 125:
        raise ConfigError("storage.volume_type_baseline_throughput must stay at baseline 125")
    if _require_bool(st.get("delete_on_termination"), "storage.delete_on_termination") is not False:
        raise ConfigError("storage.delete_on_termination must be false for short-break preservation")

    # [desktop]
    desk = cfg["desktop"]
    if desk.get("environment") != "xfce":
        raise ConfigError("desktop.environment must be 'xfce'")
    if desk.get("display_server") != "xorg":
        raise ConfigError("desktop.display_server must be 'xorg'")
    res = _require_str(desk.get("resolution"), "desktop.resolution")
    if not RESOLUTION_RE.fullmatch(res):
        raise ConfigError(f"Invalid desktop.resolution: {res}")
    _require_bool(desk.get("auto_login"), "desktop.auto_login")

    # [gaming]
    _require_bool(cfg["gaming"].get("steam_enabled"), "gaming.steam_enabled")
    _require_bool(cfg["gaming"].get("sunshine_enabled"), "gaming.sunshine_enabled")

    # [wireguard]
    wg = cfg["wireguard"]
    if _require_bool(wg.get("enabled"), "wireguard.enabled") is not True:
        raise ConfigError("wireguard.enabled must be true")
    iface = _require_str(wg.get("interface"), "wireguard.interface")
    if not IFACE_RE.fullmatch(iface):
        raise ConfigError(f"Invalid wireguard.interface: {iface}")
    wg_port = _require_int(wg.get("port"), "wireguard.port", 51820, 51820)
    try:
        wg_net = ipaddress.IPv4Network(_require_str(wg.get("subnet"), "wireguard.subnet"), strict=True)
        srv_iface = ipaddress.IPv4Interface(_require_str(wg.get("server_address"), "wireguard.server_address"))
        cli_iface = ipaddress.IPv4Interface(_require_str(wg.get("client_address"), "wireguard.client_address"))
        cli_allowed = ipaddress.IPv4Network(_require_str(wg.get("client_allowed_ips"), "wireguard.client_allowed_ips"), strict=True)
    except ValueError as exc:
        raise ConfigError(f"Invalid wireguard IP/CIDR configuration: {exc}") from exc

    if srv_iface.ip not in wg_net or cli_iface.ip not in wg_net:
        raise ConfigError("WireGuard server_address and client_address must belong to wireguard.subnet")
    if srv_iface.ip == cli_iface.ip:
        raise ConfigError("WireGuard server_address and client_address cannot be identical")
    if cli_allowed == ipaddress.IPv4Network("0.0.0.0/0"):
        raise ConfigError("wireguard.client_allowed_ips must use split tunneling, never 0.0.0.0/0")
    if srv_iface.ip not in cli_allowed:
        raise ConfigError("wireguard.client_allowed_ips must route to the WireGuard server IP")
    _require_int(wg.get("persistent_keepalive"), "wireguard.persistent_keepalive", 0, 300)
    _require_int(wg.get("mtu"), "wireguard.mtu", 1280, 1500)

    # [network]
    net = cfg["network"]
    if net.get("public_ingress_protocol") != "udp":
        raise ConfigError("network.public_ingress_protocol is fixed to 'udp'")
    if _require_int(net.get("public_ingress_port"), "network.public_ingress_port", 51820, 51820) != wg_port:
        raise ConfigError("network.public_ingress_port is fixed to 51820")
    try:
        src_cidr = ipaddress.IPv4Network(_require_str(net.get("wireguard_source_ipv4"), "network.wireguard_source_ipv4"), strict=True)
    except ValueError as exc:
        raise ConfigError(f"Invalid network.wireguard_source_ipv4: {exc}") from exc
    net["wireguard_source_ipv4"] = str(src_cidr)
    if _require_bool(net.get("ssh_vpn_only"), "network.ssh_vpn_only") is not True:
        raise ConfigError("network.ssh_vpn_only must be true")
    if _require_bool(net.get("sunshine_vpn_only"), "network.sunshine_vpn_only") is not True:
        raise ConfigError("network.sunshine_vpn_only must be true")
    if _require_bool(net.get("assign_public_ipv4"), "network.assign_public_ipv4") is not True:
        raise ConfigError("network.assign_public_ipv4 must be true")
    if _require_bool(net.get("assign_ipv6"), "network.assign_ipv6") is not False:
        raise ConfigError("network.assign_ipv6 must be false")

    # [sunshine]
    sun = cfg["sunshine"]
    if _require_str(sun.get("bind_address"), "sunshine.bind_address") != str(srv_iface.ip):
        raise ConfigError(f"sunshine.bind_address must equal WireGuard server IP ({srv_iface.ip})")
    if _require_bool(sun.get("upnp"), "sunshine.upnp") is not False:
        raise ConfigError("sunshine.upnp must be false")
    if _require_bool(sun.get("ipv4_only"), "sunshine.ipv4_only") is not True:
        raise ConfigError("sunshine.ipv4_only must be true")
    for port_key in ("web_ui_port", "https_port", "http_port", "rtsp_port", "video_udp_port", "control_udp_port", "audio_udp_port"):
        _require_int(sun.get(port_key), f"sunshine.{port_key}", 1024, 65535)
    _require_bool(sun.get("microphone_enabled"), "sunshine.microphone_enabled")

    # [duckdns]
    duck = cfg["duckdns"]
    duck_enabled = _require_bool(duck.get("enabled"), "duckdns.enabled")
    host = _require_str(duck.get("hostname"), "duckdns.hostname")
    if duck_enabled:
        if strict_placeholders and ("<" in host or not host.endswith(".duckdns.org")):
            raise ConfigError(f"Invalid duckdns.hostname: {host}")
        sub = host[: -len(".duckdns.org")]
        if strict_placeholders and not SUBDOMAIN_RE.fullmatch(sub):
            raise ConfigError(f"Invalid DuckDNS subdomain: {sub}")
    _require_bool(duck.get("dedicated_hostname_confirmed"), "duckdns.dedicated_hostname_confirmed")
    _require_bool(duck.get("clear_on_pause"), "duckdns.clear_on_pause")
    _require_bool(duck.get("clear_on_destroy"), "duckdns.clear_on_destroy")
    _require_int(duck.get("dns_wait_seconds"), "duckdns.dns_wait_seconds", 5, 600)
    duck["token_file"] = _expand(_require_str(duck.get("token_file"), "duckdns.token_file"))

    # [ssh]
    ssh = cfg["ssh"]
    ssh_enabled = _require_bool(ssh.get("enabled"), "ssh.enabled")
    if _require_str(ssh.get("listen_address"), "ssh.listen_address") != str(srv_iface.ip):
        raise ConfigError(f"ssh.listen_address must equal WireGuard server IP ({srv_iface.ip})")
    ssh["public_key_file"] = _expand(_require_str(ssh.get("public_key_file"), "ssh.public_key_file", allow_empty=not ssh_enabled))

    # [backup]
    _require_bool(cfg["backup"].get("manual_snapshots_enabled"), "backup.manual_snapshots_enabled")
    _require_bool(cfg["backup"].get("retain_on_destroy"), "backup.retain_on_destroy")

    # [provisioning]
    prov = cfg["provisioning"]
    bundle_url = _require_str(prov.get("bundle_url"), "provisioning.bundle_url")
    bundle_sha = _require_str(prov.get("bundle_sha256"), "provisioning.bundle_sha256").lower()
    if strict_placeholders:
        validate_bundle_url(bundle_url)
        if not SHA256_RE.fullmatch(bundle_sha):
            raise ConfigError("provisioning.bundle_sha256 must be a 64-character lowercase hex digest")
    prov["bundle_sha256"] = bundle_sha
    _require_int(prov.get("phase_timeout_seconds"), "provisioning.phase_timeout_seconds", 60, 14400)
    _require_int(prov.get("max_phase_retries"), "provisioning.max_phase_retries", 1, 10)

    # [cli]
    _require_bool(cfg["cli"].get("auto_connect_vpn"), "cli.auto_connect_vpn")
    _require_int(cfg["cli"].get("operation_timeout_seconds"), "cli.operation_timeout_seconds", 60, 7200)

    # [versions]
    ver = cfg["versions"]
    ver["lock_file"] = _expand(_require_str(ver.get("lock_file"), "versions.lock_file"))
    if _require_bool(ver.get("allow_unlocked_deploy"), "versions.allow_unlocked_deploy") is not False:
        raise ConfigError("versions.allow_unlocked_deploy must be false for reproducible builds")

    return cfg


def load_config(path: str | Path | None = None, *, strict_placeholders: bool = True) -> dict[str, Any]:
    """Load and validate config.toml."""
    cfg_path = Path(path).expanduser() if path else default_config_path()
    if not cfg_path.is_file():
        raise ConfigError(f"Config file not found: {cfg_path}")
    with cfg_path.open("rb") as fh:
        raw = tomllib.load(fh)
    return validate_config(raw, strict_placeholders=strict_placeholders)


def check_local_route_conflict(wg_subnet: str, routes_text: str | None = None) -> list[str]:
    """Return any overlapping local routes that conflict with the WireGuard subnet."""
    target = ipaddress.IPv4Network(wg_subnet, strict=True)
    if routes_text is None:
        proc = subprocess.run(["ip", "-4", "route", "show"], capture_output=True, text=True, check=False)
        routes_text = proc.stdout
    conflicts: list[str] = []
    for line in routes_text.splitlines():
        tokens = line.split()
        if not tokens:
            continue
        dest = tokens[0]
        if dest == "default":
            continue
        # Ignore an existing wg0 route for the exact same subnet if already connected
        if "dev wg0" in line:
            continue
        try:
            net = ipaddress.IPv4Network(dest if "/" in dest else f"{dest}/32", strict=False)
        except ValueError:
            continue
        if net.overlaps(target):
            conflicts.append(line.strip())
    return conflicts


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print("usage: python3 -m helpers.config <validate|dump|check-ssh-pub|check-routes> [args...]", file=sys.stderr)
        return 2
    cmd = argv[1]
    cfg_path = argv[2] if len(argv) > 2 else None
    try:
        if cmd == "validate":
            cfg = load_config(cfg_path, strict_placeholders=True)
            if cfg["ssh"]["enabled"]:
                validate_ssh_public_key_file(cfg["ssh"]["public_key_file"])
            print("OK")
            return 0
        if cmd == "dump":
            cfg = load_config(cfg_path, strict_placeholders=True)
            print(json.dumps(cfg))
            return 0
        if cmd == "check-ssh-pub":
            cfg = load_config(cfg_path, strict_placeholders=True)
            print(validate_ssh_public_key_file(cfg["ssh"]["public_key_file"]))
            return 0
        if cmd == "check-routes":
            cfg = load_config(cfg_path, strict_placeholders=True)
            conflicts = check_local_route_conflict(cfg["wireguard"]["subnet"])
            if conflicts:
                print("\n".join(conflicts), file=sys.stderr)
                return 1
            print("OK")
            return 0
    except ConfigError as exc:
        print(f"CONFIG ERROR: {exc}", file=sys.stderr)
        return 1
    print(f"Unknown subcommand: {cmd}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))

