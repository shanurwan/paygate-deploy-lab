environment    = "prod"
vpc_cidr       = "10.30.0.0/16"
client_cidrs   = ["0.0.0.0/0"]
gateway_domain = "gateway.paygate.example"
acquirer_url   = "https://host.acquirer.example"
desired_count  = 3
acquirer = {
  name      = "acquirer-prod-host"
  public_ip = "203.0.113.20"
  bgp_asn   = 65020
  cidrs     = ["172.31.20.0/24"]
}
