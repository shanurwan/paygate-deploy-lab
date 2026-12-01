# VPC for the gateway: public subnets for the load balancer, private subnets for
# tasks, and a site-to-site IPsec VPN (BGP or static routes) to the acquirer host. Only the
# private subnets learn the acquirer routes; flow logs record every accepted
# and rejected connection (PCI DSS 10.2).
terraform {
  required_providers { aws = { source = "hashicorp/aws", version = ">= 6.0" } }
}

data "aws_availability_zones" "this" { state = "available" }

locals {
  azs = slice(data.aws_availability_zones.this.names, 0, 2)
}

resource "aws_vpc" "this" {
  cidr_block           = var.cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = var.name }
}

resource "aws_subnet" "public" {
  count             = 2
  vpc_id            = aws_vpc.this.id
  availability_zone = local.azs[count.index]
  cidr_block        = cidrsubnet(var.cidr, 4, count.index)
  tags              = { Name = "${var.name}-public-${local.azs[count.index]}", tier = "public" }
}

resource "aws_subnet" "private" {
  count             = 2
  vpc_id            = aws_vpc.this.id
  availability_zone = local.azs[count.index]
  cidr_block        = cidrsubnet(var.cidr, 4, count.index + 8)
  tags              = { Name = "${var.name}-private-${local.azs[count.index]}", tier = "private" }
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id
}

resource "aws_eip" "nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "this" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public[0].id
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.this.id
  }
}

resource "aws_route_table_association" "public" {
  count          = 2
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# All routes are separate aws_route resources: mixing inline routes with
# aws_route on the same table makes every plan rewrite the table.
resource "aws_route_table" "private" {
  vpc_id = aws_vpc.this.id
}

resource "aws_route" "private_default" {
  route_table_id         = aws_route_table.private.id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.this.id
}

resource "aws_route_table_association" "private" {
  count          = 2
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

# ---- IPsec to the acquirer ----

resource "aws_vpn_gateway" "this" {
  vpc_id = aws_vpc.this.id
  tags   = { Name = "${var.name}-vgw" }
}

resource "aws_customer_gateway" "acquirer" {
  bgp_asn    = var.acquirer.bgp_asn
  ip_address = var.acquirer.public_ip
  type       = "ipsec.1"
  tags       = { Name = "${var.name}-cgw-${var.acquirer.name}" }
}

resource "aws_vpn_connection" "acquirer" {
  vpn_gateway_id      = aws_vpn_gateway.this.id
  customer_gateway_id = aws_customer_gateway.acquirer.id
  type                = "ipsec.1"
  # bgp: both tunnels advertise routes, failover without a route change.
  # static: the acquirer's CIDRs are configured on the connection (below);
  # common when the acquirer's side does not run BGP.
  static_routes_only = var.acquirer.routing == "static"

  # IKEv2 only, AES-256 / SHA-256+, DH group 14+ (PCI DSS 4.2.1: strong cryptography in transit).
  tunnel1_ike_versions                 = ["ikev2"]
  tunnel1_phase1_encryption_algorithms = ["AES256", "AES256-GCM-16"]
  tunnel1_phase1_integrity_algorithms  = ["SHA2-256", "SHA2-384"]
  tunnel1_phase1_dh_group_numbers      = [14, 19, 20]
  tunnel1_phase2_encryption_algorithms = ["AES256", "AES256-GCM-16"]
  tunnel1_phase2_integrity_algorithms  = ["SHA2-256", "SHA2-384"]
  tunnel1_phase2_dh_group_numbers      = [14, 19, 20]
  tunnel2_ike_versions                 = ["ikev2"]
  tunnel2_phase1_encryption_algorithms = ["AES256", "AES256-GCM-16"]
  tunnel2_phase1_integrity_algorithms  = ["SHA2-256", "SHA2-384"]
  tunnel2_phase1_dh_group_numbers      = [14, 19, 20]
  tunnel2_phase2_encryption_algorithms = ["AES256", "AES256-GCM-16"]
  tunnel2_phase2_integrity_algorithms  = ["SHA2-256", "SHA2-384"]
  tunnel2_phase2_dh_group_numbers      = [14, 19, 20]

  tags = { Name = "${var.name}-vpn-${var.acquirer.name}" }
}

resource "aws_vpn_connection_route" "acquirer" {
  for_each               = var.acquirer.routing == "static" ? toset(var.acquirer.cidrs) : toset([])
  vpn_connection_id      = aws_vpn_connection.acquirer.id
  destination_cidr_block = each.value
}

# Only the private route table gets a path to the acquirer network; public
# subnets never do.
resource "aws_route" "private_to_acquirer" {
  for_each               = toset(var.acquirer.cidrs)
  route_table_id         = aws_route_table.private.id
  destination_cidr_block = each.value
  gateway_id             = aws_vpn_gateway.this.id
}

# ---- flow logs ----

resource "aws_cloudwatch_log_group" "flow" {
  name              = "/vpc/${var.name}/flow"
  retention_in_days = var.log_retention_days
  kms_key_id        = var.kms_key_arn
}

resource "aws_iam_role" "flow" {
  name = "${var.name}-flow-logs"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "vpc-flow-logs.amazonaws.com" } }]
  })
}

resource "aws_iam_role_policy" "flow" {
  role = aws_iam_role.flow.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
      Resource = "${aws_cloudwatch_log_group.flow.arn}:*"
    }]
  })
}

resource "aws_flow_log" "this" {
  vpc_id          = aws_vpc.this.id
  traffic_type    = "ALL"
  log_destination = aws_cloudwatch_log_group.flow.arn
  iam_role_arn    = aws_iam_role.flow.arn
}
