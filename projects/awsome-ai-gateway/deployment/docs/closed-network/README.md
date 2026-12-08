# 폐쇄망(closed-network) 배포 가이드

인터넷으로 나가는 길을 막은 VPC 에 LLM Gateway 를 올리는 절차다. 일반 배포(`docs/eks-fargate/`)와 같은 모듈·차트를 쓰고,
아래를 더한다.

| 요건 | 구현 |
|---|---|
| 사용자는 사설 VPN 으로만 들어온다 | AWS Client VPN(split tunnel). 인증은 조직 IdP SAML(`federated`) 또는 상호 인증서(`certificate`) |
| 조직 계정으로 SSO, 역할 기반 접근 | 외부 OIDC IdP(Entra ID 등). `roles` 클레임의 `Claude_<team>` → 팀, `ClaudeAdmin` → 관리자 |
| 웹은 내부에서만, 암호화 | gateway / admin-ui / admin-api 모두 **internal ALB + HTTPS(ACM) 443**, HTTP 리스너 없음 |
| 나가는 트래픽은 도메인 허용목록 | AWS Network Firewall(TLS SNI / HTTP Host 허용목록, 나머지 drop + 로그) |
| AWS API 는 사설 경로 | Interface endpoint(ecr.api, ecr.dkr, logs, secretsmanager, kms, elasticloadbalancing, ec2, ssm, ssmmessages, ec2messages, eks, rds-data, bedrock, bedrock-runtime, sts) + S3 gateway |
| 운영 접근은 점프박스 한 곳 | SSM Session Manager 전용 EC2(인바운드 규칙 0, 공인 IP 없음) |
| EKS API 비공개 | 구축 중에만 운영자 `/32` 를 허용하고 마지막에 private-only(`eks_public_access_cidrs = []`) |
| 이미지는 사내 레지스트리 | 컨트롤러·보조 이미지를 ECR 사본으로 바꿔 쓴다(아래 2절) |
| 시크릿 중앙관리 | Secrets Manager + External Secrets Operator(엔드포인트 경유) |
| 로그를 S3 에 모아 조회 | ALB 액세스 로그, 방화벽 alert/flow, VPC Flow Logs → 로그 버킷 → Athena(`deployment/closed-network/athena/logs.sql`) |
| 감사·PII(선택) | 앱 로그 → CloudWatch Logs(Fargate 로그 라우터), CloudTrail + Athena 워크그룹, 로그 데이터 보호 정책, Bedrock 가드레일 리소스, 원장 내보내기, Data API 읽기 전용 역할, 예산 가드 |

파일:

| 경로 | 내용 |
|---|---|
| `terraform/environments/llm-gateway-closed/` | 환경 루트. 공통 변수는 `variables.tf`(dev 루트와 동일), 폐쇄망 변수는 `variables-closed.tf`, 예시 `terraform.tfvars.example` |
| `terraform/modules/{jumpbox,client-vpn,network-firewall,fargate-log-router,audit-trail,log-data-protection,bedrock-guardrail,ledger-export}` | 폐쇄망·감사 모듈 |
| `charts/llm-gateway/values-eks-fargate-closed.yaml` | 차트 값(도메인·ARN 은 `example.com` 자리표시) |
| `docs/closed-network/examples/closed-overrides.example.yaml` | 배포 자리 전용 덮어쓰기 예시(`EXTRA_VALUES_FILE`) |
| `scripts/install-eks.sh closed` | Helm 설치. 폐쇄망은 관측 스택을 기본으로 건너뛴다(`SKIP_OBSERVABILITY`) |
| `closed-network/test-idp/` | 테스트용 IdP(Keycloak) 매니페스트와 공개 위치(CloudFront) 루트. **실제 환경에는 필요 없다** |
| `closed-network/athena/logs.sql` | Athena 테이블 정의와 예시 쿼리 |
| `closed-network/checks/` | 점프박스 점검 스크립트(`smoke_from_jumpbox.sh`), 헤드리스 OIDC 로그인 도구(`kc_oidc.py`) |

---

## 1. 준비

- 도구: terraform ≥ 1.9, helm ≥ 3.14, kubectl(클러스터 minor 와 같은 버전), aws cli v2, jq, crane.
- Terraform state 버킷·락 테이블(`scripts/bootstrap-tfstate.sh`).
- ACM 인증서: 서비스 3개 호스트를 덮는 인증서 1개(예: `*.example.com`). Client VPN 서버 인증서. `certificate` 방식이면 클라이언트 루트 CA 도 ACM 에 import.
- 앱 이미지 7종을 ECR `llm-gateway/<service>` 에 올려 둔다(`docs/eks-fargate/04-helm-install.md` 1절).
- Secrets Manager `/llm-gateway/closed/app`, `/llm-gateway/closed/db`(`password`, `notification_worker_password`) 를 만든다(`docs/eks-fargate/03-secrets.md`). `/llm-gateway/closed/redis` 는 Terraform 이 만든 Valkey 토큰을 apply 뒤에 복사한다(4절).

## 2. 이미지 사본(사내 레지스트리)

Pod 는 인터넷 레지스트리에 닿지 못한다. 차트·모듈이 쓰는 외부 이미지를 먼저 ECR 로 복사한다. 태그는 chart 버전에서 읽는다.

```bash
helm repo add eks https://aws.github.io/eks-charts
helm repo add external-secrets https://charts.external-secrets.io
helm template x eks/aws-load-balancer-controller --version 3.5.0 --set clusterName=x | grep image:
helm template x external-secrets/external-secrets --version 2.11.0 --set webhook.create=false --set certController.create=false | grep image:
```

| 원본 | ECR 사본(예) | 쓰는 곳 |
|---|---|---|
| `public.ecr.aws/eks/aws-load-balancer-controller:v3.5.0` | `llm-gateway/mirror/aws-load-balancer-controller:v3.5.0` | tfvars `alb_controller_image_*` |
| `ghcr.io/external-secrets/external-secrets:v2.11.0` | `llm-gateway/mirror/external-secrets:v2.11.0` | tfvars `eso_image_*`(chart 2.x 는 controller 1개) |
| `docker.io/bitnami/kubectl@sha256:b29d8c1665b70817259ceecaea16ab27aab6368b48daf485d19436c809067492` | `llm-gateway/mirror/kubectl@sha256:b29d8c16…` | values `migration.waitForSecret.image` |
| `docker.io/otel/opentelemetry-collector-contrib:0.113.0` | `llm-gateway/mirror/opentelemetry-collector-contrib:0.113.0` | values `observability.otel.sidecarImage`(sidecar 모드일 때만) |

```bash
REG=123456789012.dkr.ecr.ap-northeast-2.amazonaws.com
aws ecr create-repository --repository-name llm-gateway/mirror/aws-load-balancer-controller --image-tag-mutability IMMUTABLE --image-scanning-configuration scanOnPush=true
aws ecr get-login-password --region ap-northeast-2 | crane auth login "$REG" --username AWS --password-stdin
crane copy public.ecr.aws/eks/aws-load-balancer-controller:v3.5.0 "$REG/llm-gateway/mirror/aws-load-balancer-controller:v3.5.0"
crane digest public.ecr.aws/eks/aws-load-balancer-controller:v3.5.0
crane digest "$REG/llm-gateway/mirror/aws-load-balancer-controller:v3.5.0"   # 두 digest 가 같아야 한다
```

관측 스택(kube-prometheus-stack, prometheus-adapter, otel-collector)은 외부 이미지를 여럿 당기므로 폐쇄망 기본값은 **설치하지 않음**이다.
values 가 HPA 를 끄고 replica 를 고정한다. 앱은 OTLP 수집기가 없다는 로그(`Failed to export traces …`)를 남기지만 동작에는 영향이 없다.
수집기를 쓰려면 이미지 사본을 만든 뒤 `SKIP_OBSERVABILITY=false` 로 설치한다.

## 3. Terraform — 단계별로 켠다

`terraform.tfvars.example` 을 `terraform.tfvars` 로 복사해 값을 채운다. 한 번에 다 켜지 말고 아래 순서로 apply 한다.

| 단계 | tfvars | 확인 |
|---|---|---|
| ① 기반 | `create_private_nat_gateway_route = true`, `enable_client_vpn = false`, `enable_network_firewall = false`, `eks_public_access_cidrs = ["<운영자 IP>/32"]` | ALB Controller·ESO Pod 가 ECR 사본으로 Running, 점프박스 SSM Online, 점프박스에서 `kubectl get nodes` |
| ② VPN·방화벽 생성 | `enable_client_vpn = true`, `enable_network_firewall = true` | Client VPN `available`, 방화벽 `READY / IN_SYNC` |
| ③ 경로 전환 | `create_private_nat_gateway_route = false`, `network_firewall_manage_default_routes = true` | private RT `0.0.0.0/0 → 방화벽 endpoint`, 허용 도메인만 통과 |
| ④ private-only | `eks_public_access_cidrs = []` | 바깥에서 `kubectl` 실패, 점프박스에서 성공 |

주의:

- ③ 은 첫 apply 가 `RouteAlreadyExists` 로 실패할 수 있다(같은 목적지 경로를 지우고 만드는 순서 경쟁). 다시 plan → apply 하면 된다. 그 사이 수십 초 동안 이그레스가 끊긴다.
- ④ 뒤에는 바깥에서 `terraform plan` 이 helm/kubernetes provider 때문에 클러스터에 닿지 못한다. 다시 바꿀 때는 운영자 `/32` 를 잠시 넣거나 VPC 안(점프박스·CI)에서 돌린다.
- 방화벽 허용목록 변경은 반영까지 1~2분 걸린다.
- 예산 가드(`enable_poc_budget_guard`)의 예산은 **계정 전체 Bedrock 비용**을 본다. 다른 Bedrock 워크로드가 있는 계정이면 만들자마자 한도를 넘어 Budget Action 이 실행된다. 그 경우 `poc_budget_action_approval_model = "MANUAL"` 로 두거나 한도를 계정 사용량에 맞춘다(AUTOMATIC 이면 게이트웨이 IRSA 역할에 Deny 가 붙어 Bedrock 호출이 전부 막힌다).
- 이전 배포에서 남긴 로그 그룹·감사 버킷·KMS 키를 다시 쓰려면 Terraform `import` 블록으로 첫 apply 에 함께 가져온다. 이 루트는 provider 설정이 클러스터 출력에 의존해 빈 state 에서 `terraform import` CLI 가 동작하지 않는다.

apply 뒤:

```bash
cd terraform/environments/llm-gateway-closed
aws eks update-kubeconfig --name llm-gateway-closed --alias llm-gateway-closed
# ClusterSecretStore (install-eks.sh 도 만든다)
kubectl get clustersecretstore aws-secrets-manager
# Redis AUTH 토큰을 앱 시크릿 경로로 복사 (값은 출력하지 않는다)
REDIS_ARN=$(terraform output -raw elasticache_auth_token_secret_arn)
aws secretsmanager put-secret-value --secret-id /llm-gateway/closed/redis \
  --secret-string "$(aws secretsmanager get-secret-value --secret-id "$REDIS_ARN" --query SecretString --output text | jq -Rc '{password: .}')"
# 앱 로그 라우터(enable_app_log_router = true 일 때) — 앱 설치 전에 적용
terraform output -raw aws_logging_configmap_yaml | kubectl apply -f -
```

## 4. 앱 설치

배포 자리 전용 파일(호스트, 인증서 ARN, IdP 주소, 이미지 태그)을 만든다: `examples/closed-overrides.example.yaml` 참고.

```bash
EXTRA_VALUES_FILE=/path/to/closed-overrides.yaml ./scripts/install-eks.sh closed
```

`install-eks.sh` 가 terraform output 에서 DB·Redis 주소, IRSA 역할, 이 클러스터의 RDS 마스터 시크릿(`database.external.masterPasswordRemoteKey`)을 넣는다.
설치 뒤 ALB 주소로 DNS 를 맞춘다(예: 사설 zone 또는 공개 zone 의 CNAME — ALB 가 internal 이라 사설 IP 로만 풀린다).

IdP 설정(Entra ID 기준):

| 항목 | 값 |
|---|---|
| 앱 등록 | public client(PKCE). 리디렉션: CLI loopback(`http://localhost:8090/callback`), 콘솔 `https://<admin host>/api/auth/callback` |
| App roles | `Claude_<team>` 또는 `Claude_<dept>_<team>`, 관리자 `ClaudeAdmin`. 관리자도 팀 역할이 하나 있어야 프로비저닝된다 |
| values | `adminApi.oidc.issuerUrl`, `adminApi.oidc.audience`, `adminApi.oidc.groupsClaim: roles`, `adminApi.oidc.adminUiClientId` = `adminUi.env.OIDC_CLIENT_ID` |
| 콘솔 SSO | `adminUiClientId` 를 채우면 admin-api 가 issuer JWKS 로 콘솔 토큰을 검증한다. DB `auth.admin_jwt_configs` 에 공개키를 넣을 필요가 없고 키 회전도 따라간다 |
| refresh token | CLI 는 `offline_access` 를 요청해야 refresh token 을 받는다 |
| 방화벽 | Pod 가 쓰는 IdP 호스트(Entra: `login.microsoftonline.com`)를 허용목록에 넣는다 |

첫 로그인 뒤 할 일: OIDC 로 자동 생성된 팀은 예산이 0 이라 첫 호출이 `429 team_budget_exceeded` 다. 관리자가 팀 예산을 정한다(콘솔 Budgets, 또는 `PUT /admin/budgets/team/<team_id>`).

## 5. 점검

점프박스에서(`aws ssm start-session --target <instance id>`):

```bash
GW_HOST=gw.example.com API_HOST=api.example.com ADMIN_HOST=admin.example.com \
ISSUER=https://login.microsoftonline.com/<tenant>/v2.0 CLIENT_ID=<client id> \
TOKEN_OK=<팀 역할 사용자 id_token> TOKEN_NOROLE=<역할 없는 사용자 id_token> TOKEN_ADMIN=<관리자 id_token> \
  ./closed-network/checks/smoke_from_jumpbox.sh
```

이그레스(점프박스): 허용 도메인은 응답, 그 외(예: `https://example.com`)는 timeout. 방화벽 alert 로그와 VPC Flow Logs 는 `athena/logs.sql` 의 테이블로 조회한다.
Bedrock 호출은 `bedrock-runtime` interface endpoint 로 가므로 방화벽 로그에 나타나지 않아야 한다.

IdP 장애 시 영향: 이미 받은 가상 키는 계속 동작하고, 새 로그인(교환)만 `503 IDP_UNAVAILABLE` 이다.

## 6. 기능 켜기 (가드레일 전달 · IAM 강제 · 파일 이름 기록 · 로그인 이벤트)

새 기능은 모두 기본 꺼짐이다. 이미지를 먼저 올리고(기능 OFF 로 회귀 확인) 하나씩 켠다. 값은 배포 자리 파일(`EXTRA_VALUES_FILE`)의 `gatewayProxy.env` 에 둔다.

### 6.1 Bedrock 가드레일 전달 (PII 익명화)

1. 가드레일 버전 준비. aws provider 5.x 의 `aws_bedrock_guardrail` 은 PII·정규식 항목의 `input_action`/`output_action` 을 선언하지 못한다(provider ≥ 6.8.0 에서 지원). 그대로 만든 버전은 **응답만** 마스킹하고 프롬프트는 원문으로 모델에 간다. provider 를 올리지 못하는 동안은 CLI 로 DRAFT 를 갱신하고 버전을 만든다:

   ```bash
   aws bedrock get-guardrail --region ap-northeast-2 --guardrail-identifier <GUARDRAIL_ID> --guardrail-version DRAFT --output json > draft.json
   # draft.json 의 piiEntities·regexes 각 항목에 inputAction/outputAction=ANONYMIZE, inputEnabled/outputEnabled=true 를 넣어
   # update-guardrail 요청(name, blockedInputMessaging, blockedOutputsMessaging, sensitiveInformationPolicyConfig, kmsKeyId)을 만든다
   aws bedrock update-guardrail --region ap-northeast-2 --cli-input-json file://update.json
   aws bedrock create-guardrail-version --region ap-northeast-2 --guardrail-identifier <GUARDRAIL_ID> --description "input+output ANONYMIZE"
   aws bedrock get-guardrail --region ap-northeast-2 --guardrail-identifier <GUARDRAIL_ID> --guardrail-version <N> \
     --query 'sensitiveInformationPolicy.piiEntities[].[type,inputAction,outputAction]'
   ```

   이 버전은 Terraform state 밖에 있다. 이후 Terraform 이 가드레일을 다시 갱신하면 DRAFT 의 inputAction 이 사라질 수 있으므로 게이트웨이와 IAM 은 **숫자 버전**으로 고정한다.
2. 게이트웨이 설정: `GUARDRAIL_ID=<GUARDRAIL_ID>`, `GUARDRAIL_VERSION=<N>`, `GUARDRAIL_MODE=latest_user`, `GUARDRAIL_STREAM_MODE=sync`, `GUARDRAIL_FAIL_MODE=closed`. 확인: 마지막 user 메시지의 주민등록번호·전화·이메일·이름·주소가 모델에는 `{KR_RRN}` `{PHONE}` `{EMAIL}` `{NAME}` `{ADDRESS}` 로만 간다(모델에게 되풀이시키면 토큰이 돌아온다). 응답 본문에 `amazon-bedrock-guardrailAction`/trace 키가 없다.
3. 그 **뒤에** IAM 강제: tfvars `enforce_guardrail_iam = true`, `enforce_guardrail_version = "<N>"` → apply. 게이트웨이 IRSA 역할의 Invoke* 가 `bedrock:GuardrailIdentifier = <guardrail ARN>:<N>` 일 때만 허용되고, 없으면 명시 Deny 다. 순서를 바꾸면(가드레일 env 없이 강제) 모든 Claude 호출이 403 이다. CountTokens 는 조건 없이 허용된다.

주의: 신용카드 식별자는 Luhn 검사를 통과하지 않는 16자리 숫자(예: `1234567890123456`)도 카드 번호로 보고 바꾼다. 업무 데이터에 16자리 상수가 흔하면 `CREDIT_DEBIT_CARD_NUMBER` 를 빼는 것을 검토한다.
범위 밖: 가드레일은 마지막 user 메시지 텍스트만 평가한다(`latest_user`). 도구 결과(`tool_result`)·첨부 문서 내용·이미지, OpenAI 형식 경로(`BEDROCK_RUNTIME_OPENAI`, Mantle)는 평가하지 않는다. IAM 강제의 Deny 는 OpenAI 모델 ARN 에도 걸리므로 그 경로를 쓰는 배포에서는 강제를 켜면 해당 호출이 막힌다.

### 6.2 요청별 파일 이름 기록

순서: DB 마이그레이션 0046(이미지 업그레이드 때 migration Job 이 적용) → 이미지 → `FILE_EVENT_LOGGING_ENABLED=true`.

- 기록 대상: 요청의 `document`(이름 = `title`)·`image` 블록(IN), 모델이 내보낸 `tool_use` 중 허용목록 도구(`Read`, `Write`, `Edit` 등)의 경로(OUT). 대화 이력에 다시 실려 온 `tool_use` 는 기록하지 않는다.
- 조회(ADMIN): `GET /admin/monitoring/files?start=<ISO8601>&kind=tool_write`, `GET /admin/monitoring/requests/<request_id>/files`. `request_id` 는 게이트웨이 응답 헤더 `x-request-id` 값이다(클라이언트가 보낸 값이 아니다).
- 끄면 행이 생기지 않고 요청은 그대로 처리된다. 잘못된 도구 인자(경로가 숫자·배열)는 건너뛰고 요청은 성공한다.
- 한계: 모델이 셸 도구(`Bash`)로 파일을 만들거나 고치면(`echo ... > file` 등) 허용목록에 없는 도구라 행이 남지 않는다. 같은 요청에서 `Write`/`Edit` 를 쓰면 기록된다. 어떤 도구가 쓰였는지는 Claude Code 화면의 도구 이름(`Write(...)`, `Edit(...)`, `Bash(...)`)으로 확인한다. 셸 명령 기록은 별도 기능이다.
- Claude Code 로 확인: VPN 에 붙은 PC 에서 게이트웨이 키로 Claude Code 를 실행해 파일 하나를 읽고 쓰게 한 뒤, 관리자 계정으로 `GET /admin/monitoring/files?start=<방금 전 시각>` 을 호출한다. `kind=tool_read`(`tool_name=Read`)와 `kind=tool_write`(`tool_name=Write` 또는 `Edit`, `size_bytes`·`sha256` 은 쓴 내용 기준) 행이 사용자·팀과 함께 보여야 한다.

### 6.3 로그인 이벤트 (`oidc.exchange`)

admin-api 가 교환마다 한 줄을 남긴다(결과 `ok`/`denied`/`error`, 사유, 이메일, sso_subject, 클라이언트 IP, `device_name`). 조회는 `docs/eks-fargate/07-cognito-onboarding.md` 의 Logs Insights 쿼리를 앱 로그 그룹에 그대로 쓴다. 토큰·가상 키는 줄에 들어가지 않는다.
로그 데이터 보호 정책은 일반 도메인의 이메일과 IP 를 가린다. 예약 TLD(`.test` 등) 주소는 관리형 이메일 식별자가 잡지 않으므로, 테스트 IdP 사용자는 실제 도메인 형식으로 만들어야 마스킹을 확인할 수 있다.

### 6.4 팀 예산

OIDC 로 처음 만들어진 팀은 예산이 0 이라 첫 호출이 `429 team_budget_exceeded` 다. 관리자가 팀마다 예산을 둔다:

```bash
curl -sS -X PUT "https://<api host>/admin/budgets/team/<TEAM_ID>" -H "Authorization: Bearer <ADMIN_ID_TOKEN>" \
  -H 'Content-Type: application/json' -d '{"max_budget_usd":20,"policy":"HARD_BLOCK"}'
```

### 단일 계정 배포: cross-account 역할 비우기

migration 은 `model.routing_profiles` 에 client 별 cross-account 역할 ARN(예시 계정 번호)을 넣는다. Bedrock 을 게이트웨이와 같은 계정에서만 쓰는 배포에는 그 역할이 없어서, gateway-proxy 가 Claude Code 요청마다 STS AssumeRole 을 시도했다가 실패한 뒤 같은 계정으로 폴백한다. 호출은 성공하지만 요청마다 경고 로그(`account_credentials_assume_failed`, `bedrock_xacct_resolve_failed_fallback_inaccount`)가 남는다.

`values-eks-fargate-closed.yaml` 은 `migration.singleAccount: true` 로 이를 막는다. migration Job 이 `alembic upgrade head` 뒤에 그 역할을 NULL 로 되돌린다. 이미 떠 있는 배포에서 처음 켰다면 gateway-proxy 의 라우팅 캐시(5분) 뒤에 반영된다. 이 값을 켠 뒤 `claude-code` 로 분류된 요청(User-Agent `claude-cli/...`)은 두 경고 로그 없이 200 으로 처리된다. `cowork` 프로파일은 Mantle 백엔드라 이 역할과 무관하게 Mantle 엔드포인트로 나가야 하며, 닫힌 망에서는 그 연결이 막혀 있으면 502 가 난다. 다른 계정의 Bedrock 을 쓰는 구성으로 바꿀 때는 이 값을 `false` 로 되돌리고 `docs/guides/IRSA-SETUP.md` 의 절차를 따른다.

## 7. 모델 호출이 처리되는 리전

`/v1/messages` 의 기본 별칭은 provider model id 가 `global.anthropic.*`(전역 교차 리전 추론 프로파일)라서, 서울 VPC 엔드포인트로 들어간 호출도 다른 리전에서 처리될 수 있다. 실제 처리 리전은 CloudTrail `InvokeModel` 이벤트의 `additionalEventData.inferenceRegion` 으로 확인하고, 게이트웨이의 `usage.usage_logs.bedrock_request_id` 와 CloudTrail `requestID` 로 요청을 맞춘다.

서울 리전 안에서만 처리하려면:
- `aws bedrock list-foundation-models --by-provider Anthropic --region ap-northeast-2` 에서 `inferenceTypesSupported` 에 `ON_DEMAND` 가 있는 모델만 쓸 수 있다. 그 모델 id(예: `anthropic.<model>`)를 provider model id 로 둔 별칭을 만든다. `INFERENCE_PROFILE` 만 있는 모델은 서울 전용으로는 쓸 수 없다(호출하면 `ValidationException`).
- 게이트웨이 IRSA 정책의 Invoke* 리소스를 `arn:aws:bedrock:ap-northeast-2::foundation-model/anthropic.claude-*` 로 줄이고 inference profile ARN 을 빼면, 프로파일 별칭은 IAM 에서 거부된다.
- 가드레일은 교차 리전 설정(`enable_guardrail_cross_region`)이 꺼져 있으면 배포 리전에서 평가된다.

## 8. 테스트용 IdP (선택)

조직 IdP 없이 검증할 때만 쓴다. Keycloak 을 같은 클러스터 `idp` 네임스페이스에 올리고, Pod 가 "인터넷의 IdP" 를 방화벽 허용목록 경유로 호출하는 경로를 재현하려고 CloudFront 로 공개 위치를 만든다.

- `closed-network/test-idp/keycloak/`: 네임스페이스·ExternalSecret(`external-secrets.io/v1`)·Deployment·internal ALB Ingress, realm 템플릿(사용자 비밀번호·TOTP 는 Secrets Manager 에서 ESO 가 채운다).
- `closed-network/test-idp/cloudfront/main.tf`: CloudFront + VPC origin. 기계 경로(certs/token/userinfo/logout/.well-known)는 게이트 없이, 나머지(로그인 화면·관리 콘솔)는 viewer-request 게이트 뒤에 둔다.
- **사용자 계정이 있는 IdP 를 인터넷에 그대로 열지 않는다.** 자체 접근 게이트(조직 SSO 를 확인하는 viewer-request 함수 또는 WAF IP 허용목록)를 붙인 상태로 처음 배포하고, 익명 요청이 302/403 으로 거부되는 것을 확인한 뒤에 사용자를 넣는다.
- realm import 사용자에게는 `default-roles-<realm>` 과 `offline_access` 를 명시해야 한다(import 는 기본 역할을 자동으로 주지 않는다). 클라이언트는 `use.refresh.tokens=true` 여야 offline token 도 나온다.

## 9. 알려진 한계

- 예산 가드는 Cost Explorer 집계 지연 때문에 수 시간 늦게 동작한다.
- 로그 데이터 보호 정책의 `LogEventsWithFindings` 지표는 마스킹보다 늦게(수십 분 이상) 반영될 수 있다.
- Client VPN 뒤의 ALB 는 VPN 클라이언트 IP 가 아니라 VPN ENI IP 를 본다. 사용자 추적은 Client VPN 연결 로그와 시각으로 대조한다.
- 가드레일 전달·IAM 강제·파일 이름 기록은 기본 꺼짐이다. 켜는 순서는 6절.
