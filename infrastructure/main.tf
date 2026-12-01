# OpenTofu manages ONLY supporting IAM and security-group resources.
# Spot requests, EC2 instances, and root EBS volumes are owned exclusively by AWS CLI scripts.

data "aws_iam_policy_document" "ec2_assume_role" {
  statement {
    sid     = "AllowEC2AssumeRole"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "gaming_ssm" {
  name_prefix        = "cloud-gaming-ssm-"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume_role.json
  description        = "Minimal EC2 instance role for cloud-gaming SSM Run Command administration."

  tags = {
    Name = "cloud-gaming-ssm-${substr(var.project_id, 0, 8)}"
    Role = "instance-role"
  }
}

resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.gaming_ssm.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "gaming_ssm" {
  name_prefix = "cloud-gaming-ssm-"
  role        = aws_iam_role.gaming_ssm.name

  tags = {
    Name = "cloud-gaming-ssm-${substr(var.project_id, 0, 8)}"
    Role = "instance-role"
  }
}

