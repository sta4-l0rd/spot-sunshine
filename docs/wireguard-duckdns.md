# WireGuard & DuckDNS Design

## WireGuard Key & Tunnel Separation

- **Client private key:** Generated once locally (`~/.config/gaming/wg-client.key`, mode `0600`). Never leaves Arch Linux.
- **Server private key:** Generated on EC2 root EBS (`/etc/wireguard/server.key`, mode `0600`). Persists across `gaming pause`/`gaming start`, regenerated on fresh create after `gaming destroy`.
- **Key exchange:** Over AWS SSM Run Command (TLS 443), only public keys are exchanged.
- **Split tunnel:** Client `AllowedIPs = 10.20.0.1/32` routes only the gaming host over `wg0`. Before connecting, `helpers.config.check_local_route_conflict` verifies `10.20.0.0/24` does not overlap local LAN/VPN routes.

## DuckDNS Explicit IPv4 Updates

- Token stored locally in `~/.config/gaming/duckdns-token` (`0600` in `0700` dir). Never sent to EC2, cloud-init, OpenTofu, SSM, or logs.
- `helpers/duckdns.py` reads the token into memory and sends `https://www.duckdns.org/update?domains=<sub>&token=<tok>&ip=<EC2_IPV4>&verbose=true` — **always** supplying `ip=` explicitly so DuckDNS never records the laptop's IP.
- On `gaming pause` / `gaming destroy`, if `dedicated_hostname_confirmed = true` and `clear_on_pause` / `clear_on_destroy` is true, `clear=true` removes stale A and AAAA records.
- `gaming vpn refresh` resolves the current DuckDNS A record and updates the live `wg0` peer endpoint via `wg set wg0 peer <server_pub> endpoint <ip>:51820`.

