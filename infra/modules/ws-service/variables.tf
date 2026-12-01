variable "name" { type = string }
variable "image" { type = string }
variable "vpc_id" { type = string }
variable "vpc_cidr" { type = string }
variable "public_subnet_ids" { type = list(string) }
variable "private_subnet_ids" { type = list(string) }
variable "client_cidrs" { type = list(string) }
variable "acquirer_cidrs" { type = list(string) }
variable "acquirer_url" { type = string }
variable "certificate_arn" { type = string }
variable "kms_key_arn" { type = string }
variable "idempotency_table_name" { type = string }
variable "idempotency_table_arn" { type = string }

variable "desired_count" {
  type    = number
  default = 3
}

variable "cpu" {
  type    = number
  default = 512
}

variable "memory" {
  type    = number
  default = 1024
}

variable "deletion_protection" {
  type    = bool
  default = true
}

variable "drain_delay_seconds" {
  description = "Seconds the task keeps serving after SIGTERM while the NLB stops sending it new connections."
  type        = number
  default     = 10
}

variable "stop_timeout_seconds" {
  description = "Seconds between SIGTERM and SIGKILL. Must cover the drain delay plus the slowest acquirer authorisation."
  type        = number
  default     = 120
  validation {
    condition     = var.stop_timeout_seconds >= 30 && var.stop_timeout_seconds <= 120
    error_message = "Fargate allows up to 120 s; below 30 s an in-flight authorisation can be killed."
  }
}

variable "deregistration_delay_seconds" {
  type    = number
  default = 150
}

variable "drain" {
  description = "Graceful drain on SIGTERM. Off only to measure the baseline in the deploy drill."
  type        = bool
  default     = true
}

variable "acquirer_port" {
  type    = number
  default = 443
}

variable "assign_public_ip" {
  description = "Tasks in public subnets without a NAT gateway (sandbox only)."
  type        = bool
  default     = false
}

variable "cpu_architecture" {
  type    = string
  default = "ARM64"
}

variable "public_hostname" {
  description = "Hostname terminals connect to; defaults to the NLB DNS name."
  type        = string
  default     = null
}
