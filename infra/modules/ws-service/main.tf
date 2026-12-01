# A long-lived WebSocket service (terminal payment sessions) on ECS Fargate
# behind a TLS Network Load Balancer, configured so a deploy never cuts a
# payment in flight:
#  - stop_timeout gives the task time to drain after SIGTERM;
#  - the target group keeps existing connections open (no forced termination)
#    for longer than the drain takes;
#  - the deployment circuit breaker rolls back a release that fails health checks.
# The numbers come from the deploy drill (see the README).
terraform {
  required_providers {
    aws = { source = "hashicorp/aws", version = ">= 6.0" }
  }
}

data "aws_region" "this" {}

resource "aws_cloudwatch_log_group" "this" {
  name              = "/ecs/${var.name}"
  retention_in_days = 365
  kms_key_id        = var.kms_key_arn
}

resource "aws_ecs_cluster" "this" {
  name = var.name
  setting {
    name  = "containerInsights"
    value = "enabled"
  }
}

data "aws_iam_policy_document" "ecs_tasks" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "execution" {
  name               = "${var.name}-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks.json
}

resource "aws_iam_role_policy_attachment" "execution" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_iam_role" "task" {
  name               = "${var.name}-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks.json
}

# Least privilege: the task can only read and write its own idempotency table.
data "aws_iam_policy_document" "task" {
  statement {
    actions   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:UpdateItem"]
    resources = [var.idempotency_table_arn]
  }
  statement {
    actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
    resources = [var.kms_key_arn]
  }
}

resource "aws_iam_role_policy" "task" {
  role   = aws_iam_role.task.id
  policy = data.aws_iam_policy_document.task.json
}

resource "aws_ecs_task_definition" "this" {
  family                   = var.name
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.cpu
  memory                   = var.memory
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  container_definitions = jsonencode([{
    name                   = "gateway"
    image                  = var.image
    essential              = true
    readonlyRootFilesystem = true
    user                   = "65532:65532"
    stopTimeout            = var.stop_timeout_seconds
    portMappings           = [{ containerPort = 8080, protocol = "tcp" }]
    environment = [
      { name = "DRAIN", value = var.drain ? "on" : "off" },
      { name = "DRAIN_DELAY", value = "${var.drain_delay_seconds}s" },
      { name = "DRAIN_TIMEOUT", value = "${var.stop_timeout_seconds - var.drain_delay_seconds - 5}s" },
      { name = "DYNAMODB_TABLE", value = var.idempotency_table_name },
      { name = "ACQUIRER_URL", value = var.acquirer_url },
      { name = "PUBLIC_WS_URL", value = "wss://${coalesce(var.public_hostname, aws_lb.this.dns_name)}/v1/ws" },
    ]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.this.name
        awslogs-region        = data.aws_region.this.region
        awslogs-stream-prefix = "gateway"
      }
    }
  }])
}

resource "aws_security_group" "lb" {
  name   = "${var.name}-nlb"
  vpc_id = var.vpc_id

  ingress {
    description = "TLS from terminals and POS clouds"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = var.client_cidrs
  }

  egress {
    description = "to tasks"
    from_port   = 8080
    to_port     = 8080
    protocol    = "tcp"
    cidr_blocks = [var.vpc_cidr]
  }
}

resource "aws_security_group" "task" {
  name   = "${var.name}-task"
  vpc_id = var.vpc_id

  ingress {
    description     = "from the NLB only"
    from_port       = 8080
    to_port         = 8080
    protocol        = "tcp"
    security_groups = [aws_security_group.lb.id]
  }

  egress {
    description = "acquirer over the IPsec tunnel"
    from_port   = var.acquirer_port
    to_port     = var.acquirer_port
    protocol    = "tcp"
    cidr_blocks = var.acquirer_cidrs
  }

  egress {
    description = "AWS APIs (DynamoDB, KMS, logs)"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_lb" "this" {
  name                             = var.name
  load_balancer_type               = "network"
  internal                         = false
  subnets                          = var.public_subnet_ids
  security_groups                  = [aws_security_group.lb.id]
  enable_cross_zone_load_balancing = true
  enable_deletion_protection       = var.deletion_protection
}

resource "aws_lb_target_group" "this" {
  name        = var.name
  port        = 8080
  protocol    = "TCP"
  target_type = "ip"
  vpc_id      = var.vpc_id

  # Keep established sessions open while the task drains, and for longer than
  # the drain itself, so the load balancer never cuts a payment the task is
  # still finishing.
  deregistration_delay   = var.deregistration_delay_seconds
  connection_termination = false

  health_check {
    protocol            = "HTTP"
    path                = "/readyz"
    interval            = 10
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }

  lifecycle {
    precondition {
      condition     = var.deregistration_delay_seconds >= var.stop_timeout_seconds
      error_message = "deregistration_delay must cover the task drain (stop_timeout), or the NLB cuts sessions the task is still finishing."
    }
  }
}

resource "aws_lb_listener" "tls" {
  load_balancer_arn = aws_lb.this.arn
  port              = 443
  protocol          = "TLS"
  certificate_arn   = var.certificate_arn
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06" # TLS 1.2+ only (PCI DSS 4.2.1)

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.this.arn
  }
}

resource "aws_ecs_service" "this" {
  name            = var.name
  cluster         = aws_ecs_cluster.this.id
  task_definition = aws_ecs_task_definition.this.arn
  desired_count   = var.desired_count
  launch_type     = "FARGATE"

  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200
  health_check_grace_period_seconds  = 30

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = var.private_subnet_ids
    security_groups  = [aws_security_group.task.id]
    assign_public_ip = var.assign_public_ip
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.this.arn
    container_name   = "gateway"
    container_port   = 8080
  }

  # The pipeline ships new images by registering task definition revisions.
  lifecycle {
    ignore_changes = [task_definition]
  }

  depends_on = [aws_lb_listener.tls]
}
