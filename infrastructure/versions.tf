terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Local backend only; no S3 bucket or DynamoDB lock table is created.
  # The CLI passes -backend-config="path=~/.local/share/cloud-gaming/tofu.tfstate"
  # so state never lives inside the Git repository.
  backend "local" {}
}

