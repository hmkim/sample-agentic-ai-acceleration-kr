# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

# ==============================================================================
# fargate-log-router — EKS Fargate 내장 로그 라우터(Fluent Bit) 를 CloudWatch Logs 로 연결하는 AWS 측 리소스
# ------------------------------------------------------------------------------
# 만드는 것
#  1. 네임스페이스별 로그 그룹 `/aws/eks/<cluster>/<ns>` — KMS CMK, 클래스, 보존, skip_destroy
#     (Fluent Bit 의 auto_create_group 에 맡기면 보존·KMS 없이 생성되므로 선생성한다)
#  2. 해당 Fargate 프로파일 pod execution role 에 로그 그룹 쓰기 정책(3 액션, 그룹 ARN 한정, CreateLogGroup 없음)
#  3. Kubernetes 측 `aws-observability/aws-logging` ConfigMap YAML(output) — EKS API 가 private-only 라
#     Terraform kubernetes provider 로 적용하지 않고 JumpBox 에서 kubectl apply 한다(설계 §1.2).
# 로그 라우터 제약(EKS 문서 fargate-logging): ConfigMap 이름·네임스페이스 고정, [FILTER]/[OUTPUT]/[PARSER] 만,
# 설정 ≤ 5,300자, 변경은 새 Pod 에만 적용(rollout restart 필요).
# ==============================================================================

locals {
  log_group_names = { for ns in var.namespaces : ns => "${var.log_group_prefix}/${var.cluster_name}/${ns}" }
  ns_regex        = "^(${join("|", var.namespaces)})$"

  # [FILTER] 1) CRI 포맷 분해 2) k8s 메타 + JSON 병합(structlog 필드 → 상위 키, Insights `filter event = ...`)
  #          3) 허용 네임스페이스만(grep) — 다른 네임스페이스는 여기서 탈락(이중 차단: 그 execution role 에는 logs 권한도 없다)
  filters_conf = <<-EOT
    [FILTER]
        Name parser
        Match *
        Key_name log
        Parser crio
    [FILTER]
        Name kubernetes
        Match kube.*
        Merge_Log On
        Keep_Log Off
        Buffer_Size 0
        Kube_Meta_Cache_TTL 300s
    [FILTER]
        Name grep
        Match kube.*
        Regex $kubernetes['namespace_name'] ${local.ns_regex}
  EOT

  # [OUTPUT] 네임스페이스별 1개. Fargate 태그 = kube.var.log.containers.<pod>_<ns>_<container>-<id>.log 이므로
  # Match 에 네임스페이스를 넣어 분기(rewrite_tag 불필요). auto_create_group false = 선생성 그룹만 쓴다.
  output_conf = join("\n", [for ns in var.namespaces : <<-EOT
    [OUTPUT]
        Name cloudwatch_logs
        Match kube.*_${ns}_*
        region ${var.region}
        log_group_name ${local.log_group_names[ns]}
        log_stream_prefix ${var.log_stream_prefix}
        auto_create_group false
  EOT
  ])

  # [PARSER] crio — AWS 예시 그대로
  parsers_conf = <<-EOT
    [PARSER]
        Name crio
        Format Regex
        Regex ^(?<time>[^ ]+) (?<stream>stdout|stderr) (?<logtag>P|F) (?<log>.*)$
        Time_Key time
        Time_Format %Y-%m-%dT%H:%M:%S.%L%z
  EOT

  config_chars = length(local.filters_conf) + length(local.output_conf) + length(local.parsers_conf)

  rendered_yaml = templatefile("${path.module}/templates/aws-logging.yaml.tftpl", {
    cluster_name = var.cluster_name
    flb_log_cw   = var.flb_log_cw ? "true" : "false"
    filters_conf = local.filters_conf
    output_conf  = local.output_conf
    parsers_conf = local.parsers_conf
  })
}

check "fargate_logging_config_size" {
  assert {
    condition     = local.config_chars <= 5300
    error_message = "Fargate 로그 라우터 설정(filters+output+parsers)이 ${local.config_chars}자 — EKS 한도 5,300자를 넘습니다. namespaces 를 줄이세요."
  }
}

# ─── 1. 로그 그룹(선생성) ───
resource "aws_cloudwatch_log_group" "ns" {
  for_each = local.log_group_names

  name              = each.value
  retention_in_days = var.retention_in_days
  kms_key_id        = var.kms_key_arn
  log_group_class   = var.log_group_class
  skip_destroy      = var.skip_destroy

  tags = merge(var.tags, { Name = each.value, Namespace = each.key })
}

# ─── 2. pod execution role → 로그 그룹 쓰기(스트림 생성·이벤트 적재·스트림 조회만) ───
data "aws_iam_policy_document" "fargate_logging" {
  statement {
    sid       = "FargateFluentBitToCloudWatch"
    effect    = "Allow"
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
    resources = [for g in aws_cloudwatch_log_group.ns : "${g.arn}:*"]
  }
}

resource "aws_iam_role_policy" "fargate_logging" {
  name   = "${var.cluster_name}-fargate-logging"
  role   = var.pod_execution_role_name
  policy = data.aws_iam_policy_document.fargate_logging.json
}
