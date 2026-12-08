# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

output "trail_arn" {
  value = aws_cloudtrail.audit.arn
}

output "trail_name" {
  value = aws_cloudtrail.audit.name
}

output "audit_bucket_name" {
  value = aws_s3_bucket.audit.id
}

output "audit_bucket_arn" {
  value = aws_s3_bucket.audit.arn
}

output "trail_s3_prefix" {
  description = "trail 객체 루트(Athena LOCATION 조립용): s3://<bucket>/<prefix>/AWSLogs/<account>/CloudTrail/"
  value       = "s3://${aws_s3_bucket.audit.id}/${local.trail_prefix}AWSLogs/${data.aws_caller_identity.current.account_id}/CloudTrail/"
}

output "athena_workgroup_name" {
  value = var.enable_athena ? aws_athena_workgroup.audit[0].name : null
}

output "athena_results_location" {
  value = var.enable_athena ? "s3://${aws_s3_bucket.audit.id}/${var.athena_results_prefix}/" : null
}
