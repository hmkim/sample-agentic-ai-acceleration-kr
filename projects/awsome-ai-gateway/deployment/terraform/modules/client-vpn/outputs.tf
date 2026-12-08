# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

output "endpoint_id" {
  value = aws_ec2_client_vpn_endpoint.this.id
}
output "endpoint_dns_name" {
  value = aws_ec2_client_vpn_endpoint.this.dns_name
}
output "authentication_type" {
  value = var.authentication_type
}
output "saml_provider_arn" {
  value = length(aws_iam_saml_provider.idp) > 0 ? aws_iam_saml_provider.idp[0].arn : null
}
output "security_group_id" {
  value = aws_security_group.this.id
}
output "log_group" {
  value = aws_cloudwatch_log_group.this.name
}
output "export_config_command" {
  description = "클라이언트 프로필(.ovpn) 내보내기"
  value       = "aws ec2 export-client-vpn-client-configuration --client-vpn-endpoint-id ${aws_ec2_client_vpn_endpoint.this.id} --output text > ${local.name}.ovpn"
}
