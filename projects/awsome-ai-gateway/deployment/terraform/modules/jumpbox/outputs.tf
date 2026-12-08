# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

output "instance_id" {
  value = aws_instance.this.id
}

output "role_arn" {
  description = "JumpBox 인스턴스 역할 ARN (EKS access entry 에 cluster-admin 으로 매핑)"
  value       = aws_iam_role.this.arn
}

output "security_group_id" {
  value = aws_security_group.this.id
}

output "private_ip" {
  value = aws_instance.this.private_ip
}

output "ssm_session_command" {
  value = "aws ssm start-session --region ${var.aws_region} --target ${aws_instance.this.id}"
}
