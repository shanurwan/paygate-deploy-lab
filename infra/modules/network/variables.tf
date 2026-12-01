variable "name" { type = string }
variable "cidr" { type = string }

variable "acquirer" {
  description = "Site-to-site VPN peer: the acquirer host's public IP, BGP ASN, the private CIDRs reachable through it, and how the tunnel learns them (bgp or static)."
  type = object({
    name      = string
    public_ip = string
    bgp_asn   = number
    cidrs     = list(string)
    routing   = optional(string, "bgp")
  })
  validation {
    condition     = contains(["bgp", "static"], var.acquirer.routing)
    error_message = "acquirer.routing is bgp or static."
  }
}

variable "kms_key_arn" { type = string }

variable "log_retention_days" {
  type    = number
  default = 365 # PCI DSS 10.5.1: keep audit logs at least 12 months
  validation {
    condition     = var.log_retention_days >= 365
    error_message = "Audit logs must be kept for at least 365 days (PCI DSS 10.5.1)."
  }
}
