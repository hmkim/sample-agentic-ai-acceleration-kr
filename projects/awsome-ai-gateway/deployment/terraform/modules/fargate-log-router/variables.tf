# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

variable "cluster_name" {
  description = "EKS 클러스터 이름 — 로그 그룹 `/aws/eks/<cluster>/<ns>` 와 ConfigMap 주석에 쓴다"
  type        = string
}

variable "region" {
  description = "로그 그룹 리전(= 클러스터 리전). Fluent Bit cloudwatch_logs output 의 region"
  type        = string
}

variable "namespaces" {
  description = "로그를 전송할 네임스페이스 목록 = 로그 그룹 생성 목록 = Fluent Bit grep 허용 목록. 그 외 네임스페이스(idp·kube-system·external-secrets)는 전송되지 않는다."
  type        = list(string)
  validation {
    condition     = length(var.namespaces) > 0
    error_message = "namespaces 는 1개 이상이어야 합니다."
  }
}

variable "log_group_prefix" {
  description = "로그 그룹 이름 접두어. 최종 이름 = <prefix>/<cluster>/<ns>"
  type        = string
  default     = "/aws/eks"
}

variable "kms_key_arn" {
  description = "로그 그룹 암호화 CMK ARN(감사용 키). 키 정책에 logs.<region>.amazonaws.com 문장이 있어야 한다."
  type        = string
}

variable "log_group_class" {
  description = "STANDARD 또는 INFREQUENT_ACCESS(생성 뒤 변경 불가)"
  type        = string
  default     = "STANDARD"
  validation {
    condition     = contains(["STANDARD", "INFREQUENT_ACCESS"], var.log_group_class)
    error_message = "log_group_class 는 STANDARD 또는 INFREQUENT_ACCESS."
  }
}

variable "retention_in_days" {
  description = "로그 그룹 보존 일수(감사 로그 기준 365 권장)"
  type        = number
  default     = 365
}

variable "skip_destroy" {
  description = "true 면 모듈/토글 제거 시 로그 그룹을 상태에서만 떼고 AWS 에 남긴다(감사 데이터 보존)"
  type        = bool
  default     = true
}

variable "pod_execution_role_name" {
  description = "로그를 보낼 Fargate 프로파일의 pod execution role 이름(`aws eks describe-fargate-profile … --query fargateProfile.podExecutionRoleArn` 의 마지막 경로 요소). 이 역할에만 로그 그룹 쓰기 권한이 붙는다."
  type        = string
  validation {
    condition     = length(var.pod_execution_role_name) > 0 && !can(regex("^arn:", var.pod_execution_role_name))
    error_message = "pod_execution_role_name 은 비어 있지 않은 IAM 역할 **이름**(ARN 아님)이어야 합니다. 루트 tfvars app_log_pod_execution_role_name 을 채우세요."
  }
}

variable "log_stream_prefix" {
  description = "cloudwatch_logs output 의 log_stream_prefix. 스트림 이름 = <prefix><tag>(Pod·네임스페이스·컨테이너가 태그에 들어 있다)"
  type        = string
  default     = "pod-"
}

variable "flb_log_cw" {
  description = "Fluent Bit 프로세스 자체 로그를 CloudWatch(`<cluster>-fluent-bit-logs`)로 보낼지. 디버그용, 기본 false"
  type        = bool
  default     = false
}

variable "tags" {
  type    = map(string)
  default = {}
}
