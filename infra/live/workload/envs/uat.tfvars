environment    = "uat"
vpc_cidr       = "10.20.0.0/16"
client_cidrs   = ["0.0.0.0/0"]
gateway_domain = "gateway.uat.paygate.example"
acquirer_url   = "https://host.uat.acquirer.example"
desired_count  = 2
acquirer = {
  name      = "acquirer-test-host"
  public_ip = "198.51.100.10"
  bgp_asn   = 65010
  cidrs     = ["172.30.10.0/24"]
}
