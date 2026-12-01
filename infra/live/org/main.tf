# Account structure. Production handles card data, so it sits in its own CDE
# organisational unit with the strictest guardrails; UAT and shared services
# stay outside the cardholder data environment (PCI DSS scope reduction).
terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  backend "s3" {
    key          = "org/terraform.tfstate"
    use_lockfile = true
    encrypt      = true
  }
}

provider "aws" {
  region            = var.region
  s3_use_path_style = var.emulator
  max_retries       = var.emulator ? 1 : 25
  default_tags {
    tags = { managed-by = "terraform", stack = "org" }
  }
}

resource "aws_organizations_organization" "this" {
  feature_set                   = "ALL"
  enabled_policy_types          = ["SERVICE_CONTROL_POLICY"]
  aws_service_access_principals = ["cloudtrail.amazonaws.com", "guardduty.amazonaws.com"]
}

locals {
  root_id = aws_organizations_organization.this.roots[0].id
  ous     = toset(["security", "shared", "workloads-non-cde", "workloads-cde"])
  accounts = {
    log-archive = "security"
    shared      = "shared"
    uat         = "workloads-non-cde"
    prod        = "workloads-cde"
  }
}

resource "aws_organizations_organizational_unit" "this" {
  for_each  = local.ous
  name      = each.key
  parent_id = local.root_id
}

resource "aws_organizations_account" "this" {
  for_each          = local.accounts
  name              = "paygate-${each.key}"
  email             = "aws+paygate-${each.key}@${var.email_domain}"
  parent_id         = aws_organizations_organizational_unit.this[each.value].id
  close_on_deletion = false
  lifecycle {
    prevent_destroy = false
    ignore_changes  = [role_name]
  }
}

# ---- guardrails ----

data "aws_iam_policy_document" "baseline" {
  statement {
    sid         = "DenyOutsideApprovedRegions"
    effect      = "Deny"
    not_actions = ["iam:*", "organizations:*", "sts:*", "support:*", "cloudfront:*", "route53:*", "budgets:*"]
    resources   = ["*"]
    condition {
      test     = "StringNotEquals"
      variable = "aws:RequestedRegion"
      values   = var.allowed_regions
    }
  }
  statement {
    sid       = "ProtectAuditTrail" # PCI DSS 10.3.2: protect audit logs from modification
    effect    = "Deny"
    actions   = ["cloudtrail:StopLogging", "cloudtrail:DeleteTrail", "cloudtrail:UpdateTrail", "cloudtrail:PutEventSelectors"]
    resources = ["*"]
  }
  statement {
    sid       = "StayInOrganization"
    effect    = "Deny"
    actions   = ["organizations:LeaveOrganization"]
    resources = ["*"]
  }
  statement {
    sid       = "NoRootUser"
    effect    = "Deny"
    actions   = ["*"]
    resources = ["*"]
    condition {
      test     = "StringLike"
      variable = "aws:PrincipalArn"
      values   = ["arn:aws:iam::*:root"]
    }
  }
}

data "aws_iam_policy_document" "cde" {
  statement {
    sid       = "NoLongLivedKeys" # PCI DSS 8.6: no static credentials in the CDE
    effect    = "Deny"
    actions   = ["iam:CreateAccessKey", "iam:CreateUser", "iam:CreateLoginProfile"]
    resources = ["*"]
  }
  statement {
    sid       = "NoUnencryptedStorage" # PCI DSS 3.5.1: stored data rendered unreadable
    effect    = "Deny"
    actions   = ["dynamodb:CreateTable"]
    resources = ["*"]
    condition {
      test     = "Null"
      variable = "dynamodb:SSEKMSKeyArn"
      values   = ["true"]
    }
  }
  statement {
    sid       = "NoPublicS3"
    effect    = "Deny"
    actions   = ["s3:PutBucketPublicAccessBlock", "s3:DeletePublicAccessBlock"]
    resources = ["*"]
    condition {
      test     = "StringNotEquals"
      variable = "aws:PrincipalTag/role"
      values   = ["platform-admin"]
    }
  }
}

resource "aws_organizations_policy" "baseline" {
  name    = "baseline-guardrails"
  type    = "SERVICE_CONTROL_POLICY"
  content = data.aws_iam_policy_document.baseline.json
  # SCPs can only be created once the organisation exists with SCPs enabled.
  depends_on = [aws_organizations_organization.this]
}

resource "aws_organizations_policy" "cde" {
  name    = "cde-guardrails"
  type    = "SERVICE_CONTROL_POLICY"
  content = data.aws_iam_policy_document.cde.json
  # SCPs can only be created once the organisation exists with SCPs enabled.
  depends_on = [aws_organizations_organization.this]
}

resource "aws_organizations_policy_attachment" "baseline" {
  for_each  = aws_organizations_organizational_unit.this
  policy_id = aws_organizations_policy.baseline.id
  target_id = each.value.id
}

resource "aws_organizations_policy_attachment" "cde" {
  policy_id = aws_organizations_policy.cde.id
  target_id = aws_organizations_organizational_unit.this["workloads-cde"].id
}

# ---- organisation-wide audit trail into the log-archive account ----

provider "aws" {
  alias             = "log_archive"
  region            = var.region
  s3_use_path_style = var.emulator
  max_retries       = var.emulator ? 1 : 25
  assume_role {
    role_arn = "arn:aws:iam::${aws_organizations_account.this["log-archive"].id}:role/OrganizationAccountAccessRole"
  }
}

resource "aws_s3_bucket" "trail" {
  provider      = aws.log_archive
  bucket        = "paygate-org-trail-${aws_organizations_account.this["log-archive"].id}"
  force_destroy = var.emulator
}

resource "aws_s3_bucket_versioning" "trail" {
  provider = aws.log_archive
  bucket   = aws_s3_bucket.trail.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_public_access_block" "trail" {
  provider                = aws.log_archive
  bucket                  = aws_s3_bucket.trail.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_policy" "trail" {
  provider = aws.log_archive
  bucket   = aws_s3_bucket.trail.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AclCheck"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "s3:GetBucketAcl"
        Resource  = aws_s3_bucket.trail.arn
      },
      {
        Sid       = "Write"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.trail.arn}/AWSLogs/*"
        Condition = { StringEquals = { "s3:x-amz-acl" = "bucket-owner-full-control" } }
      },
    ]
  })
}

resource "aws_cloudtrail" "org" {
  name                          = "org-trail"
  s3_bucket_name                = aws_s3_bucket.trail.id
  is_organization_trail         = true
  is_multi_region_trail         = true
  include_global_service_events = true
  enable_log_file_validation    = true # PCI DSS 10.3.4: detect tampering
  depends_on                    = [aws_s3_bucket_policy.trail]
}

output "account_ids" {
  value = { for k, a in aws_organizations_account.this : k => a.id }
}
