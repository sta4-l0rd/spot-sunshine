# Dedicated security group with exactly ONE IPv4 ingress rule: UDP 51820 (WireGuard).
# No IPv6 ingress, no TCP 22, no Sunshine ports are permitted here.

resource "aws_security_group" "gaming" {
  name_prefix            = "cloud-gaming-wg-"
  description            = "Dedicated cloud-gaming SG: WireGuard UDP 51820 ingress only."
  vpc_id                 = var.vpc_id
  revoke_rules_on_delete = true

  tags = {
    Name = "cloud-gaming-wg-${substr(var.project_id, 0, 8)}"
    Role = "security-group"
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "wireguard_udp" {
  security_group_id = aws_security_group.gaming.id
  description       = "WireGuard VPN UDP 51820 only"
  ip_protocol       = "udp"
  from_port         = var.wireguard_port
  to_port           = var.wireguard_port
  cidr_ipv4         = var.wireguard_source_ipv4

  tags = {
    Name = "wireguard-udp-51820"
    Role = "security-group"
  }
}

# Outbound traffic remains unrestricted for OS/apt packages, Steam/games, DNS, NTP, and SSM HTTPS 443.
resource "aws_vpc_security_group_egress_rule" "all_outbound_ipv4" {
  security_group_id = aws_security_group.gaming.id
  description       = "Allow outbound IPv4 for SSM HTTPS 443, packages, and Steam"
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"

  tags = {
    Name = "outbound-ipv4-all"
    Role = "security-group"
  }
}

