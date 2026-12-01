# Shared services: the image registry and the CI build role. Images are built
# once here and promoted to UAT, then production, by digest.
terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  backend "s3" {
    key          = "shared/terraform.tfstate"
    use_lockfile = true
    encrypt      = true
  }
}

variable "region" {
  type    = string
  default = "eu-central-1"
}
variable "repository" {
  type    = string
  default = "shanurwan/paygate-deploy-lab"
}
variable "state_bucket" { type = string }
variable "emulator" {
  type    = bool
  default = false
}

data "terraform_remote_state" "org" {
  backend = "s3"
  config = {
    bucket         = var.state_bucket
    key            = "org/terraform.tfstate"
    region         = var.region
    use_path_style = var.emulator
  }
}

locals {
  accounts = data.terraform_remote_state.org.outputs.account_ids
}

provider "aws" {
  region            = var.region
  s3_use_path_style = var.emulator
  max_retries       = var.emulator ? 1 : 25
  assume_role {
    role_arn = "arn:aws:iam::${local.accounts["shared"]}:role/OrganizationAccountAccessRole"
  }
  default_tags {
    tags = { managed-by = "terraform", stack = "shared" }
  }
}

resource "aws_kms_key" "ecr" {
  description         = "ECR image encryption"
  enable_key_rotation = true # PCI DSS 3.7.4: periodic key rotation
}

module "ecr" {
  source           = "../../modules/ecr"
  name             = "paygate/gateway"
  kms_key_arn      = aws_kms_key.ecr.arn
  pull_account_ids = [local.accounts["uat"], local.accounts["prod"]]
}

module "build_role" {
  source      = "../../modules/github-oidc"
  repository  = var.repository
  environment = "release"
  role_name   = "github-build"
  policy_json = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["ecr:GetAuthorizationToken"], Resource = "*" },
      {
        Effect = "Allow"
        Action = ["ecr:BatchCheckLayerAvailability", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart",
        "ecr:CompleteLayerUpload", "ecr:PutImage", "ecr:BatchGetImage", "ecr:DescribeImages", "ecr:DescribeImageScanFindings"]
        Resource = module.ecr.arn
      },
      { Effect = "Allow", Action = ["kms:GenerateDataKey", "kms:Decrypt"], Resource = aws_kms_key.ecr.arn },
    ]
  })
}

output "repository_url" { value = module.ecr.repository_url }
output "build_role_arn" { value = module.build_role.role_arn }
