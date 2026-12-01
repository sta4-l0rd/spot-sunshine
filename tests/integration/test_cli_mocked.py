"""Mocked CLI integration tests exercising the Bash `gaming` entrypoint without touching AWS."""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
FIXTURE_CFG = ROOT / "tests" / "fixtures" / "valid_config.toml"
PROJECT_ID = "11111111-2222-3333-4444-555555555555"


class TestMockedCLI(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.base = Path(self.tmp.name)
        self.bin_dir = self.base / "bin"
        self.bin_dir.mkdir()
        self.config_dir = self.base / "config" / "gaming"
        self.config_dir.mkdir(parents=True, mode=0o700)
        self.state_dir = self.base / "share" / "cloud-gaming"
        self.state_dir.mkdir(parents=True, mode=0o700)

        # Write DuckDNS token (0600) & client WG key (0600)
        token_file = self.config_dir / "duckdns-token"
        token_file.write_text("mock-token\n", encoding="utf-8")
        os.chmod(token_file, 0o600)
        wg_key = self.config_dir / "wg-client.key"
        wg_key.write_text("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\n", encoding="utf-8")
        os.chmod(wg_key, 0o600)
        wg_pub = self.config_dir / "wg-client.pub"
        wg_pub.write_text("BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=\n", encoding="utf-8")

        # Write config pointing lock_file and token_file into temp dirs
        cfg_txt = FIXTURE_CFG.read_text(encoding="utf-8")
        lock_path = self.state_dir / "versions.lock.toml"
        cfg_txt = cfg_txt.replace("~/.config/gaming/duckdns-token", str(token_file))
        cfg_txt = cfg_txt.replace("~/.local/share/cloud-gaming/versions.lock.toml", str(lock_path))
        self.cfg_path = self.config_dir / "config.toml"
        self.cfg_path.write_text(cfg_txt, encoding="utf-8")

        # Write lockfile
        lock_path.write_text(
            f'''schema_version = 1
created_at = "2026-12-01T00:00:00Z"

[aws]
region = "us-east-1"
os_release = "24.04"
architecture = "amd64"
ssm_parameter = "/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
ami_id = "ami-0123456789abcdef0"
ami_owner_id = "099720109477"

[packages]
nvidia_driver_name = "nvidia-driver-550"
nvidia_driver_version = "550.120-0ubuntu0.24.04.1"
nvidia_repo_origin = "Ubuntu 24.04 restricted"
sunshine_version = "v2025.628.4510"
sunshine_url = "https://github.com/LizardByte/Sunshine/releases/download/v2025.628.4510/sunshine-ubuntu-24.04-amd64.deb"
sunshine_sha256 = "{'a'*64}"
ubuntu_archive_snapshot = ""

[packages.critical_packages]

[provisioning]
bundle_version = "cloud-gaming-bundle-0.1.0.tar.gz"
bundle_url = "https://github.com/example/cloud-gaming/releases/download/v0.1.0/cloud-gaming-bundle-0.1.0.tar.gz"
bundle_sha256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
git_commit = "test"
''',
            encoding="utf-8",
        )

        # Write state.json
        self.state_file = self.state_dir / "state.json"
        self.state_file.write_text(
            json.dumps(
                {
                    "schema_version": 1,
                    "project_id": PROJECT_ID,
                    "lifecycle_state": "stopped",
                    "aws": {
                        "account_id": "123456789012",
                        "region": "us-east-1",
                        "vpc_id": "vpc-12345678",
                        "subnet_id": "subnet-12345678",
                        "availability_zone": "us-east-1a",
                        "security_group_id": "sg-12345678",
                        "spot_request_id": "sir-12345678",
                        "instance_id": "i-12345678",
                        "root_volume_id": "vol-12345678",
                    },
                    "pending_operation": {"operation_id": "", "client_token": "", "action": "", "started_at": ""},
                    "wireguard": {"server_public_key": "", "client_public_key": "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=", "client_config_path": ""},
                    "duckdns": {"hostname": "mygamingbox.duckdns.org", "last_ip": "", "last_updated_at": "", "stale": False},
                    "provisioning": {},
                }
            ),
            encoding="utf-8",
        )

        self.aws_log = self.base / "aws_calls.log"
        self._install_mock_bins()

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _install_mock_bins(self) -> None:
        # Mock aws CLI recording every call and returning consistent stopped state + snapshot list
        aws_stub = self.bin_dir / "aws"
        aws_stub.write_text(
            f'''#!/usr/bin/env python3
import json, os, sys
log_p = {str(self.aws_log)!r}
with open(log_p, "a") as fh:
    fh.write(" ".join(sys.argv[1:]) + "\\n")

args = sys.argv[1:]
# Strip --region/--profile/--output pairs
cmd = []
i = 0
while i < len(args):
    if args[i] in ("--region", "--profile", "--output"):
        i += 2
    else:
        cmd.append(args[i])
        i += 1

tags = [
    {{"Key": "Project", "Value": "cloud-gaming"}},
    {{"Key": "ProjectId", "Value": {PROJECT_ID!r}}},
]
inst_state = os.environ.get("MOCK_INST_STATE", "stopped")
req_state = "disabled" if inst_state == "stopped" else "active"
destroyed = os.environ.get("MOCK_DESTROYED", "0") == "1"

if cmd[:2] == ["sts", "get-caller-identity"]:
    print(json.dumps({{"Account": "123456789012"}}))
elif cmd[:2] == ["ec2", "describe-instances"]:
    if destroyed:
        print(json.dumps({{"Reservations": []}}))
    else:
        print(json.dumps({{"Reservations": [{{"Instances": [{{
            "InstanceId": "i-12345678",
            "InstanceType": "g4dn.xlarge",
            "State": {{"Name": inst_state}},
            "Placement": {{"AvailabilityZone": "us-east-1a"}},
            "SpotInstanceRequestId": "sir-12345678",
            "SecurityGroups": [{{"GroupId": "sg-12345678"}}],
            "BlockDeviceMappings": [{{"Ebs": {{"VolumeId": "vol-12345678", "DeleteOnTermination": False}}}}],
            "Tags": tags + [{{"Key": "Role", "Value": "gaming-instance"}}],
        }}]}}]}}))
elif cmd[:2] == ["ec2", "describe-spot-instance-requests"]:
    if destroyed:
        print(json.dumps({{"SpotInstanceRequests": []}}))
    else:
        print(json.dumps({{"SpotInstanceRequests": [{{
            "SpotInstanceRequestId": "sir-12345678",
            "State": req_state,
            "Status": {{"Code": "instance-stopped-by-user" if inst_state == "stopped" else "fulfilled"}},
            "Tags": tags + [{{"Key": "Role", "Value": "spot-request"}}],
        }}]}}))
elif cmd[:2] == ["ec2", "describe-volumes"]:
    if destroyed:
        print(json.dumps({{"Volumes": []}}))
    else:
        print(json.dumps({{"Volumes": [{{
            "VolumeId": "vol-12345678",
            "Size": 150,
            "VolumeType": "gp3",
            "Encrypted": True,
            "State": "available",
            "Attachments": [] if inst_state == "terminated" else [{{"InstanceId": "i-12345678"}}],
            "Tags": tags + [{{"Key": "Role", "Value": "gaming-root"}}],
        }}]}}))
elif cmd[:2] == ["ec2", "describe-security-groups"]:
    print(json.dumps({{"SecurityGroups": [{{
        "GroupId": "sg-12345678",
        "IpPermissions": [{{"IpProtocol": "udp", "FromPort": 51820, "ToPort": 51820, "IpRanges": [{{"CidrIp": "0.0.0.0/0"}}]}}]
    }}]}}))
elif cmd[:2] == ["ec2", "describe-snapshots"]:
    print(json.dumps({{"Snapshots": [{{
        "SnapshotId": "snap-12345678",
        "VolumeSize": 150,
        "State": "completed",
        "StartTime": "2026-12-01T00:00:00Z",
        "Tags": tags + [{{"Key": "Role", "Value": "manual-backup"}}],
    }}]}}))
elif cmd[:2] in (["ec2", "cancel-spot-instance-requests"], ["ec2", "delete-volume"], ["ec2", "delete-snapshot"], ["ec2", "terminate-instances"]):
    print(json.dumps({{}}))
else:
    print(json.dumps({{}}))
''',
            encoding="utf-8",
        )
        os.chmod(aws_stub, 0o755)

        tofu_stub = self.bin_dir / "tofu"
        tofu_stub.write_text("#!/usr/bin/env bash\necho 'Plan: 0 to add, 0 to change, 0 to destroy.'\n", encoding="utf-8")
        os.chmod(tofu_stub, 0o755)

        for name in ("wg", "wg-quick"):
            p = self.bin_dir / name
            p.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            os.chmod(p, 0o755)

    def _run(self, *args: str, extra_env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        env = os.environ.copy()
        env["PATH"] = f"{self.bin_dir}:{env['PATH']}"
        env["HOME"] = str(self.base)
        env["XDG_CONFIG_HOME"] = str(self.base / "config")
        env["XDG_DATA_HOME"] = str(self.base / "share")
        env["CLOUD_GAMING_CONFIG"] = str(self.cfg_path)
        env["CLOUD_GAMING_STATE_DIR"] = str(self.state_dir)
        env["CLOUD_GAMING_STATE_FILE"] = str(self.state_file)
        if extra_env:
            env.update(extra_env)
        return subprocess.run([str(ROOT / "gaming"), *args], env=env, capture_output=True, text=True, check=False)

    def test_status_stopped_reports_not_queryable(self) -> None:
        proc = self._run("status")
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("not currently queryable", proc.stdout)
        self.assertIn("DeleteOnTermination=False", proc.stdout)

    def test_start_dry_run_stops_before_apply(self) -> None:
        proc = self._run("start", "--dry-run")
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("Dry run requested", proc.stdout)
        self.assertIn("Rendered minimal cloud-init user-data size", proc.stdout)

    def test_doctor_local_and_versions_show(self) -> None:
        doc = self._run("doctor", "--local")
        self.assertEqual(doc.returncode, 0, msg=doc.stderr)
        self.assertIn("Doctor passed (local)", doc.stdout)

        ver = self._run("versions", "show")
        self.assertEqual(ver.returncode, 0, msg=ver.stderr)
        self.assertIn("ami-0123456789abcdef0", ver.stdout)

    def test_backup_list_and_refuses_while_running(self) -> None:
        lst = self._run("backup", "list")
        self.assertEqual(lst.returncode, 0, msg=lst.stderr)
        self.assertIn("snap-12345678", lst.stdout)

        bad = self._run("backup", "create", "--yes", extra_env={"MOCK_INST_STATE": "running"})
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("stop it with 'gaming pause'", bad.stderr)

    def test_destroy_mutually_exclusive_flags_and_retain_backups(self) -> None:
        bad = self._run("destroy", "--retain-backups", "--delete-backups")
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("mutually exclusive", bad.stderr)

        # Destroy with --retain-backups (using stub where instance is already gone for post-check or stopped->destroyed)
        proc = self._run("destroy", "--yes", "--retain-backups", extra_env={"MOCK_DESTROYED": "1"})
        self.assertEqual(proc.returncode, 0, msg=proc.stderr)
        self.assertIn("compute destroyed; backups retained", proc.stdout)
        self.assertIn("snap-12345678", proc.stdout)


if __name__ == "__main__":
    unittest.main()

