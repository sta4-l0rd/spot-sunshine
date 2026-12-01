# IAM Permissions & Least-Privilege Policy

See [infrastructure/iam-operator-policy.example.json](../infrastructure/iam-operator-policy.example.json) for a ready-to-review operator policy template.

## Permission Checklist by Actor

| Actor | Permissions | Scope / Guardrail |
|---|---|---|
| **Local Operator (OpenTofu)** | `ec2:CreateSecurityGroup`, `DeleteSecurityGroup`, `Authorize/RevokeSecurityGroup*`, `Create/DeleteTags`; `iam:Create/Delete/GetRole`, `Attach/DetachRolePolicy`, `Create/Delete/GetInstanceProfile`, `Add/RemoveRoleFromInstanceProfile`, `TagRole/InstanceProfile` | Dedicated SG & `cloud-gaming-ssm-*` role/profile only |
| **Local Operator (AWS CLI)** | `ec2:Describe*` (discovery), `ec2:RunInstances`, `StartInstances`, `StopInstances`, `TerminateInstances`, `CancelSpotInstanceRequests`, `DeleteVolume`, `Create/DeleteSnapshot`, `GetConsoleOutput`, `iam:PassRole`, `ssm:SendCommand`, `ssm:GetCommandInvocation`, `ssm:DescribeInstanceInformation`, `ssm:GetParameter` | `ec2:ResourceTag/ProjectId` conditions on lifecycle/delete; `iam:PassedToService=ec2.amazonaws.com` on `cloud-gaming-ssm-*` only |
| **EC2 Instance Role** | AWS-managed `AmazonSSMManagedInstanceCore` | Allows SSM Agent outbound HTTPS 443 control channel only; zero EC2/IAM/S3 admin access |

## Why `Resource: "*"` Appears on Certain Actions

AWS EC2 `Describe*` actions (`DescribeInstances`, `DescribeSpotInstanceRequests`, `DescribeVolumes`, `DescribeSubnets`, `DescribeSecurityGroups`, `DescribeImages`, `GetConsoleOutput`, `ssm:DescribeInstanceInformation`, `ssm:GetCommandInvocation`) do not support resource-level ARN scoping in IAM. As defense-in-depth, the CLI filters and verifies exact `ProjectId=<uuid>` tags and local state IDs before performing any mutating or destructive call.

## One-Time Spot Service-Linked Role Prerequisite

If your AWS account has never launched a Spot instance, AWS requires the service-linked role `AWSServiceRoleForEC2Spot`. Create it once beforehand (`aws iam create-service-linked-role --aws-service-name spot.amazonaws.com`). Never delete this role during `gaming destroy`, as it is account-wide.

## Pre-Flight Permission Testing

Use IAM Policy Simulator before provisioning:

```bash
aws iam simulate-principal-policy \
  --policy-source-arn "<YOUR_OPERATOR_USER_OR_ROLE_ARN>" \
  --action-names ec2:RunInstances ec2:StartInstances ec2:StopInstances ec2:CancelSpotInstanceRequests ec2:DeleteVolume ssm:SendCommand
```

