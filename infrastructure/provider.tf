provider "aws" {
  region  = var.aws_region
  profile = var.aws_profile != "" ? var.aws_profile : null

  default_tags {
    tags = {
      Project     = "cloud-gaming"
      ProjectId   = var.project_id
      ManagedBy   = "gaming-cli"
      Environment = var.environment
    }
  }
}

