# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

terraform {
  required_version = ">= 1.5"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.70" # aws_cloudwatch_log_data_protection_policy (4.5x+). 기본 provider 상속 — 로그 그룹과 같은 리전.
    }
  }
}
