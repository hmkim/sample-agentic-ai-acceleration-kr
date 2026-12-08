# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

output "guardrail_id" {
  value = aws_bedrock_guardrail.this.guardrail_id
}

output "guardrail_arn" {
  description = "버전 없는 ARN — IRSA ApplyGuardrail 리소스, gateway-proxy GUARDRAIL_ID 의 짝"
  value       = aws_bedrock_guardrail.this.guardrail_arn
}

output "guardrail_version" {
  description = "숫자 버전 — gateway-proxy GUARDRAIL_VERSION"
  value       = aws_bedrock_guardrail_version.this.version
}

output "guardrail_version_arn" {
  description = "<arn>:<version> — IAM 조건키 bedrock:GuardrailIdentifier 값(A6)"
  value       = "${aws_bedrock_guardrail.this.guardrail_arn}:${aws_bedrock_guardrail_version.this.version}"
}

output "regex_names" {
  value = keys(local.regex_patterns)
}
