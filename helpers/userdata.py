"""Render minimal EC2 cloud-init user-data and strictly enforce the 16 KiB raw byte limit."""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path
from typing import Any

MAX_RAW_USERDATA_BYTES = 16384

FORBIDDEN_SECRET_PATTERNS = (
    re.compile(r"BEGIN (?:OPENSSH|RSA|EC|DSA) PRIVATE KEY"),
    re.compile(r"AKIA[0-9A-Z]{16}"),
    re.compile(r"PrivateKey\s*="),
    re.compile(r"duckdns-token", re.IGNORECASE),
)


class UserDataError(ValueError):
    """Raised when user-data exceeds 16 KiB raw or contains secret material."""


def default_template_path() -> Path:
    return Path(__file__).resolve().parent.parent / "cloud-init" / "user-data.yaml.tftpl"


def render_userdata(
    cfg: dict[str, Any],
    lock: dict[str, Any],
    project_id: str,
    template_path: str | Path | None = None,
) -> str:
    """Render minimal cloud-init YAML from config + version lock without secrets."""
    tpl_file = Path(template_path) if template_path else default_template_path()
    tpl = tpl_file.read_text(encoding="utf-8")

    # Compact JSON of pinned non-secret runtime settings written to /etc/cloud-gaming/bootstrap.json.
    bootstrap_cfg = {
        "project_id": project_id,
        "os_release": lock["aws"]["os_release"],
        "bundle_url": lock["provisioning"]["bundle_url"],
        "bundle_sha256": lock["provisioning"]["bundle_sha256"],
        "bundle_version": lock["provisioning"]["bundle_version"],
        "nvidia_driver_name": lock["packages"]["nvidia_driver_name"],
        "nvidia_driver_version": lock["packages"]["nvidia_driver_version"],
        "sunshine_version": lock["packages"]["sunshine_version"],
        "sunshine_url": lock["packages"]["sunshine_url"],
        "sunshine_sha256": lock["packages"]["sunshine_sha256"],
        "wg_port": cfg["wireguard"]["port"],
        "wg_server_cidr": cfg["wireguard"]["server_address"],
        "wg_client_ip": cfg["wireguard"]["client_address"],
        "wg_mtu": cfg["wireguard"]["mtu"],
        "sunshine_bind_address": cfg["sunshine"]["bind_address"],
        "sunshine_ports": {
            "web_ui": cfg["sunshine"]["web_ui_port"],
            "https": cfg["sunshine"]["https_port"],
            "http": cfg["sunshine"]["http_port"],
            "rtsp": cfg["sunshine"]["rtsp_port"],
            "video_udp": cfg["sunshine"]["video_udp_port"],
            "control_udp": cfg["sunshine"]["control_udp_port"],
            "audio_udp": cfg["sunshine"]["audio_udp_port"],
            "microphone_enabled": cfg["sunshine"]["microphone_enabled"],
        },
        "desktop_resolution": cfg["desktop"]["resolution"],
        "auto_login": cfg["desktop"]["auto_login"],
        "steam_enabled": cfg["gaming"]["steam_enabled"],
        "sunshine_enabled": cfg["gaming"]["sunshine_enabled"],
        "ssh_enabled": cfg["ssh"]["enabled"],
        "ssh_listen_address": cfg["ssh"]["listen_address"],
        "max_phase_retries": cfg["provisioning"]["max_phase_retries"],
    }

    substitutions = {
        "${BUNDLE_URL}": lock["provisioning"]["bundle_url"],
        "${BUNDLE_SHA256}": lock["provisioning"]["bundle_sha256"],
        "${OS_RELEASE}": lock["aws"]["os_release"],
        "${BOOTSTRAP_JSON}": json.dumps(bootstrap_cfg, separators=(",", ":"), sort_keys=True),
    }
    rendered = tpl
    for placeholder, val in substitutions.items():
        rendered = rendered.replace(placeholder, val)

    for pattern in FORBIDDEN_SECRET_PATTERNS:
        if pattern.search(rendered):
            raise UserDataError(f"Rendered user-data matched forbidden secret pattern: {pattern.pattern}")

    raw_bytes = len(rendered.encode("utf-8"))
    if raw_bytes > MAX_RAW_USERDATA_BYTES:
        raise UserDataError(
            f"Rendered EC2 user-data is {raw_bytes} bytes raw, exceeding AWS limit of {MAX_RAW_USERDATA_BYTES} bytes"
        )
    return rendered


def main(argv: list[str]) -> int:
    from helpers.config import load_config
    from helpers.lockfile import load_lockfile
    from helpers.state import load_state

    if len(argv) < 2:
        print("usage: python3 -m helpers.userdata <render|size> [config_path]", file=sys.stderr)
        return 2
    cmd = argv[1]
    cfg_path = argv[2] if len(argv) > 2 else None
    try:
        cfg = load_config(cfg_path, strict_placeholders=True)
        lock = load_lockfile(cfg["versions"]["lock_file"], cfg=cfg)
        st = load_state()
        rendered = render_userdata(cfg, lock, st["project_id"])
    except Exception as exc:
        print(f"USERDATA ERROR: {exc}", file=sys.stderr)
        return 1

    if cmd == "render":
        sys.stdout.write(rendered)
        return 0
    if cmd == "size":
        print(len(rendered.encode("utf-8")))
        return 0
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))

