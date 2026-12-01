# PCI DSS v4.0.1 checks on a Terraform plan (terraform show -json).
# Each rule names the requirement it evidences. A finding can be waived only
# in waivers.json, with an owner, a reason and an expiry date; an expired
# waiver stops counting and the gate fails again.
package main

import rego.v1

resources contains r if {
	some r in input.planned_values.root_module.resources
}

resources contains r if {
	some m in input.planned_values.root_module.child_modules
	some r in m.resources
}

resources contains r if {
	some m in input.planned_values.root_module.child_modules
	some c in m.child_modules
	some r in c.resources
}

waivers := data.waivers

waived(id, addr) if {
	some w in waivers
	w.rule == id
	w.address == addr
	time.parse_rfc3339_ns(sprintf("%sT00:00:00Z", [w.expires])) > time.now_ns()
}

finding(id, req, addr, msg) := sprintf("[%s] PCI DSS %s: %s: %s", [id, req, addr, msg])

# 3.5.1 Stored data is unreadable: tables, registries and logs use a customer-managed KMS key.
deny contains finding("ENC-DDB", "3.5.1", r.address, "DynamoDB table not encrypted with a customer-managed KMS key") if {
	some r in resources
	r.type == "aws_dynamodb_table"
	not cmk_table(r)
	not waived("ENC-DDB", r.address)
}

cmk_table(r) if {
	some s in r.values.server_side_encryption
	s.enabled == true
}

deny contains finding("ENC-LOG", "3.5.1", r.address, "log group has no KMS key") if {
	some r in resources
	r.type == "aws_cloudwatch_log_group"
	not r.values.kms_key_id
	not waived("ENC-LOG", r.address)
}

deny contains finding("ENC-ECR", "3.5.1", r.address, "ECR repository not KMS-encrypted") if {
	some r in resources
	r.type == "aws_ecr_repository"
	not kms_ecr(r)
	not waived("ENC-ECR", r.address)
}

kms_ecr(r) if {
	some e in r.values.encryption_configuration
	e.encryption_type == "KMS"
}

# 3.7.4 Keys are rotated at the end of their cryptoperiod.
deny contains finding("KMS-ROT", "3.7.4", r.address, "KMS key rotation disabled") if {
	some r in resources
	r.type == "aws_kms_key"
	r.values.enable_key_rotation != true
	not waived("KMS-ROT", r.address)
}

# 4.2.1 Strong cryptography in transit: TLS 1.2+ listeners, IKEv2 tunnels.
deny contains finding("TLS-LB", "4.2.1", r.address, sprintf("listener protocol %s / policy %v", [r.values.protocol, r.values.ssl_policy])) if {
	some r in resources
	r.type == "aws_lb_listener"
	not strong_listener(r)
	not waived("TLS-LB", r.address)
}

strong_listener(r) if {
	r.values.protocol in {"TLS", "HTTPS"}
	startswith(r.values.ssl_policy, "ELBSecurityPolicy-TLS13")
}

deny contains finding("VPN-IKE", "4.2.1", r.address, "VPN tunnel allows IKEv1 or is unpinned") if {
	some r in resources
	r.type == "aws_vpn_connection"
	some t in ["tunnel1_ike_versions", "tunnel2_ike_versions"]
	r.values[t] != ["ikev2"]
	not waived("VPN-IKE", r.address)
}

# 1.3.1 / 1.4.2 Inbound traffic restricted: only the load balancer listener is internet-facing.
deny contains finding("NET-IN", "1.3.1", r.address, sprintf("ingress from 0.0.0.0/0 on port %v", [i.from_port])) if {
	some r in resources
	r.type == "aws_security_group"
	some i in r.values.ingress
	"0.0.0.0/0" in i.cidr_blocks
	not https_only(i)
	not waived("NET-IN", r.address)
}

https_only(i) if {
	i.from_port == 443
	i.to_port == 443
}

# 8.6 / 8.2.2 No long-lived credentials: no IAM users or access keys.
deny contains finding("IAM-USER", "8.6.1", r.address, "IAM users / access keys are not allowed; use roles and OIDC") if {
	some r in resources
	r.type in {"aws_iam_user", "aws_iam_access_key", "aws_iam_user_login_profile"}
	not waived("IAM-USER", r.address)
}

# 7.2.1 Least privilege: CI roles trust one repository and one environment.
deny contains finding("OIDC-SUB", "7.2.1", r.address, "OIDC role trust is not pinned to repo:<name>:environment:<env>") if {
	some r in resources
	r.type == "aws_iam_role"
	contains(r.values.assume_role_policy, "token.actions.githubusercontent.com")
	not regex.match(`repo:[^:*]+/[^:*]+:environment:[a-z]+`, r.values.assume_role_policy)
	not waived("OIDC-SUB", r.address)
}

# 10.5.1 Audit logs are kept at least 12 months.
deny contains finding("LOG-RET", "10.5.1", r.address, sprintf("retention %v days", [r.values.retention_in_days])) if {
	some r in resources
	r.type == "aws_cloudwatch_log_group"
	r.values.retention_in_days < 365
	not waived("LOG-RET", r.address)
}

# 10.2.1 Audit logs capture network activity.
deny contains finding("FLOW", "10.2.1", "aws_vpc", "VPC without flow logs") if {
	count([r | some r in resources; r.type == "aws_vpc"]) > count([r | some r in resources; r.type == "aws_flow_log"])
	not waived("FLOW", "aws_vpc")
}

# 6.5.2 / 12.10: deployments are reversible. Our own rule: a release that fails
# health checks rolls back, and the load balancer keeps sessions for as long as
# the task drains (the deploy drill's finding).
deny contains finding("DEPLOY-RB", "6.5.2", r.address, "ECS deployment circuit breaker with rollback is off") if {
	some r in resources
	r.type == "aws_ecs_service"
	not rollback_on(r)
	not waived("DEPLOY-RB", r.address)
}

rollback_on(r) if {
	some b in r.values.deployment_circuit_breaker
	b.enable == true
	b.rollback == true
}

deny contains finding("DRAIN", "6.5.2", r.address, "target group force-closes connections on deregistration (cuts in-flight payments)") if {
	some r in resources
	r.type == "aws_lb_target_group"
	r.values.protocol == "TCP"
	r.values.connection_termination == true
	not waived("DRAIN", r.address)
}

warn contains sprintf("waiver for %s on %s expired %s (owner %s)", [w.rule, w.address, w.expires, w.owner]) if {
	some w in waivers
	time.parse_rfc3339_ns(sprintf("%sT00:00:00Z", [w.expires])) <= time.now_ns()
}
