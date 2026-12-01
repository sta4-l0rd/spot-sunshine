# Architecture & Research Verification

## Design Overview

- **Compute:** Single `g4dn.xlarge` (4 vCPU, 16 GiB RAM, NVIDIA Tesla T4) launched via `aws ec2 run-instances` with `InstanceMarketOptions` (`MarketType=spot`, `SpotOptions={SpotInstanceType=persistent, InstanceInterruptionBehavior=stop}`). `MaxPrice` and `ValidUntil` are omitted per AWS Spot best practices.
- **Storage:** Single encrypted `gp3` root EBS volume (150 GiB default, 3,000 IOPS, 125 MiB/s, `DeleteOnTermination=false`). No separate game EBS volume; instance-store NVMe is never used for persistent state.
- **Boot & Provisioning:** Minimal `<16 KiB` raw cloud-init bootstrap verifies IMDSv2 (`HttpTokens=required`), verifies/installs SSM Agent (Ubuntu Snap guidance, never snap+deb side by side), downloads & SHA-256-verifies an immutable release bundle, and installs `cloud-gaming-provisioner.service` (systemd oneshot). Controlled NVIDIA driver reboots happen via the systemd provisioner using atomic phase completion markers under `/var/lib/cloud-gaming/provisioning/phases/`.
- **Admin Channel:** Outbound-only AWS Systems Manager (SSM) Run Command via `AmazonSSMManagedInstanceCore`. Zero public SSH ingress. Optional SSH (`ssh gaming@10.20.0.1`) binds strictly to `wg0` after `wg-quick@wg0.service`.
- **Desktop & Streaming:** Ubuntu 24.04 LTS amd64 (Canonical SSM parameter), pinned proprietary NVIDIA driver, headless Xorg (`AllowEmptyInitialConfiguration`, detected PCI `BusID`), LightDM autologin into XFCE with `xfwm4` compositing disabled, PipeWire null audio sink (`cloud_gaming_sink`), and pinned Sunshine bound strictly to `10.20.0.1` with `upnp=disabled`.

## Verified Official Documentation (Baseline: 2026-12-01)

| Subject | Verified Details | Date |
|---|---|---|
| AWS Spot `RunInstances` | `InstanceMarketOptions` (`spot`, `persistent`, `stop`); `CancelSpotInstanceRequests` does not auto-terminate running instances on an `active` request, but auto-terminates stopped instances on a `disabled` request | 2026-12-01 |
| AWS Spot `TagSpecifications` | `spot-instances-request`, `instance`, and `volume` must be tagged separately; request tags are not auto-inherited | 2026-12-01 |
| Ubuntu 24.04 SSM & AMI | Canonical SSM path `/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id`; `amazon-ssm-agent` via Snap (`--classic`) | 2026-12-01 |
| Sunshine Config & Ports | `bind_address`, `upnp = disabled`, Web UI `47990`, control/RTSP/stream `47984-47990`, `48010`, `47998-48000`; `input` group + `uinput` udev rule; `~/.config/systemd/user/sunshine.service` | 2026-12-01 |
| DuckDNS API | `https://www.duckdns.org/update?domains=...&token=...&ip=...&verbose=true` and `clear=true` (clears A & AAAA); `OK`/`KO` responses | 2026-12-01 |
| OpenTofu | `local` backend; `hashicorp/aws` registry `~> 6.0` (6.74.0 latest) | 2026-12-01 |

