# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

terraform {
  required_version = ">= 1.5"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # aws_cloudwatch_log_group.log_group_class(5.30+)·skip_destroy 를 쓴다. 형제 모듈과 같은 하한.
      version = ">= 5.70"
      # 기본 provider 상속(의도적): 로그 그룹은 Fargate Pod 와 같은 리전에 있어야 한다(logs VPCE 경로).
    }
  }
}
