output "region" { value = var.region }
output "cluster" { value = module.gateway.cluster_name }
output "service" { value = module.gateway.service_name }
output "acquirer_service" { value = aws_ecs_service.acquirer.name }
output "nlb_dns_name" { value = module.gateway.nlb_dns_name }
output "ecr_repository_url" { value = aws_ecr_repository.gateway.repository_url }
output "ca_pem" { value = tls_self_signed_cert.ca.cert_pem }
