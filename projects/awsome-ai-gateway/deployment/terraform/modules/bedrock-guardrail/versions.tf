# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

terraform {
  required_version = ">= 1.5"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # aws_bedrock_guardrail / aws_bedrock_guardrail_version 은 5.5x 부터. 루트 핀(~> 5.70, lock 5.100.0)에서 동작.
      # ⚠️ 교차 리전(cross_region_config) · Standard 티어(content_policy_config.tier_config) 인자는 **6.6.0(2025-07-28)** 부터다.
      #    enable_cross_region = true 는 그 전까지 precondition 으로 거부된다(main.tf 주석의 6.6+ 스니펫 참고).
      version = ">= 5.70"
    }
  }
}
