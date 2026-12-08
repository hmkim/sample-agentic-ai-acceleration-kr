# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

terraform {
  required_version = ">= 1.5"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.70"
      # 기본 provider 상속(의도적): trail 의 홈 리전 = 게이트웨이 리전. multi-region trail 이라 다른 리전 이벤트도 여기로 온다.
    }
  }
}
