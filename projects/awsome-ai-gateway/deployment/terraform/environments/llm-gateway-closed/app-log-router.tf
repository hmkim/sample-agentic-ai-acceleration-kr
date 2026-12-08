# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# A1 — Fargate 앱 로그 영구화 (modules/fargate-log-router)
# ------------------------------------------------------------------------------
# 켜면: 로그 그룹 `/aws/eks/<cluster>/<ns>`(audit CMK, audit_log_retention_days, skip_destroy=retain_audit_data)
#       + `application` 프로파일 pod execution role 의 로그 쓰기 정책 + ConfigMap YAML output.
# 적용 순서: terraform apply -target=module.app_log_router -target=aws_kms_key.audit
#   → terraform output -raw aws_logging_configmap_yaml > closed-network/k8s/aws-observability.yaml
#   → (JumpBox) kubectl apply -f … → kubectl rollout restart deploy -n <ns>   (새 Pod 부터 전송)
# 끄면: 정책·ConfigMap 제거(ConfigMap 은 kubectl delete), 로그 그룹은 남는다(retain_audit_data).
# ==============================================================================

# 왜 module.eks 출력을 쓰지 않는가: `-target=module.app_log_router` 는 참조하는 module.eks 전체를 plan/apply 에
# 끌어들여, 관리형 우선 항목과 무관한 EKS 드리프트(예: public_access_cidrs)까지 같은 apply 에서 바뀐다.
# (조건식의 한쪽 가지에만 있어도 참조는 의존이 된다.) 그래서 프로파일 역할 이름은 tfvars
# `app_log_pod_execution_role_name` 에 고정한다 — 읽기 1회:
#   aws eks describe-fargate-profile --cluster-name <cluster> --fargate-profile-name application \
#     --query fargateProfile.podExecutionRoleArn --output text | awk -F/ '{print $NF}'
# eks-fargate 모듈 출력 `fargate_pod_execution_role_names["application"]` 은 같은 값이다(교차 확인용).
module "app_log_router" {
  count  = var.enable_app_log_router ? 1 : 0
  source = "../../modules/fargate-log-router"

  cluster_name      = local.cluster_name
  region            = var.aws_region
  namespaces        = local.app_log_namespaces
  kms_key_arn       = aws_kms_key.audit[0].arn
  log_group_class   = "STANDARD"
  retention_in_days = var.audit_log_retention_days
  skip_destroy      = var.retain_audit_data
  # 변수를 비우면 eks 모듈 출력(같은 값)을 쓴다. 이미 존재하는 클러스터에 -target 으로 먼저 적용할 때만 변수로 고정한다.
  pod_execution_role_name = var.app_log_pod_execution_role_name != "" ? var.app_log_pod_execution_role_name : module.eks.fargate_pod_execution_role_names["application"]

  tags = merge(var.tags, { Component = "A1-app-log-router" })
}

output "app_log_group_names" {
  description = "A1 네임스페이스 → 로그 그룹 이름(토글 OFF 면 빈 맵)"
  value       = var.enable_app_log_router ? module.app_log_router[0].log_group_names : {}
}

output "aws_logging_configmap_yaml" {
  description = "A1 ConfigMap YAML — `terraform output -raw aws_logging_configmap_yaml > closed-network/k8s/aws-observability.yaml`"
  value       = var.enable_app_log_router ? module.app_log_router[0].aws_logging_configmap_yaml : ""
}
