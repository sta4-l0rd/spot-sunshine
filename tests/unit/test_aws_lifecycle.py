"""Unit tests for Spot lifecycle, RunInstances payload, destroy ordering, tags, and SG exposure."""

from __future__ import annotations

import tomllib
import unittest
from pathlib import Path

from helpers.aws_json import (
    AwsPolicyError,
    build_run_instances_payload,
    classify_destroy_plan,
    classify_start_action,
    filter_owned,
    validate_security_group_exposure,
)
from helpers.config import validate_config
from helpers.state import project_tags

FIXTURE_CFG = Path(__file__).resolve().parent.parent / "fixtures" / "valid_config.toml"
PID = "11111111-2222-3333-4444-555555555555"


def _tags(role: str, pid: str = PID) -> list[dict[str, str]]:
    return project_tags(pid, role)


class TestAwsSpotLifecycle(unittest.TestCase):
    def setUp(self) -> None:
        self.cfg = validate_config(tomllib.loads(FIXTURE_CFG.read_text(encoding="utf-8")))

    def test_run_instances_payload_requirements(self) -> None:
        payload = build_run_instances_payload(
            cfg=self.cfg,
            ami_id="ami-0123456789abcdef0",
            subnet_id="subnet-1234",
            security_group_id="sg-1234",
            instance_profile_arn="arn:aws:iam::123456789012:instance-profile/cloud-gaming-ssm-1",
            user_data_b64="ZmFrZQ==",
            project_id=PID,
            operation_id="op-1",
            client_token="cg-op-1",
        )
        self.assertEqual(payload["MinCount"], 1)
        self.assertEqual(payload["MaxCount"], 1)
        self.assertEqual(payload["ClientToken"], "cg-op-1")
        spot = payload["InstanceMarketOptions"]["SpotOptions"]
        self.assertEqual(payload["InstanceMarketOptions"]["MarketType"], "spot")
        self.assertEqual(spot["SpotInstanceType"], "persistent")
        self.assertEqual(spot["InstanceInterruptionBehavior"], "stop")
        self.assertNotIn("MaxPrice", spot)
        self.assertNotIn("ValidUntil", spot)
        self.assertNotIn("LaunchGroup", payload)
        self.assertEqual(payload["MetadataOptions"]["HttpTokens"], "required")
        self.assertEqual(payload["BlockDeviceMappings"][0]["Ebs"]["DeleteOnTermination"], False)
        self.assertEqual(payload["BlockDeviceMappings"][0]["Ebs"]["VolumeType"], "gp3")
        self.assertEqual(payload["BlockDeviceMappings"][0]["Ebs"]["Encrypted"], True)
        self.assertEqual(payload["NetworkInterfaces"][0]["Ipv6AddressCount"], 0)
        tag_types = {t["ResourceType"] for t in payload["TagSpecifications"]}
        self.assertEqual(tag_types, {"spot-instances-request", "instance", "volume"})

    def test_start_reuses_running_instance_no_duplicate(self) -> None:
        inst = {
            "InstanceId": "i-111",
            "State": {"Name": "running"},
            "Placement": {"AvailabilityZone": "us-east-1a"},
            "SpotInstanceRequestId": "sir-111",
            "Tags": _tags("gaming-instance"),
        }
        res = classify_start_action(
            project_id=PID, instances=[inst], spot_requests=[], volumes=[], expected_az="us-east-1a"
        )
        self.assertEqual(res["action"], "reuse")
        self.assertEqual(res["instance_id"], "i-111")

    def test_start_manual_stop_vs_capacity_interruption(self) -> None:
        stopped = {
            "InstanceId": "i-111",
            "State": {"Name": "stopped"},
            "StateReason": {"Code": "Client.UserInitiatedShutdown"},
            "Placement": {"AvailabilityZone": "us-east-1a"},
            "SpotInstanceRequestId": "sir-111",
            "Tags": _tags("gaming-instance"),
        }
        req_manual = {
            "SpotInstanceRequestId": "sir-111",
            "State": "disabled",
            "Status": {"Code": "instance-stopped-by-user"},
            "Tags": _tags("spot-request"),
        }
        res1 = classify_start_action(project_id=PID, instances=[stopped], spot_requests=[req_manual], volumes=[])
        self.assertEqual(res1["action"], "start_stopped")

        req_cap = {
            "SpotInstanceRequestId": "sir-111",
            "State": "disabled",
            "Status": {"Code": "instance-stopped-no-capacity"},
            "Tags": _tags("spot-request"),
        }
        res2 = classify_start_action(project_id=PID, instances=[stopped], spot_requests=[req_cap], volumes=[])
        self.assertEqual(res2["action"], "wait_spot_capacity")

    def test_az_mismatch_and_orphaned_volume_rejected(self) -> None:
        inst = {
            "InstanceId": "i-111",
            "State": {"Name": "stopped"},
            "Placement": {"AvailabilityZone": "us-east-1b"},
            "Tags": _tags("gaming-instance"),
        }
        with self.assertRaises(AwsPolicyError):
            classify_start_action(project_id=PID, instances=[inst], spot_requests=[], volumes=[], expected_az="us-east-1a")

        orphan_vol = {"VolumeId": "vol-999", "Tags": _tags("gaming-root")}
        with self.assertRaises(AwsPolicyError):
            classify_start_action(project_id=PID, instances=[], spot_requests=[], volumes=[orphan_vol])

    def test_destroy_ordering_all_three_spot_states(self) -> None:
        vol = {"VolumeId": "vol-1", "Tags": _tags("gaming-root")}
        # 1. Active + Running -> cancel_spot_request, terminate_instance, wait_terminated, delete_volume
        plan_active = classify_destroy_plan(
            project_id=PID,
            instances=[{"InstanceId": "i-1", "State": {"Name": "running"}, "BlockDeviceMappings": [{"Ebs": {"VolumeId": "vol-1"}}], "Tags": _tags("gaming-instance")}],
            spot_requests=[{"SpotInstanceRequestId": "sir-1", "State": "active", "Tags": _tags("spot-request")}],
            volumes=[vol],
            snapshots=[],
        )
        self.assertEqual(plan_active["steps"], ["cancel_spot_request", "terminate_instance", "wait_terminated", "wait_volume_available", "delete_volume"])

        # 2. Disabled + Stopped -> cancel_spot_request (AWS auto-terminates), wait_terminated, delete_volume
        plan_disabled = classify_destroy_plan(
            project_id=PID,
            instances=[{"InstanceId": "i-1", "State": {"Name": "stopped"}, "BlockDeviceMappings": [{"Ebs": {"VolumeId": "vol-1"}}], "Tags": _tags("gaming-instance")}],
            spot_requests=[{"SpotInstanceRequestId": "sir-1", "State": "disabled", "Tags": _tags("spot-request")}],
            volumes=[vol],
            snapshots=[{"SnapshotId": "snap-1", "VolumeSize": 150, "State": "completed", "Tags": _tags("manual-backup")}],
        )
        self.assertEqual(plan_disabled["steps"], ["cancel_spot_request", "wait_terminated", "wait_volume_available", "delete_volume"])
        self.assertEqual(plan_disabled["snapshot_ids"], ["snap-1"])

        # 3. Open + No instance -> cancel_spot_request, wait_request_cancelled
        plan_open = classify_destroy_plan(
            project_id=PID,
            instances=[],
            spot_requests=[{"SpotInstanceRequestId": "sir-1", "State": "open", "Tags": _tags("spot-request")}],
            volumes=[],
            snapshots=[],
        )
        self.assertEqual(plan_open["steps"], ["cancel_spot_request", "wait_request_cancelled"])

    def test_destroy_refuses_ambiguous_or_other_project(self) -> None:
        other_inst = {"InstanceId": "i-other", "State": {"Name": "running"}, "Tags": _tags("gaming-instance", pid="99999999-2222-3333-4444-555555555555")}
        self.assertEqual(filter_owned([other_inst], PID), [])

        ambig_vols = [
            {"VolumeId": "vol-1", "Tags": _tags("gaming-root")},
            {"VolumeId": "vol-2", "Tags": _tags("gaming-root")},
        ]
        with self.assertRaises(AwsPolicyError):
            classify_destroy_plan(project_id=PID, instances=[], spot_requests=[], volumes=ambig_vols, snapshots=[])

    def test_security_group_exposure_validation(self) -> None:
        good_sg = {
            "GroupId": "sg-1",
            "IpPermissions": [{"IpProtocol": "udp", "FromPort": 51820, "ToPort": 51820, "IpRanges": [{"CidrIp": "0.0.0.0/0"}]}],
        }
        validate_security_group_exposure(attached_groups=[good_sg], expected_sg_id="sg-1", expected_cidr="0.0.0.0/0")

        # Extra SG attached
        with self.assertRaises(AwsPolicyError):
            validate_security_group_exposure(attached_groups=[good_sg, {"GroupId": "sg-default", "IpPermissions": []}], expected_sg_id="sg-1")

        # SSH port exposed
        bad_ssh = {
            "GroupId": "sg-1",
            "IpPermissions": [
                {"IpProtocol": "udp", "FromPort": 51820, "ToPort": 51820, "IpRanges": [{"CidrIp": "0.0.0.0/0"}]},
                {"IpProtocol": "tcp", "FromPort": 22, "ToPort": 22, "IpRanges": [{"CidrIp": "0.0.0.0/0"}]},
            ],
        }
        with self.assertRaises(AwsPolicyError):
            validate_security_group_exposure(attached_groups=[bad_ssh], expected_sg_id="sg-1")

        # IPv6 rule exposed
        bad_v6 = {
            "GroupId": "sg-1",
            "IpPermissions": [
                {"IpProtocol": "udp", "FromPort": 51820, "ToPort": 51820, "IpRanges": [{"CidrIp": "0.0.0.0/0"}], "Ipv6Ranges": [{"CidrIpv6": "::/0"}]},
            ],
        }
        with self.assertRaises(AwsPolicyError):
            validate_security_group_exposure(attached_groups=[bad_v6], expected_sg_id="sg-1")


if __name__ == "__main__":
    unittest.main()

