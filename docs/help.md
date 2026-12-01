# CLI Help Reference

Usage: `gaming <command> [options]`

## Lifecycle Commands

| Command | Options | Description |
|---|---|---|
| `gaming setup` | `--yes` | Local preflight: validates `config.toml`, DuckDNS token (`0600`), bundle SHA-256, and AWS STS identity; generates `~/.config/gaming/wg-client.key` (`0600`) and initializes `~/.local/share/cloud-gaming/versions.lock.toml`. Creates **no** AWS resources. |
| `gaming start` | `--dry-run`, `--yes` | Reconciles SG + SSM IAM role via OpenTofu (requires typing `PROVISION` unless `--yes`), launches or resumes the persistent Spot `g4dn.xlarge` (trying all offered public AZs when `availability_zone = ""`), waits for SSM + staged provisioning, updates DuckDNS, and exchanges WireGuard public keys. `--dry-run` stops after validation and OpenTofu plan without touching AWS. |
| `gaming pause` | `--yes` | Stops Sunshine cleanly (best-effort via SSM), stops the EC2 Spot instance (retaining root EBS, Spot request, and server WG key), and clears the dedicated DuckDNS record if `clear_on_pause = true`. |
| `gaming status` | — | Shows AWS Spot request, EC2 state, public IPv4, DuckDNS A record, root EBS (`DeleteOnTermination`), SG rules, and live guest services via SSM (reports `not currently queryable` when stopped). |
| `gaming destroy` | `--yes`, `--retain-backups`, `--delete-backups` | Requires typing `DESTROY` (unless `--yes`). Cancels Spot request, terminates EC2, deletes root EBS, deletes project snapshots by default (`--delete-backups`), clears DuckDNS if dedicated, and runs `tofu destroy` on SG/IAM. `--retain-backups` keeps `manual-backup` snapshots (prompts for extra confirmation; snapshots remain chargeable). |

## VPN Commands

| Command | Description |
|---|---|
| `gaming vpn up` | Checks for local route conflicts, resolves DuckDNS A record, brings up `wg0`, and checks for a WireGuard handshake. |
| `gaming vpn down` | Disconnects only this project's `wg0` interface. |
| `gaming vpn refresh` | Re-resolves DuckDNS and updates the live `wg0` peer endpoint (`wg set`). |
| `gaming vpn status` | Shows `wg0` interface state, endpoint, handshake age, transfer counters, and DNS (never prints private keys). |
| `gaming vpn config` | Prints client config path, server VPN IP (`10.20.0.1`), and Sunshine Web UI URL (`https://10.20.0.1:47990`). |

## Operations, Backups & Version Lock

| Command | Options | Description |
|---|---|---|
| `gaming doctor` | `--local`, `--aws`, `--remote`, `--client` | Runs health and security checks across all layers or a single scope (`--local` offline, `--aws` read-only AWS, `--remote` via SSM, `--client` local `wg0` + VPN Web UI reachability). |
| `gaming logs` | — | Shows redacted local CLI logs plus remote cloud-init/provisioner/WireGuard/NVIDIA/Sunshine logs via SSM (falls back to EC2 console output if SSM is offline). |
| `gaming backup list` | — | Lists manual EBS snapshots tagged with your `ProjectId`. |
| `gaming backup create` | `--yes` | Requires the instance to be `stopped`; creates one tagged manual root-volume snapshot and waits for completion. |
| `gaming versions show` | — | Prints `~/.local/share/cloud-gaming/versions.lock.toml` and checks remote package drift via SSM if running. |
| `gaming versions refresh` | `--yes` | Resolves the Canonical AMI from AWS SSM for the configured `aws.region` & `instance.os_release`, fetches the Sunshine `.deb` SHA-256, shows the diff against the current lockfile, and asks confirmation before writing (creates **no** AWS resources). |

## Environment Overrides

- `CLOUD_GAMING_CONFIG`: Override config path (default `~/.config/gaming/config.toml`).
- `CLOUD_GAMING_STATE_DIR`: Override state directory (default `~/.local/share/cloud-gaming`).
- `CLOUD_GAMING_NVIDIA_PKG`: Override NVIDIA driver package name during `versions refresh` (default `nvidia-driver-550`).
- `CLOUD_GAMING_NVIDIA_VER`: Override exact NVIDIA driver version during `versions refresh` (default `550.120-0ubuntu0.24.04.1`).
- `CLOUD_GAMING_SUNSHINE_VER`: Override Sunshine release tag during `versions refresh` (default `v2025.628.4510`).
- `CLOUD_GAMING_SUNSHINE_URL` / `CLOUD_GAMING_SUNSHINE_SHA`: Override Sunshine `.deb` URL and SHA-256 during `versions refresh`.

