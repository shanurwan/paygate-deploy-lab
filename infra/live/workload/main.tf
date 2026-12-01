# The payment gateway in one environment. Workspaces select the environment
# (uat, prod); each one deploys into its own AWS account from the org stack.
#
#   terraform workspace select uat && terraform apply -var-file=envs/uat.tfvars
terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  backend "s3" {
    key                  = "terraform.tfstate"
    workspace_key_prefix = "workload"
    use_lockfile         = true
    encrypt              = true
  }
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

data "terraform_remote_state" "shared" {
  backend = "s3"
  config = {
    bucket         = var.state_bucket
    key            = "shared/terraform.tfstate"
    region         = var.region
    use_path_style = var.emulator
  }
}

locals {
  env        = terraform.workspace
  account_id = data.terraform_remote_state.org.outputs.account_ids[local.env]
  name       = "paygate-${local.env}"
}

provider "aws" {
  region            = var.region
  s3_use_path_style = var.emulator
  max_retries       = var.emulator ? 1 : 25
  assume_role {
    role_arn = "arn:aws:iam::${local.account_id}:role/OrganizationAccountAccessRole"
  }
  default_tags {
    tags = {
      managed-by  = "terraform"
      stack       = "workload"
      environment = local.env
      pci-scope   = local.env == "prod" ? "cde" : "none"
    }
  }
}

resource "terraform_data" "workspace_guard" {
  lifecycle {
    precondition {
      condition     = contains(["uat", "prod"], terraform.workspace) && terraform.workspace == var.environment
      error_message = "Select the workspace that matches the tfvars file (terraform workspace select uat|prod)."
    }
  }
}

resource "aws_kms_key" "this" {
  description         = "${local.name} data, logs and table encryption"
  enable_key_rotation = true # PCI DSS 3.7.4
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AccountAdmin"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${local.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "CloudWatchLogs"
        Effect    = "Allow"
        Principal = { Service = "logs.${var.region}.amazonaws.com" }
        Action    = ["kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*", "kms:Describe*"]
        Resource  = "*"
      },
    ]
  })
}

module "network" {
  source      = "../../modules/network"
  name        = local.name
  cidr        = var.vpc_cidr
  acquirer    = var.acquirer
  kms_key_arn = aws_kms_key.this.arn
}

module "idempotency" {
  source              = "../../modules/idempotency-table"
  name                = "${local.name}-payments-idempotency"
  kms_key_arn         = aws_kms_key.this.arn
  deletion_protection = local.env == "prod"
}

resource "aws_acm_certificate" "gateway" {
  domain_name       = var.gateway_domain
  validation_method = "DNS"
  lifecycle {
    create_before_destroy = true
  }
}

module "gateway" {
  source                 = "../../modules/ws-service"
  name                   = local.name
  image                  = "${data.terraform_remote_state.shared.outputs.repository_url}:${var.image_tag}"
  vpc_id                 = module.network.vpc_id
  vpc_cidr               = var.vpc_cidr
  public_subnet_ids      = module.network.public_subnet_ids
  private_subnet_ids     = module.network.private_subnet_ids
  client_cidrs           = var.client_cidrs
  acquirer_cidrs         = var.acquirer.cidrs
  acquirer_url           = var.acquirer_url
  certificate_arn        = aws_acm_certificate.gateway.arn
  kms_key_arn            = aws_kms_key.this.arn
  idempotency_table_name = module.idempotency.name
  idempotency_table_arn  = module.idempotency.arn
  desired_count          = var.desired_count
  deletion_protection    = local.env == "prod"
}

# The deploy role can roll the service and nothing else.
module "deploy_role" {
  source      = "../../modules/github-oidc"
  repository  = var.repository
  environment = local.env
  role_name   = "github-deploy-${local.env}"
  policy_json = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["ecs:RegisterTaskDefinition", "ecs:DescribeTaskDefinition"]
        Resource = "*"
      },
      {
        Effect   = "Allow"
        Action   = ["ecs:UpdateService", "ecs:DescribeServices"]
        Resource = "arn:aws:ecs:${var.region}:${local.account_id}:service/${module.gateway.cluster_name}/${module.gateway.service_name}"
      },
      {
        Effect   = "Allow"
        Action   = "iam:PassRole"
        Resource = [module.gateway.task_role_arn, module.gateway.execution_role_arn]
      },
    ]
  })
}

output "environment" { value = local.env }
output "account_id" { value = local.account_id }
output "nlb_dns_name" { value = module.gateway.nlb_dns_name }
output "deploy_role_arn" { value = module.deploy_role.role_arn }
output "cluster" { value = module.gateway.cluster_name }
output "service" { value = module.gateway.service_name }
