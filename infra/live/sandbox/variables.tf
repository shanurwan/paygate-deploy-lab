variable "region" {
  type    = string
  default = "ap-southeast-2"
}

variable "operator_cidr" {
  description = "The address the drill runs from (x.x.x.x/32): the only client allowed to reach the NLB and the acquirer ledger."
  type        = string
  validation {
    condition     = can(cidrhost(var.operator_cidr, 0)) && endswith(var.operator_cidr, "/32")
    error_message = "One /32 address."
  }
}

variable "image" {
  description = "Image by digest: <repository>@sha256:<digest>."
  type        = string
}

variable "vpc_cidr" {
  type    = string
  default = "10.60.0.0/16"
}

variable "desired_count" {
  type    = number
  default = 3
}

variable "drain" {
  description = "Initial drain setting; the drill switches it per run by registering a task definition revision."
  type        = bool
  default     = true
}

variable "alarm_email" {
  description = "Where budget alerts go. Empty skips the budget."
  type        = string
  default     = ""
}

variable "monthly_budget_usd" {
  type    = number
  default = 15
}
