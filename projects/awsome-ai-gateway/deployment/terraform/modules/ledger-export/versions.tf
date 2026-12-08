# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

terraform {
  required_version = ">= 1.5"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.70" # aws_scheduler_schedule(4.5x+) 유니버설 타깃. 기본 provider 상속 — 클러스터·버킷과 같은 리전.
    }
  }
}
