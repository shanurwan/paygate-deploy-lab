variable "environment" {
  description = "Must match the selected workspace."
  type        = string
}

variable "region" {
  type    = string
  default = "eu-central-1"
}

variable "state_bucket" { type = string }

variable "repository" {
  type    = string
  default = "shanurwan/paygate-deploy-lab"
}

variable "vpc_cidr" { type = string }

variable "client_cidrs" {
  description = "Who may open terminal sessions (POS clouds, terminal fleets)."
  type        = list(string)
}

variable "acquirer" {
  type = object({
    name      = string
    public_ip = string
    bgp_asn   = number
    cidrs     = list(string)
    routing   = optional(string, "bgp")
  })
}

variable "acquirer_url" { type = string }
variable "gateway_domain" { type = string }

variable "image_tag" {
  type    = string
  default = "bootstrap"
}

variable "desired_count" {
  type    = number
  default = 3
}

variable "emulator" {
  type    = bool
  default = false
}
