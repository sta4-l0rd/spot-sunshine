"""Unit tests for strict config validation, SSH pubkey validation, and route conflict detection."""

from __future__ import annotations

import copy
import tempfile
import tomllib
import unittest
from pathlib import Path

from helpers.config import (
    ConfigError,
    check_local_route_conflict,
    validate_config,
    validate_ssh_public_key_file,
    validate_ssh_public_key_line,
)

FIXTURE_CFG = Path(__file__).resolve().parent.parent / "fixtures" / "valid_config.toml"


class TestConfigValidation(unittest.TestCase):
    def setUp(self) -> None:
        self.base = tomllib.loads(FIXTURE_CFG.read_text(encoding="utf-8"))

    def test_valid_config_passes(self) -> None:
        cfg = validate_config(self.base, strict_placeholders=True)
        self.assertEqual(cfg["instance"]["type"], "g4dn.xlarge")
        self.assertFalse(cfg["storage"]["delete_on_termination"])

    def test_rejects_unknown_security_key(self) -> None:
        bad = copy.deepcopy(self.base)
        bad["network"]["extra_public_port"] = 22
        with self.assertRaises(ConfigError):
            validate_config(bad)

    def test_rejects_public_ingress_override(self) -> None:
        bad = copy.deepcopy(self.base)
        bad["network"]["public_ingress_port"] = 22
        with self.assertRaises(ConfigError):
            validate_config(bad)

        bad2 = copy.deepcopy(self.base)
        bad2["network"]["public_ingress_protocol"] = "tcp"
        with self.assertRaises(ConfigError):
            validate_config(bad2)

    def test_rejects_moving_bundle_url(self) -> None:
        bad = copy.deepcopy(self.base)
        bad["provisioning"]["bundle_url"] = "https://github.com/org/repo/releases/latest/download/bundle.tar.gz"
        with self.assertRaises(ConfigError):
            validate_config(bad)

    def test_rejects_inconsistent_ami_parameter(self) -> None:
        bad = copy.deepcopy(self.base)
        bad["instance"]["os_release"] = "26.04"
        with self.assertRaises(ConfigError):
            validate_config(bad)

    def test_rejects_sunshine_non_vpn_bind_or_upnp(self) -> None:
        bad = copy.deepcopy(self.base)
        bad["sunshine"]["bind_address"] = "0.0.0.0"
        with self.assertRaises(ConfigError):
            validate_config(bad)

        bad2 = copy.deepcopy(self.base)
        bad2["sunshine"]["upnp"] = True
        with self.assertRaises(ConfigError):
            validate_config(bad2)

    def test_rejects_unlocked_deploy_or_delete_on_termination(self) -> None:
        bad = copy.deepcopy(self.base)
        bad["versions"]["allow_unlocked_deploy"] = True
        with self.assertRaises(ConfigError):
            validate_config(bad)

        bad2 = copy.deepcopy(self.base)
        bad2["storage"]["delete_on_termination"] = True
        with self.assertRaises(ConfigError):
            validate_config(bad2)

    def test_route_conflict_detection(self) -> None:
        routes = "default via 192.168.1.1 dev wlan0\n10.20.0.0/24 via 192.168.1.2 dev tun0\n"
        conflicts = check_local_route_conflict("10.20.0.0/24", routes_text=routes)
        self.assertEqual(len(conflicts), 1)
        clean = check_local_route_conflict("10.20.0.0/24", routes_text="default via 192.168.1.1 dev wlan0\n")
        self.assertEqual(clean, [])

    def test_ssh_public_key_validation_never_accepts_private(self) -> None:
        valid = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl user@arch"
        self.assertEqual(validate_ssh_public_key_line(valid), valid)
        with self.assertRaises(ConfigError):
            validate_ssh_public_key_line("-----BEGIN OPENSSH PRIVATE KEY-----")
        with self.assertRaises(ConfigError):
            validate_ssh_public_key_line(valid + ";rm -rf /")

        with tempfile.TemporaryDirectory() as td:
            priv = Path(td) / "id_ed25519"
            priv.write_text("secret", encoding="utf-8")
            with self.assertRaises(ConfigError):
                validate_ssh_public_key_file(str(priv))
            pub = Path(td) / "id_ed25519.pub"
            pub.write_text(valid + "\n", encoding="utf-8")
            self.assertEqual(validate_ssh_public_key_file(str(pub)), valid)


if __name__ == "__main__":
    unittest.main()

