"""Unit tests for DuckDNS explicit IPv4, secret redaction, state guard, and <16 KiB user-data."""

from __future__ import annotations

import os
import tempfile
import tomllib
import unittest
from pathlib import Path

from helpers.config import validate_config
from helpers.duckdns import (
    DuckDNSError,
    clear_duckdns_record,
    read_token_file,
    update_duckdns_ip,
    verify_dns_matches,
)
from helpers.lockfile import build_lock_record
from helpers.state import StateError, empty_state, save_state
from helpers.userdata import MAX_RAW_USERDATA_BYTES, UserDataError, render_userdata

FIXTURE_CFG = Path(__file__).resolve().parent.parent / "fixtures" / "valid_config.toml"


class TestDuckDNSStateAndUserdata(unittest.TestCase):
    def setUp(self) -> None:
        self.cfg = validate_config(tomllib.loads(FIXTURE_CFG.read_text(encoding="utf-8")))
        self.lock = build_lock_record(
            region="us-east-1",
            os_release="24.04",
            ssm_parameter=self.cfg["instance"]["ami_parameter"],
            ami_id="ami-0123456789abcdef0",
            ami_owner_id="099720109477",
            nvidia_driver_name="nvidia-driver-550",
            nvidia_driver_version="550.120-0ubuntu0.24.04.1",
            nvidia_repo_origin="Ubuntu 24.04 restricted",
            sunshine_version="v2025.628.4510",
            sunshine_url="https://github.com/LizardByte/Sunshine/releases/download/v2025.628.4510/sunshine-ubuntu-24.04-amd64.deb",
            sunshine_sha256="a" * 64,
            bundle_version="0.1.0",
            bundle_url=self.cfg["provisioning"]["bundle_url"],
            bundle_sha256=self.cfg["provisioning"]["bundle_sha256"],
        )

    def test_duckdns_sends_explicit_ip_and_redacts_token_on_error(self) -> None:
        seen_urls: list[str] = []

        def fake_get(url: str) -> str:
            seen_urls.append(url)
            return "OK\n54.1.2.3\n\nUPDATED"

        token = "secret-duckdns-token-12345"
        update_duckdns_ip("mygamingbox.duckdns.org", token, "54.1.2.3", http_get=fake_get)
        self.assertEqual(len(seen_urls), 1)
        self.assertIn("ip=54.1.2.3", seen_urls[0])
        self.assertIn("domains=mygamingbox", seen_urls[0])

        def fake_ko(url: str) -> str:
            return f"KO token={token}"

        with self.assertRaises(DuckDNSError) as ctx:
            update_duckdns_ip("mygamingbox.duckdns.org", token, "54.1.2.3", http_get=fake_ko)
        self.assertNotIn(token, str(ctx.exception))
        self.assertIn("[REDACTED]", str(ctx.exception))

        clear_urls: list[str] = []
        clear_duckdns_record("mygamingbox.duckdns.org", token, http_get=lambda u: clear_urls.append(u) or "OK")
        self.assertIn("clear=true", clear_urls[0])

    def test_duckdns_stale_dns_timeout(self) -> None:
        with self.assertRaises(DuckDNSError):
            verify_dns_matches(
                "mygamingbox.duckdns.org",
                "54.1.2.3",
                timeout_seconds=1,
                poll_interval=0.1,
                resolver=lambda _: ["1.2.3.4"],
                sleep_fn=lambda _: None,
            )

    def test_token_file_permission_check(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            d = Path(td) / "gaming"
            d.mkdir(mode=0o700)
            os.chmod(d, 0o700)
            tf = d / "duckdns-token"
            tf.write_text("my-secret\n", encoding="utf-8")
            os.chmod(tf, 0o644)
            with self.assertRaises(DuckDNSError):
                read_token_file(tf)
            os.chmod(tf, 0o600)
            self.assertEqual(read_token_file(tf), "my-secret")

    def test_state_rejects_private_key_material(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            st = empty_state()
            st["wireguard"]["server_public_key"] = "-----BEGIN OPENSSH PRIVATE KEY-----"
            with self.assertRaises(StateError):
                save_state(st, Path(td) / "state.json")

    def test_userdata_under_16kib_raw_and_rejects_oversize(self) -> None:
        rendered = render_userdata(self.cfg, self.lock, "11111111-2222-3333-4444-555555555555")
        raw_bytes = len(rendered.encode("utf-8"))
        self.assertLess(raw_bytes, MAX_RAW_USERDATA_BYTES)
        self.assertIn(self.lock["provisioning"]["bundle_sha256"], rendered)
        self.assertNotIn("PrivateKey =", rendered)

        with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as tf:
            tf.write("#cloud-config\n" + ("#" * 17000))
            big_path = tf.name
        try:
            with self.assertRaises(UserDataError):
                render_userdata(self.cfg, self.lock, "11111111-2222-3333-4444-555555555555", template_path=big_path)
        finally:
            os.unlink(big_path)


if __name__ == "__main__":
    unittest.main()

