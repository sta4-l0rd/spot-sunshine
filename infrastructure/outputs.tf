output "security_group_id" {
  description = "ID of the dedicated cloud-gaming security group."
  value       = aws_security_group.gaming.id
}

output "iam_role_name" {
  description = "Name of the EC2 SSM IAM role."
  value       = aws_iam_role.gaming_ssm.name
}

output "iam_role_arn" {
  description = "ARN of the EC2 SSM IAM role."
  value       = aws_iam_role.gaming_ssm.arn
}

output "instance_profile_name" {
  description = "Name of the EC2 instance profile."
  value       = aws_iam_instance_profile.gaming_ssm.name
}

output "instance_profile_arn" {
  description = "ARN of the EC2 instance profile."
  value       = aws_iam_instance_profile.gaming_ssm.arn
}

