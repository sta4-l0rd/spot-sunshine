# Cost Model (Qualitative)

This design avoids NAT Gateways, VPC Endpoints, Elastic IPs, S3 state buckets, DynamoDB tables, Load Balancers, and automatic snapshots/AMIs.

## Running
- **EC2 Spot compute (`g4dn.xlarge`):** Billed at current regional Spot price.
- **Root EBS (`150 GiB gp3` baseline):** Billed continuously at gp3 rate (no provisioned extra IOPS/throughput).
- **Public IPv4:** In-use automatically assigned public IPv4 billed per AWS VPC IPv4 pricing.
- **Internet data transfer out:** Streaming video/audio and outbound traffic billed per AWS regional rates.
- **SSM Run Command:** Included at no additional EC2 charge (no paid SSM features enabled).

## Stopped (`gaming pause`)
- **EC2 compute:** Stops (zero hourly compute charge).
- **Public IPv4:** Automatically released when stopped (no retained EIP charge).
- **Root EBS (`150 GiB gp3`):** Continues incurring EBS storage charges while retained.
- **Manual snapshots (if created):** Continue incurring snapshot storage charges until deleted.

## Destroyed (`gaming destroy`)
- **Default (`--delete-backups`):** Zero project-owned EC2 instances, EBS volumes, snapshots, AMIs, EIPs, security groups, or IAM roles/profiles remain.
- **With `--retain-backups`:** Compute is destroyed (`compute destroyed; backups retained`), and retained manual snapshots continue incurring snapshot storage charges until explicitly deleted.
- Note: Other unrelated resources in your AWS account outside this project's `ProjectId` remain unaffected.

