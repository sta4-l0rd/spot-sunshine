"""AWS CLI JSON helpers, Spot lifecycle state machine, and security-group validators."""

from __future__ import annotations

import json
import sys
from typing import Any

from helpers.state import project_tags


class AwsPolicyError(RuntimeError):
    """Raised when AWS resource state violates safety, ownership, or security invariants."""


def tag_value(resource: dict[str, Any], key: str) -> str:
    for t in resource.get("Tags") or []:
        if t.get("Key") == key:
            return str(t.get("Value", ""))
    return ""


def owns_resource(resource: dict[str, Any], project_id: str) -> bool:
    """Only exact ProjectId match counts as owned by this installation."""
    return tag_value(resource, "ProjectId") == project_id and tag_value(resource, "Project") == "cloud-gaming"


def filter_owned(resources: list[dict[str, Any]], project_id: str) -> list[dict[str, Any]]:
    return [r for r in resources if owns_resource(r, project_id)]


def classify_start_action(
    *,
    project_id: str,
    instances: list[dict[str, Any]],
    spot_requests: list[dict[str, Any]],
    volumes: list[dict[str, Any]],
    expected_az: str = "",
    stored_instance_id: str = "",
    stored_volume_id: str = "",
) -> dict[str, Any]:
    """Decide safe `gaming start` action from live AWS inventory."""
    active_instances = [
        i for i in filter_owned(instances, project_id)
        if i.get("State", {}).get("Name") not in ("terminated", "shutting-down")
    ]
    live_requests = [
        r for r in filter_owned(spot_requests, project_id)
        if r.get("State") not in ("cancelled", "closed", "failed")
    ]
    owned_vols = filter_owned(volumes, project_id)

    if len(active_instances) > 1 or len(live_requests) > 1:
        raise AwsPolicyError(
            f"Ambiguous state: found {len(active_instances)} instances and {len(live_requests)} Spot requests for ProjectId={project_id}"
        )

    if len(active_instances) == 1:
        inst = active_instances[0]
        inst_id = inst["InstanceId"]
        state_name = inst.get("State", {}).get("Name", "")
        az = inst.get("Placement", {}).get("AvailabilityZone", "")
        if expected_az and az and az != expected_az:
            raise AwsPolicyError(f"AZ mismatch: instance {inst_id} is in {az}, expected {expected_az}")
        if stored_instance_id and inst_id != stored_instance_id:
            raise AwsPolicyError(
                f"Replacement instance detected ({inst_id} != stored {stored_instance_id}); manual recovery required to avoid orphaned root volume"
            )
        reason_code = inst.get("StateReason", {}).get("Code", "")
        if state_name in ("running", "pending"):
            return {"action": "reuse", "instance_id": inst_id, "state": state_name, "spot_request_id": inst.get("SpotInstanceRequestId", "")}
        if state_name in ("stopped", "stopping"):
            # Look up Spot request status code if available
            req_status = ""
            if live_requests:
                req_status = live_requests[0].get("Status", {}).get("Code", "")
            if req_status == "instance-stopped-no-capacity" or "no-capacity" in reason_code.lower():
                return {
                    "action": "wait_spot_capacity",
                    "instance_id": inst_id,
                    "state": state_name,
                    "spot_request_id": inst.get("SpotInstanceRequestId", ""),
                    "status_code": req_status or reason_code,
                }
            return {
                "action": "start_stopped",
                "instance_id": inst_id,
                "state": state_name,
                "spot_request_id": inst.get("SpotInstanceRequestId", ""),
            }
        raise AwsPolicyError(f"Unhandled EC2 instance state {state_name} for {inst_id}")

    # Zero active instances
    if len(live_requests) == 1:
        req = live_requests[0]
        req_id = req["SpotInstanceRequestId"]
        req_state = req.get("State", "")
        if req_state == "open":
            return {"action": "wait_spot_fulfilment", "spot_request_id": req_id, "state": req_state}
        raise AwsPolicyError(
            f"Spot request {req_id} is in state {req_state!r} with no active instance; "
            f"reconcile request and {len(owned_vols)} tagged volume(s) manually rather than launching a second request"
        )

    # Zero instances and zero live requests: check if orphaned root volumes exist!
    unattached_roots = [v for v in owned_vols if tag_value(v, "Role") == "gaming-root"]
    if unattached_roots:
        vol_ids = ", ".join(v["VolumeId"] for v in unattached_roots)
        raise AwsPolicyError(
            f"Orphaned tagged root EBS volume(s) found ({vol_ids}) with no Spot request/instance. "
            "Refusing to silently launch a new empty volume."
        )
    if stored_volume_id:
        # Check if stored_volume_id exists in owned_vols
        if any(v.get("VolumeId") == stored_volume_id for v in owned_vols):
            raise AwsPolicyError(f"Stored root volume {stored_volume_id} still exists without instance; reconcile first")

    return {"action": "launch_new"}


def classify_destroy_plan(
    *,
    project_id: str,
    instances: list[dict[str, Any]],
    spot_requests: list[dict[str, Any]],
    volumes: list[dict[str, Any]],
    snapshots: list[dict[str, Any]],
    stored_instance_id: str = "",
    stored_spot_request_id: str = "",
    stored_volume_id: str = "",
) -> dict[str, Any]:
    """Build exact, deterministic Spot destruction steps per Section 2.1."""
    owned_instances = [
        i for i in filter_owned(instances, project_id)
        if i.get("State", {}).get("Name") != "terminated"
    ]
    owned_requests = [
        r for r in filter_owned(spot_requests, project_id)
        if r.get("State") not in ("cancelled", "closed", "failed")
    ]
    owned_volumes = filter_owned(volumes, project_id)
    owned_snapshots = [s for s in filter_owned(snapshots, project_id) if tag_value(s, "Role") == "manual-backup"]

    if len(owned_instances) > 1 or len(owned_requests) > 1 or len(owned_volumes) > 1:
        raise AwsPolicyError(
            f"Ambiguous resources for ProjectId={project_id}: "
            f"instances={[i['InstanceId'] for i in owned_instances]}, "
            f"requests={[r['SpotInstanceRequestId'] for r in owned_requests]}, "
            f"volumes={[v['VolumeId'] for v in owned_volumes]}"
        )

    inst = owned_instances[0] if owned_instances else None
    req = owned_requests[0] if owned_requests else None

    # Validate volume identity using stored_volume_id, block device mapping, and tags
    root_vol_id = ""
    if owned_volumes:
        vol = owned_volumes[0]
        vol_id = vol["VolumeId"]
        if stored_volume_id and vol_id != stored_volume_id:
            raise AwsPolicyError(f"Tagged volume {vol_id} does not match stored root_volume_id {stored_volume_id}")
        if inst:
            mapped_ids = [
                bdm.get("Ebs", {}).get("VolumeId", "")
                for bdm in inst.get("BlockDeviceMappings", [])
            ]
            if mapped_ids and vol_id not in mapped_ids:
                raise AwsPolicyError(f"Volume {vol_id} is not in block device mappings {mapped_ids} of {inst['InstanceId']}")
        root_vol_id = vol_id

    inst_id = inst["InstanceId"] if inst else ""
    inst_state = inst.get("State", {}).get("Name", "") if inst else ""
    req_id = req["SpotInstanceRequestId"] if req else ""
    req_state = req.get("State", "") if req else ""

    if stored_instance_id and inst_id and inst_id != stored_instance_id:
        raise AwsPolicyError(f"Discovered instance {inst_id} != stored {stored_instance_id}; refusing blind destroy")
    if stored_spot_request_id and req_id and req_id != stored_spot_request_id:
        raise AwsPolicyError(f"Discovered Spot request {req_id} != stored {stored_spot_request_id}; refusing blind destroy")

    steps: list[str] = []
    if req and inst:
        if req_state == "active" and inst_state in ("running", "pending", "stopping"):
            steps = ["cancel_spot_request", "terminate_instance", "wait_terminated"]
        elif req_state == "active" and inst_state == "shutting-down":
            steps = ["cancel_spot_request", "wait_terminated"]
        elif req_state == "disabled" and inst_state == "stopped":
            # Cancelling a disabled persistent Spot request causes EC2 to auto-terminate the stopped instance.
            steps = ["cancel_spot_request", "wait_terminated"]
        else:
            raise AwsPolicyError(
                f"Unexpected Spot/instance pair state: request={req_id} ({req_state}), instance={inst_id} ({inst_state}). "
                "Resolve manually rather than guessing destructive order."
            )
    elif req and not inst:
        if req_state in ("open", "active", "disabled"):
            steps = ["cancel_spot_request", "wait_request_cancelled"]
        else:
            raise AwsPolicyError(f"Unexpected Spot request state {req_state!r} with no instance")
    elif inst and not req:
        steps = ["terminate_instance", "wait_terminated"]

    if root_vol_id:
        steps.extend(["wait_volume_available", "delete_volume"])

    return {
        "spot_request_id": req_id,
        "spot_request_state": req_state,
        "instance_id": inst_id,
        "instance_state": inst_state,
        "root_volume_id": root_vol_id,
        "snapshot_ids": [s["SnapshotId"] for s in owned_snapshots],
        "snapshots": [
            {"id": s["SnapshotId"], "size_gib": s.get("VolumeSize", 0), "state": s.get("State", "")}
            for s in owned_snapshots
        ],
        "steps": steps,
    }


def validate_security_group_exposure(
    *,
    attached_groups: list[dict[str, Any]],
    expected_sg_id: str,
    expected_port: int = 51820,
    expected_cidr: str | None = None,
) -> None:
    """Fail if any attached SG exposes anything beyond one IPv4 UDP 51820 ingress rule."""
    if len(attached_groups) != 1:
        ids = [g.get("GroupId") for g in attached_groups]
        raise AwsPolicyError(f"Instance must have exactly 1 attached security group ({expected_sg_id}), found {ids}")
    sg = attached_groups[0]
    if sg.get("GroupId") != expected_sg_id:
        raise AwsPolicyError(f"Attached SG {sg.get('GroupId')} != expected {expected_sg_id}")

    perms = sg.get("IpPermissions", [])
    if len(perms) != 1:
        raise AwsPolicyError(f"Security group {expected_sg_id} must have exactly 1 ingress rule, found {len(perms)}")
    rule = perms[0]
    if rule.get("IpProtocol") != "udp" or rule.get("FromPort") != expected_port or rule.get("ToPort") != expected_port:
        raise AwsPolicyError(f"Unexpected SG ingress rule protocol/ports: {rule}")
    if rule.get("Ipv6Ranges"):
        raise AwsPolicyError(f"IPv6 ingress rules are forbidden: {rule.get('Ipv6Ranges')}")
    if rule.get("UserIdGroupPairs") or rule.get("PrefixListIds"):
        raise AwsPolicyError(f"Unexpected SG source pairs/prefix lists: {rule}")
    v4_ranges = rule.get("IpRanges", [])
    if len(v4_ranges) != 1:
        raise AwsPolicyError(f"Expected exactly 1 IPv4 CIDR range on WireGuard rule, found {v4_ranges}")
    if expected_cidr and v4_ranges[0].get("CidrIp") != expected_cidr:
        raise AwsPolicyError(f"SG ingress CIDR {v4_ranges[0].get('CidrIp')} != configured {expected_cidr}")


def build_run_instances_payload(
    *,
    cfg: dict[str, Any],
    ami_id: str,
    subnet_id: str,
    security_group_id: str,
    instance_profile_arn: str,
    user_data_b64: str,
    project_id: str,
    operation_id: str,
    client_token: str,
    root_device_name: str = "/dev/sda1",
) -> dict[str, Any]:
    """Assemble exact RunInstances CLI JSON input honoring all Spot/EBS/IMDSv2/tag rules."""
    if not ami_id.startswith("ami-"):
        raise AwsPolicyError(f"Invalid AMI ID: {ami_id}")
    if len(client_token) < 1 or len(client_token) > 64:
        raise AwsPolicyError("ClientToken must be 1..64 ASCII characters")

    payload: dict[str, Any] = {
        "ImageId": ami_id,
        "InstanceType": cfg["instance"]["type"],
        "MinCount": 1,
        "MaxCount": 1,
        "ClientToken": client_token,
        "IamInstanceProfile": {"Arn": instance_profile_arn},
        "InstanceMarketOptions": {
            "MarketType": "spot",
            "SpotOptions": {
                "SpotInstanceType": "persistent",
                "InstanceInterruptionBehavior": "stop",
                # MaxPrice and ValidUntil intentionally omitted per AWS Spot best practices.
            },
        },
        "NetworkInterfaces": [
            {
                "DeviceIndex": 0,
                "SubnetId": subnet_id,
                "Groups": [security_group_id],
                "AssociatePublicIpAddress": True,
                "DeleteOnTermination": True,
                "Ipv6AddressCount": 0,
            }
        ],
        "BlockDeviceMappings": [
            {
                "DeviceName": root_device_name,
                "Ebs": {
                    "VolumeSize": int(cfg["storage"]["size_gib"]),
                    "VolumeType": "gp3",
                    "Iops": 3000,
                    "Throughput": 125,
                    "Encrypted": True,
                    "DeleteOnTermination": False,
                },
            }
        ],
        "MetadataOptions": {
            "HttpEndpoint": "enabled",
            "HttpTokens": "required",
            "HttpPutResponseHopLimit": 1,
            "InstanceMetadataTags": "disabled",
        },
        "TagSpecifications": [
            {
                "ResourceType": "spot-instances-request",
                "Tags": [{"Key": "Name", "Value": "cloud-gaming-spot"}] + project_tags(project_id, "spot-request", operation_id),
            },
            {
                "ResourceType": "instance",
                "Tags": [{"Key": "Name", "Value": "cloud-gaming-host"}] + project_tags(project_id, "gaming-instance", operation_id),
            },
            {
                "ResourceType": "volume",
                "Tags": [{"Key": "Name", "Value": "cloud-gaming-root"}] + project_tags(project_id, "gaming-root", operation_id),
            },
        ],
        "UserData": user_data_b64,
    }
    return payload


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print("usage: python3 -m helpers.aws_json <classify-start|classify-destroy|validate-sg|build-run-instances>", file=sys.stderr)
        return 2
    cmd = argv[1]
    inp = json.loads(sys.stdin.read())
    try:
        if cmd == "classify-start":
            res = classify_start_action(**inp)
            print(json.dumps(res))
            return 0
        if cmd == "classify-destroy":
            res = classify_destroy_plan(**inp)
            print(json.dumps(res))
            return 0
        if cmd == "validate-sg":
            validate_security_group_exposure(**inp)
            print("OK")
            return 0
        if cmd == "build-run-instances":
            res = build_run_instances_payload(**inp)
            print(json.dumps(res))
            return 0
    except AwsPolicyError as exc:
        print(f"AWS POLICY ERROR: {exc}", file=sys.stderr)
        return 1
    print(f"Unknown subcommand: {cmd}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))

