# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

output "log_group_names" {
  description = "네임스페이스 → 로그 그룹 이름"
  value       = { for ns, g in aws_cloudwatch_log_group.ns : ns => g.name }
}

output "log_group_arns" {
  description = "네임스페이스 → 로그 그룹 ARN(접미 `:*` 없음)"
  value       = { for ns, g in aws_cloudwatch_log_group.ns : ns => g.arn }
}

output "aws_logging_configmap_yaml" {
  description = "JumpBox 에서 `kubectl apply -f` 할 Namespace + ConfigMap YAML. 저장 사본: closed-network/k8s/aws-observability.yaml"
  value       = local.rendered_yaml
}

output "config_chars" {
  description = "Fluent Bit 설정 글자 수(EKS 한도 5,300)"
  value       = local.config_chars
}
