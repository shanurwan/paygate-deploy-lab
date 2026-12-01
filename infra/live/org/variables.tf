variable "region" {
  type    = string
  default = "eu-central-1"
}

variable "allowed_regions" {
  type    = list(string)
  default = ["eu-central-1", "eu-west-1", "ap-southeast-1"]
}

variable "email_domain" {
  type    = string
  default = "example.com"
}

variable "emulator" {
  description = "true when applying against an AWS emulator (Moto): path-style S3, disposable buckets."
  type        = bool
  default     = false
}
