# One small, disposable AWS account for the deploy drill on the real thing:
# the same ws-service module the uat/prod roots use, on ECS Fargate behind a
# TLS Network Load Balancer, with a simulated acquirer next to it.
#
# Differences from uat/prod, all for cost and all deliberate:
#  - one account, no organisation (the org layout is tested in CI against an emulator);
#  - tasks in public subnets with public IPs instead of private subnets and a NAT gateway;
#  - the acquirer is a container in the VPC, not a partner behind an IPsec tunnel;
#  - a self-signed CA instead of a public certificate;
#  - local state, nothing protected from deletion: `drill/aws-down.sh` removes it all.
terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
    tls = { source = "hashicorp/tls", version = "~> 4.0" }
  }
}

provider "aws" {
  region = var.region
  default_tags {
    tags = {
      managed-by = "terraform"
      stack      = "sandbox"
      purpose    = "deploy-drill"
    }
  }
}

data "aws_caller_identity" "this" {}
data "aws_availability_zones" "this" { state = "available" }

locals {
  name = "paygate-sbx"
  azs  = slice(data.aws_availability_zones.this.names, 0, 2)
}

# ---- network: two public subnets, no NAT -----------------------------------

resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = local.name }
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id
}

resource "aws_subnet" "public" {
  count             = 2
  vpc_id            = aws_vpc.this.id
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, count.index)
  availability_zone = local.azs[count.index]
  tags              = { Name = "${local.name}-public-${local.azs[count.index]}" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id
}

resource "aws_route" "public_default" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.this.id
}

resource "aws_route_table_association" "public" {
  count          = 2
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# ---- encryption, idempotency table, image registry -------------------------

resource "aws_kms_key" "this" {
  description             = "${local.name} table, logs and images"
  enable_key_rotation     = true
  deletion_window_in_days = 7
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AccountAdmin"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.this.account_id}:root" }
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

module "idempotency" {
  source              = "../../modules/idempotency-table"
  name                = "${local.name}-payments-idempotency"
  kms_key_arn         = aws_kms_key.this.arn
  deletion_protection = false
}

resource "aws_ecr_repository" "gateway" {
  name                 = "${local.name}/gateway"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = true
  image_scanning_configuration {
    scan_on_push = true
  }
  encryption_configuration {
    encryption_type = "KMS"
    kms_key         = aws_kms_key.this.arn
  }
}

# ---- TLS: a private CA the load generator trusts ---------------------------

resource "tls_private_key" "ca" {
  algorithm   = "ECDSA"
  ecdsa_curve = "P256"
}

resource "tls_self_signed_cert" "ca" {
  private_key_pem       = tls_private_key.ca.private_key_pem
  is_ca_certificate     = true
  validity_period_hours = 24 * 30
  allowed_uses          = ["cert_signing", "crl_signing"]
  subject {
    common_name  = "${local.name} drill CA"
    organization = "paygate-deploy-lab"
  }
}

resource "tls_private_key" "server" {
  algorithm = "RSA" # NLB TLS listeners take RSA 2048 or ECDSA P-256/P-384 certificates
  rsa_bits  = 2048
}

resource "tls_cert_request" "server" {
  private_key_pem = tls_private_key.server.private_key_pem
  # Matches the NLB's own DNS name, which does not exist until the NLB does.
  dns_names = ["*.elb.${var.region}.amazonaws.com"]
  subject {
    common_name = "*.elb.${var.region}.amazonaws.com"
  }
}

resource "tls_locally_signed_cert" "server" {
  cert_request_pem      = tls_cert_request.server.cert_request_pem
  ca_private_key_pem    = tls_private_key.ca.private_key_pem
  ca_cert_pem           = tls_self_signed_cert.ca.cert_pem
  validity_period_hours = 24 * 30
  allowed_uses          = ["digital_signature", "key_encipherment", "server_auth"]
}

resource "aws_acm_certificate" "gateway" {
  private_key       = tls_private_key.server.private_key_pem
  certificate_body  = tls_locally_signed_cert.server.cert_pem
  certificate_chain = tls_self_signed_cert.ca.cert_pem
}

# ---- the gateway: the same module as uat/prod ------------------------------

module "gateway" {
  source                 = "../../modules/ws-service"
  name                   = local.name
  image                  = var.image
  vpc_id                 = aws_vpc.this.id
  vpc_cidr               = var.vpc_cidr
  public_subnet_ids      = aws_subnet.public[*].id
  private_subnet_ids     = aws_subnet.public[*].id
  assign_public_ip       = true
  client_cidrs           = [var.operator_cidr]
  acquirer_cidrs         = [var.vpc_cidr]
  acquirer_port          = 8081
  acquirer_url           = "http://acquirer.${local.name}.internal:8081"
  certificate_arn        = aws_acm_certificate.gateway.arn
  kms_key_arn            = aws_kms_key.this.arn
  idempotency_table_name = module.idempotency.name
  idempotency_table_arn  = module.idempotency.arn
  desired_count          = var.desired_count
  cpu                    = 256
  memory                 = 512
  drain                  = var.drain
  deletion_protection    = false
}

# ---- the simulated acquirer ------------------------------------------------
# One task, ledger in memory: it records every charge it receives, so the
# drill can count duplicate charges. Reachable from the gateway by private DNS
# and from the operator's address for the ledger.

resource "aws_service_discovery_private_dns_namespace" "this" {
  name = "${local.name}.internal"
  vpc  = aws_vpc.this.id
}

resource "aws_service_discovery_service" "acquirer" {
  name = "acquirer"
  dns_config {
    namespace_id   = aws_service_discovery_private_dns_namespace.this.id
    routing_policy = "MULTIVALUE"
    dns_records {
      type = "A"
      ttl  = 10
    }
  }
}

resource "aws_cloudwatch_log_group" "acquirer" {
  name              = "/ecs/${local.name}-acquirer"
  retention_in_days = 7
  kms_key_id        = aws_kms_key.this.arn
}

resource "aws_ecs_task_definition" "acquirer" {
  family                   = "${local.name}-acquirer"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = module.gateway.execution_role_arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "ARM64"
  }

  container_definitions = jsonencode([{
    name                   = "acquirer"
    image                  = var.image
    essential              = true
    entryPoint             = ["/usr/local/bin/acquirer"]
    readonlyRootFilesystem = true
    user                   = "65532:65532"
    portMappings           = [{ containerPort = 8081, protocol = "tcp" }]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.acquirer.name
        awslogs-region        = var.region
        awslogs-stream-prefix = "acquirer"
      }
    }
  }])
}

resource "aws_security_group" "acquirer" {
  name   = "${local.name}-acquirer"
  vpc_id = aws_vpc.this.id

  ingress {
    description     = "authorisations from the gateway"
    from_port       = 8081
    to_port         = 8081
    protocol        = "tcp"
    security_groups = [module.gateway.task_security_group_id]
  }

  ingress {
    description = "ledger reads from the operator running the drill"
    from_port   = 8081
    to_port     = 8081
    protocol    = "tcp"
    cidr_blocks = [var.operator_cidr]
  }

  egress {
    description = "image pull and logs"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_ecs_service" "acquirer" {
  name            = "${local.name}-acquirer"
  cluster         = module.gateway.cluster_arn
  task_definition = aws_ecs_task_definition.acquirer.arn
  desired_count   = 1
  launch_type     = "FARGATE"

  network_configuration {
    subnets          = [aws_subnet.public[0].id]
    security_groups  = [aws_security_group.acquirer.id]
    assign_public_ip = true
  }

  service_registries {
    registry_arn = aws_service_discovery_service.acquirer.arn
  }
}

# ---- a spending alarm ------------------------------------------------------

resource "aws_budgets_budget" "drill" {
  count        = var.alarm_email == "" ? 0 : 1
  name         = "${local.name}-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 66
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alarm_email]
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.alarm_email]
  }
}
