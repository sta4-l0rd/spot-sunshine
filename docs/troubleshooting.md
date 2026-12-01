# Troubleshooting

## Spot Capacity Unavailable (`instance-stopped-no-capacity` or `InsufficientInstanceCapacity`)
- AWS Spot capacity for `g4dn.xlarge` in the selected AZ can temporarily run out.
- During `gaming start`, if an existing instance is in `instance-stopped-no-capacity`, wait for EC2 to restart it; do not issue manual `StartInstances`.
- Do not change AZ for an existing stopped instance (EBS volumes are AZ-scoped). For a brand-new deployment, update `aws.availability_zone` in `config.toml`.

## SSM Agent Offline
- Check `gaming logs` (falls back to `aws ec2 get-console-output` when SSM is offline).
- Verify the subnet has an Internet Gateway route (`0.0.0.0/0 -> igw-*`) and public IPv4 assignment (`MapPublicIpOnLaunch=true`).
- Never open public TCP 22 as a fallback.

## DuckDNS Stale or `KO`
- Ensure `~/.config/gaming/duckdns-token` is mode `0600` inside `0700` directory and contains only the token.
- Run `gaming vpn refresh` after DNS propagates, or verify via `getent ahostsv4 <hostname>`.

## WireGuard Handshake Missing
- Confirm `gaming status` shows the SG has UDP 51820 ingress and `wg0` is up on EC2.
- Check local route overlap (`python3 -m helpers.config check-routes`).
- Run `gaming vpn refresh` to update the active peer endpoint to the resolved EC2 IPv4.

## NVIDIA / Xorg / Black Desktop with Visible Cursor
- `health-check.sh` captures a test window on `:0` to detect cursor-only black screens.
- If `glxinfo -B` shows `llvmpipe` or LightDM sits on a greeter VT, inspect `/var/log/Xorg.0.log`, `/etc/X11/xorg.conf.d/10-headless-nvidia.conf`, and `/etc/lightdm/lightdm.conf.d/50-cloud-gaming.conf` via SSM or VPN SSH (`ssh gaming@10.20.0.1`).

## Sunshine / Audio Issues
- Verify Sunshine is bound only to `10.20.0.1` (`ss -tulnp | grep sunshine`).
- Verify `cloud_gaming_sink` exists (`sudo -u gaming XDG_RUNTIME_DIR=/run/user/$(id -u gaming) pactl list short sinks`).
- Add `10.20.0.1` manually in Moonlight (do not rely on mDNS over WireGuard).

