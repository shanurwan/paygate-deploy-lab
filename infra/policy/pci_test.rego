package main

import rego.v1

plan(rs) := {"planned_values": {"root_module": {"resources": rs}}}

test_unencrypted_log_group_denied if {
	some msg in deny with input as plan([{"address": "aws_cloudwatch_log_group.x", "type": "aws_cloudwatch_log_group", "values": {"retention_in_days": 30}}])
		with data.waivers as []
	contains(msg, "ENC-LOG")
}

test_short_retention_denied if {
	count([m | some m in deny; contains(m, "LOG-RET")]) == 1 with input as plan([{"address": "aws_cloudwatch_log_group.x", "type": "aws_cloudwatch_log_group", "values": {"retention_in_days": 30, "kms_key_id": "k"}}])
		with data.waivers as []
}

test_ssh_from_internet_denied if {
	some msg in deny with input as plan([{"address": "aws_security_group.x", "type": "aws_security_group", "values": {"ingress": [{"from_port": 22, "to_port": 22, "cidr_blocks": ["0.0.0.0/0"]}]}}])
		with data.waivers as []
	contains(msg, "NET-IN")
}

test_https_from_internet_allowed if {
	count(deny) == 0 with input as plan([{"address": "aws_security_group.x", "type": "aws_security_group", "values": {"ingress": [{"from_port": 443, "to_port": 443, "cidr_blocks": ["0.0.0.0/0"]}]}}])
		with data.waivers as []
}

test_forced_connection_termination_denied if {
	some msg in deny with input as plan([{"address": "aws_lb_target_group.x", "type": "aws_lb_target_group", "values": {"protocol": "TCP", "connection_termination": true}}])
		with data.waivers as []
	contains(msg, "DRAIN")
}

test_iam_user_denied if {
	some msg in deny with input as plan([{"address": "aws_iam_user.ci", "type": "aws_iam_user", "values": {}}])
		with data.waivers as []
	contains(msg, "IAM-USER")
}

test_wildcard_oidc_trust_denied if {
	some msg in deny with input as plan([{"address": "aws_iam_role.ci", "type": "aws_iam_role", "values": {"assume_role_policy": "{\"Principal\":{\"Federated\":\"token.actions.githubusercontent.com\"},\"Condition\":{\"StringLike\":{\"sub\":\"repo:org/*\"}}}"}}])
		with data.waivers as []
	contains(msg, "OIDC-SUB")
}

test_valid_waiver_suppresses if {
	count(deny) == 0 with input as plan([{"address": "aws_iam_user.ci", "type": "aws_iam_user", "values": {}}])
		with data.waivers as [{"rule": "IAM-USER", "address": "aws_iam_user.ci", "owner": "platform", "reason": "test", "expires": "2099-01-01"}]
}

test_expired_waiver_does_not_suppress if {
	count(deny) == 1 with input as plan([{"address": "aws_iam_user.ci", "type": "aws_iam_user", "values": {}}])
		with data.waivers as [{"rule": "IAM-USER", "address": "aws_iam_user.ci", "owner": "platform", "reason": "test", "expires": "2020-01-01"}]
}
