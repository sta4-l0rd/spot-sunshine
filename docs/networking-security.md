# Networking & Security Model

## Public Ingress Count: Exactly One Rule

The dedicated OpenTofu security group (`infrastructure/security.tf`) enforces:

- **Ingress:** 1 IPv4 rule — `UDP 51820` from `network.wireguard_source_ipv4` (default `0.0.0.0/0` to support laptop IP roaming; WireGuard authenticates cryptographically).
- **No IPv6:** `Ipv6AddressCount=0` on the instance ENI, no IPv6 SG rules, no DuckDNS AAAA record.
- **No public SSH (TCP 22), Sunshine, VNC, RDP, or HTTP/HTTPS.**
- **Egress:** Unrestricted IPv4 outbound so the instance can reach AWS SSM HTTPS 443, Ubuntu apt repositories, and Steam servers without NAT Gateway or VPC Endpoints.

## Host Firewall (`nftables`)

Configured in `cloud-init/scripts/configure-firewall.sh` (`/etc/nftables.conf`):

- `input` chain default policy: `drop`.
- Accepts `lo`, `established,related`, and ICMP/ICMPv6 diagnostics.
- Public interface accepts **only** `udp dport 51820`.
- `wg0` interface accepts TCP `22` (if SSH enabled) and configured Sunshine TCP/UDP ports **only** from `10.20.0.2/32`.
- `forward` chain default policy: `drop` (EC2 is never a NAT/VPN gateway).

## Service Binding

- **Sunshine:** `bind_address = 10.20.0.1`, `upnp = disabled`, `address_family = ipv4`. Verified in `health-check.sh` via `ss -tulnp`.
- **SSH (optional):** `ListenAddress 10.20.0.1`, `PermitRootLogin no`, `PasswordAuthentication no`, `After=wg-quick@wg0.service`. Only the `.pub` file is read and delivered via SSM.
- **IMDSv2:** `HttpTokens=required`, `HttpPutResponseHopLimit=1`.

