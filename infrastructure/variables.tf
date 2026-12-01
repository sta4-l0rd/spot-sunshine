variable "aws_region" {
  description = "AWS region where the gaming instance and supporting resources live."
  type        = string
}

variable "aws_profile" {
  description = "Optional AWS CLI profile name."
  type        = string
  default     = ""
}

variable "project_id" {
  description = "Stable UUID identifying this cloud-gaming installation."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", var.project_id))
    error_message = "project_id must be a valid UUID."
  }
}

variable "environment" {
  description = "Deployment environment tag."
  type        = string
  default     = "personal"
}

variable "vpc_id" {
  description = "Existing VPC ID where the dedicated security group is created."
  type        = string

  validation {
    condition     = can(regex("^vpc-[0-9a-fA-F]+$", var.vpc_id))
    error_message = "vpc_id must be a valid AWS VPC ID."
  }
}

variable "wireguard_source_ipv4" {
  description = "Allowed IPv4 CIDR for WireGuard UDP 51820 ingress."
  type        = string
  default     = "0.0.0.0/0"

  validation {
    condition     = can(cidrhost(var.wireguard_source_ipv4, 0)) && !can(regex(":", var.wireguard_source_ipv4))
    error_message = "wireguard_source_ipv4 must be a valid IPv4 CIDR."
  }
}

variable "wireguard_port" {
  description = "Public WireGuard UDP port. Fixed to 51820 by security policy."
  type        = number
  default     = 51820

  validation {
    condition     = var.wireguard_port == 51820
    error_message = "wireguard_port is fixed to 51820 to prevent unintended public exposure."
  }
}

