"""Local non-secret lifecycle state persistence (~/.local/share/cloud-gaming/state.json)."""

from __future__ import annotations

import json
import os
import tempfile
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

STATE_SCHEMA_VERSION = 1


class StateError(ValueError):
    """Raised on invalid state operations or secret leakage guards."""


def default_state_dir() -> Path:
    env_dir = os.environ.get("CLOUD_GAMING_STATE_DIR")
    if env_dir:
        return Path(env_dir).expanduser()
    xdg_data = Path(os.environ.get("XDG_DATA_HOME", "~/.local/share")).expanduser()
    return xdg_data / "cloud-gaming"


def default_state_path() -> Path:
    return default_state_dir() / "state.json"


def empty_state(project_id: str | None = None) -> dict[str, Any]:
    return {
        "schema_version": STATE_SCHEMA_VERSION,
        "project_id": project_id or str(uuid.uuid4()),
        "lifecycle_state": "uninitialized",
        "updated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "aws": {
            "account_id": "",
            "region": "",
            "vpc_id": "",
            "subnet_id": "",
            "availability_zone": "",
            "security_group_id": "",
            "iam_role_name": "",
            "iam_role_arn": "",
            "instance_profile_name": "",
            "instance_profile_arn": "",
            "spot_request_id": "",
            "instance_id": "",
            "root_volume_id": "",
            "ami_id": "",
            "ami_owner": "",
        },
        "pending_operation": {
            "operation_id": "",
            "client_token": "",
            "action": "",
            "started_at": "",
        },
        "wireguard": {
            "server_public_key": "",
            "client_public_key": "",
            "client_config_path": "",
        },
        "duckdns": {
            "hostname": "",
            "last_ip": "",
            "last_updated_at": "",
            "stale": False,
        },
        "provisioning": {
            "bundle_url": "",
            "bundle_sha256": "",
            "nvidia_driver_version": "",
            "sunshine_version": "",
            "last_phase": "",
            "package_manifest_path": "",
            "client_stream_test": "not yet performed",
        },
    }


def _assert_no_secrets(obj: Any, path: str = "") -> None:
    if isinstance(obj, dict):
        for k, v in obj.items():
            kl = k.lower()
            if "private_key" in kl or "token" in kl and kl != "client_token":
                if v:
                    raise StateError(f"Refusing to persist secret-like field {path}.{k} in state.json")
            _assert_no_secrets(v, f"{path}.{k}")
    elif isinstance(obj, str):
        if "PRIVATE KEY" in obj:
            raise StateError(f"Refusing to persist private key material in {path}")


def load_state(path: str | Path | None = None) -> dict[str, Any]:
    state_path = Path(path).expanduser() if path else default_state_path()
    if not state_path.is_file():
        return empty_state()
    data = json.loads(state_path.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or "project_id" not in data:
        raise StateError(f"Corrupt state file: {state_path}")
    return data


def save_state(state: dict[str, Any], path: str | Path | None = None) -> Path:
    _assert_no_secrets(state)
    state_path = Path(path).expanduser() if path else default_state_path()
    state_path.parent.mkdir(parents=True, exist_ok=True)
    os.chmod(state_path.parent, 0o700)
    state["updated_at"] = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    payload = json.dumps(state, indent=2, sort_keys=True) + "\n"
    fd, tmp_name = tempfile.mkstemp(prefix=".state.", dir=str(state_path.parent))
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(payload)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_name, state_path)
    except Exception:
        if os.path.exists(tmp_name):
            os.unlink(tmp_name)
        raise
    return state_path


def project_tags(project_id: str, role: str, operation_id: str | None = None) -> list[dict[str, str]]:
    """Build canonical AWS tags for a project-owned resource."""
    tags = [
        {"Key": "Project", "Value": "cloud-gaming"},
        {"Key": "ProjectId", "Value": project_id},
        {"Key": "ManagedBy", "Value": "gaming-cli"},
        {"Key": "Environment", "Value": "personal"},
        {"Key": "Role", "Value": role},
    ]
    if operation_id:
        tags.append({"Key": "OperationId", "Value": operation_id})
    return tags


def main(argv: list[str]) -> int:
    import sys

    if len(argv) < 2:
        print("usage: python3 -m helpers.state <init|get|set-pending|clear-pending|mark-destroyed> [args...]", file=sys.stderr)
        return 2
    cmd = argv[1]
    state_path = os.environ.get("CLOUD_GAMING_STATE_FILE")
    st = load_state(state_path)
    if cmd == "init":
        save_state(st, state_path)
        print(st["project_id"])
        return 0
    if cmd == "get":
        print(json.dumps(st))
        return 0
    if cmd == "set-pending":
        if len(argv) < 3:
            return 2
        action = argv[2]
        op_id = str(uuid.uuid4())
        # ClientToken must be <= 64 ASCII chars and unique per logical launch attempt.
        client_token = f"cg-{op_id}"[:64]
        st["pending_operation"] = {
            "operation_id": op_id,
            "client_token": client_token,
            "action": action,
            "started_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        }
        save_state(st, state_path)
        print(json.dumps(st["pending_operation"]))
        return 0
    if cmd == "clear-pending":
        st["pending_operation"] = {"operation_id": "", "client_token": "", "action": "", "started_at": ""}
        save_state(st, state_path)
        print("OK")
        return 0
    if cmd == "mark-destroyed":
        st["lifecycle_state"] = "destroyed"
        st["aws"]["spot_request_id"] = ""
        st["aws"]["instance_id"] = ""
        st["aws"]["root_volume_id"] = ""
        st["aws"]["security_group_id"] = ""
        st["aws"]["iam_role_name"] = ""
        st["aws"]["iam_role_arn"] = ""
        st["aws"]["instance_profile_name"] = ""
        st["aws"]["instance_profile_arn"] = ""
        st["wireguard"]["server_public_key"] = ""
        st["pending_operation"] = {"operation_id": "", "client_token": "", "action": "", "started_at": ""}
        save_state(st, state_path)
        print("OK")
        return 0
    if cmd == "update-json":
        patch = json.loads(sys.stdin.read())
        for k, v in patch.items():
            if isinstance(v, dict) and isinstance(st.get(k), dict):
                st[k].update(v)
            else:
                st[k] = v
        save_state(st, state_path)
        print("OK")
        return 0
    print(f"Unknown subcommand: {cmd}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    import sys

    raise SystemExit(main(sys.argv))

