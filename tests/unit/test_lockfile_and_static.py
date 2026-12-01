"""Unit tests for lockfile reproducibility, static secret scan, bash syntax, and OpenTofu invariants."""

from __future__ import annotations

import subprocess
import tempfile
import tomllib
import unittest
from pathlib import Path

from helpers.config import validate_config
from helpers.lockfile import LockfileError, build_lock_record, diff_locks, load_lockfile, write_lockfile

ROOT = Path(__file__).resolve().parent.parent.parent
FIXTURE_CFG = ROOT / "tests" / "fixtures" / "valid_config.toml"


class TestLockfileAndStaticInvariants(unittest.TestCase):
    def test_lockfile_roundtrip_and_diff(self) -> None:
        cfg = validate_config(tomllib.loads(FIXTURE_CFG.read_text(encoding="utf-8")))
        rec1 = build_lock_record(
            region="us-east-1",
            os_release="24.04",
            ssm_parameter=cfg["instance"]["ami_parameter"],
            ami_id="ami-1111",
            ami_owner_id="099720109477",
            nvidia_driver_name="nvidia-driver-550",
            nvidia_driver_version="550.120-0ubuntu0.24.04.1",
            nvidia_repo_origin="Ubuntu 24.04 restricted",
            sunshine_version="v2025.628.4510",
            sunshine_url="https://github.com/LizardByte/Sunshine/releases/download/v2025.628.4510/sunshine-ubuntu-24.04-amd64.deb",
            sunshine_sha256="a" * 64,
            bundle_version="0.1.0",
            bundle_url=cfg["provisioning"]["bundle_url"],
            bundle_sha256=cfg["provisioning"]["bundle_sha256"],
        )
        with tempfile.TemporaryDirectory() as td:
            lp = Path(td) / "versions.lock.toml"
            write_lockfile(rec1, lp)
            loaded = load_lockfile(lp, cfg=cfg)
            self.assertEqual(loaded["aws"]["ami_id"], "ami-1111")

            # Changing region in config triggers LockfileError until refreshed
            cfg["aws"]["region"] = "us-west-2"
            with self.assertRaises(LockfileError):
                load_lockfile(lp, cfg=cfg)

        rec2 = build_lock_record(
            region="us-east-1",
            os_release="24.04",
            ssm_parameter=cfg["instance"]["ami_parameter"],
            ami_id="ami-2222",
            ami_owner_id="099720109477",
            nvidia_driver_name="nvidia-driver-550",
            nvidia_driver_version="550.120-0ubuntu0.24.04.1",
            nvidia_repo_origin="Ubuntu 24.04 restricted",
            sunshine_version="v2025.628.4510",
            sunshine_url="https://github.com/LizardByte/Sunshine/releases/download/v2025.628.4510/sunshine-ubuntu-24.04-amd64.deb",
            sunshine_sha256="a" * 64,
            bundle_version="0.1.0",
            bundle_url=cfg["provisioning"]["bundle_url"],
            bundle_sha256=cfg["provisioning"]["bundle_sha256"],
        )
        diffs = diff_locks(rec1, rec2)
        self.assertEqual(len(diffs), 1)
        self.assertIn("ami-1111", diffs[0])
        self.assertIn("ami-2222", diffs[0])

    def test_all_shell_scripts_pass_bash_n(self) -> None:
        scripts = [ROOT / "gaming", *sorted((ROOT / "scripts").glob("*.sh")), *sorted((ROOT / "cloud-init" / "scripts").glob("*.sh")), ROOT / "packaging" / "build-provisioning-bundle.sh"]
        for script in scripts:
            proc = subprocess.run(["bash", "-n", str(script)], capture_output=True, text=True, check=False)
            self.assertEqual(proc.returncode, 0, msg=f"bash -n failed on {script}: {proc.stderr}")

    def test_opentofu_has_no_banned_resources_and_only_one_ingress(self) -> None:
        tf_text = "\n".join(p.read_text(encoding="utf-8") for p in sorted((ROOT / "infrastructure").glob("*.tf")))
        for banned in (
            "aws_instance",
            "aws_spot_instance_request",
            "aws_ebs_volume",
            "aws_nat_gateway",
            "aws_eip",
            "aws_vpc_endpoint",
            "aws_s3_bucket",
            "aws_dynamodb_table",
            "aws_lb",
            "ipv6_cidr_blocks",
            "cidr_ipv6",
        ):
            self.assertNotIn(banned, tf_text, msg=f"Banned resource/field {banned} found in OpenTofu config")
        self.assertEqual(tf_text.count("aws_vpc_security_group_ingress_rule"), 1)

    def test_no_real_secrets_committed_in_repo(self) -> None:
        for p in ROOT.rglob("*"):
            if not p.is_file() or "__pycache__" in p.parts or ".git" in p.parts or "tests" in p.parts:
                continue
            txt = p.read_text(encoding="utf-8", errors="ignore")
            self.assertNotIn("BEGIN OPENSSH PRIVATE KEY", txt, msg=f"Private key marker in {p}")
            self.assertNotIn("BEGIN RSA PRIVATE KEY", txt, msg=f"RSA key marker in {p}")


if __name__ == "__main__":
    unittest.main()

