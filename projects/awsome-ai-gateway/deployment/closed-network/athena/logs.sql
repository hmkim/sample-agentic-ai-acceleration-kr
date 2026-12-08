-- closed-network/athena/logs.sql — 로그 S3 적재(R8) 조회용 Athena 테이블 + 예시 쿼리
-- 사전: Athena 워크그룹 결과 위치 지정. 버킷/계정/리전은 환경에 맞게 치환: ${LOG_BUCKET} ${ACCOUNT_ID} ${REGION}
CREATE DATABASE IF NOT EXISTS llm_gateway_closed_logs;

-- 1) ALB 액세스 로그 (prefix alb/<idp|app>/AWSLogs/<account>/elasticloadbalancing/<region>/yyyy/mm/dd/)
CREATE EXTERNAL TABLE IF NOT EXISTS llm_gateway_closed_logs.alb_access (
  type string, time string, elb string, client_ip string, client_port int, target_ip string, target_port int,
  request_processing_time double, target_processing_time double, response_processing_time double,
  elb_status_code int, target_status_code string, received_bytes bigint, sent_bytes bigint,
  request_verb string, request_url string, request_proto string, user_agent string, ssl_cipher string, ssl_protocol string,
  target_group_arn string, trace_id string, domain_name string, chosen_cert_arn string, matched_rule_priority string,
  request_creation_time string, actions_executed string, redirect_url string, lambda_error_reason string,
  target_port_list string, target_status_code_list string, classification string, classification_reason string, conn_trace_id string
)
ROW FORMAT SERDE 'org.apache.hadoop.hive.serde2.RegexSerDe'
WITH SERDEPROPERTIES ('serialization.format' = '1',
  'input.regex' = '([^ ]*) ([^ ]*) ([^ ]*) ([^ ]*):([0-9]*) ([^ ]*)[:-]([0-9]*) ([-.0-9]*) ([-.0-9]*) ([-.0-9]*) (|[-0-9]*) (-|[-0-9]*) ([-0-9]*) ([-0-9]*) \"([^ ]*) (.*) (- |[^ ]*)\" \"([^\"]*)\" ([A-Z0-9-_]+) ([A-Za-z0-9.-]*) ([^ ]*) \"([^\"]*)\" \"([^\"]*)\" \"([^\"]*)\" ([-.0-9]*) ([^ ]*) \"([^\"]*)\" \"([^\"]*)\" \"([^ ]*)\" \"([^\\s]+?)\" \"([^\\s]+)\" \"([^ ]*)\" \"([^ ]*)\" ?([^ ]*)?( .*)?')
LOCATION 's3://${LOG_BUCKET}/alb/'
TBLPROPERTIES ('has_encrypted_data'='false');

-- 2) Network Firewall ALERT 로그 (JSON, prefix nfw/alert/AWSLogs/<account>/network-firewall/alert/<region>/<fw>/yyyy/mm/dd/HH/)
CREATE EXTERNAL TABLE IF NOT EXISTS llm_gateway_closed_logs.nfw_alert (
  firewall_name string, availability_zone string, event_timestamp string,
  event struct<
    timestamp:string, flow_id:bigint, event_type:string, src_ip:string, src_port:int, dest_ip:string, dest_port:int, proto:string, app_proto:string,
    alert:struct<action:string, signature_id:bigint, rev:int, signature:string, category:string, severity:int>,
    tls:struct<sni:string, version:string, ja3:struct<hash:string>>,
    http:struct<hostname:string, url:string, http_user_agent:string, http_method:string, status:int>
  >
)
ROW FORMAT SERDE 'org.openx.data.jsonserde.JsonSerDe'
LOCATION 's3://${LOG_BUCKET}/nfw/alert/';

-- 3) Network Firewall FLOW 로그 (JSON)
CREATE EXTERNAL TABLE IF NOT EXISTS llm_gateway_closed_logs.nfw_flow (
  firewall_name string, availability_zone string, event_timestamp string,
  event struct<timestamp:string, flow_id:bigint, event_type:string, src_ip:string, src_port:int, dest_ip:string, dest_port:int, proto:string, app_proto:string,
    netflow:struct<pkts:bigint, bytes:bigint, start:string, `end`:string, age:int, min_ttl:int, max_ttl:int>, tcp:struct<tcp_flags:string, syn:boolean, fin:boolean, ack:boolean, rst:boolean>>
)
ROW FORMAT SERDE 'org.openx.data.jsonserde.JsonSerDe'
LOCATION 's3://${LOG_BUCKET}/nfw/flow/';

-- 4) VPC Flow Logs (parquet, hive 파티션: aws-account-id/aws-service/aws-region/year/month/day/hour)
CREATE EXTERNAL TABLE IF NOT EXISTS llm_gateway_closed_logs.vpc_flow (
  version int, account_id string, interface_id string, srcaddr string, dstaddr string, srcport int, dstport int, protocol bigint,
  packets bigint, bytes bigint, start bigint, `end` bigint, action string, log_status string,
  pkt_srcaddr string, pkt_dstaddr string, flow_direction string, traffic_path int
)
PARTITIONED BY (`aws-account-id` string, `aws-service` string, `aws-region` string, year string, month string, day string, hour string)
STORED AS PARQUET
LOCATION 's3://${LOG_BUCKET}/vpc-flow/AWSLogs/'
TBLPROPERTIES ('parquet.compression'='GZIP');
MSCK REPAIR TABLE llm_gateway_closed_logs.vpc_flow;

-- ── 예시 쿼리 ──
-- Q1. 방화벽이 차단한 목적지(TLS SNI / HTTP Host) top (C-8 증거)
-- SELECT coalesce(event.tls.sni, event.http.hostname, event.dest_ip) AS dest, event.alert.action, count(*) AS n
-- FROM llm_gateway_closed_logs.nfw_alert GROUP BY 1,2 ORDER BY n DESC LIMIT 20;

-- Q2. Bedrock 호출이 VPC Endpoint ENI 로만 갔는지: NAT 경유(traffic_path=8/인터넷 게이트웨이) 대상 IP 집계 (I-2/R9 증거)
-- SELECT dstaddr, traffic_path, sum(bytes) AS bytes, count(*) AS flows
-- FROM llm_gateway_closed_logs.vpc_flow WHERE flow_direction='egress' AND traffic_path IN (2,8) AND action='ACCEPT'
-- GROUP BY 1,2 ORDER BY bytes DESC LIMIT 30;   -- traffic_path: 1=VPC 내, 2=IGW/NAT 경유 인터넷, 7=VPC endpoint(gateway/interface), 8=인터넷 게이트웨이

-- Q3. VPN/JumpBox 사용자의 ALB 접속 (R1/R8): 클라이언트 IP 별 요청 수·상태 코드
-- SELECT elb, client_ip, elb_status_code, count(*) AS n FROM llm_gateway_closed_logs.alb_access GROUP BY 1,2,3 ORDER BY n DESC LIMIT 30;


-- ══════════════════════════════════════════════════════════════════════════════
-- 관리형 우선(S0) 감사 테이블 — 데이터베이스 llm_gateway_closed_audit (워크그룹 llm-gateway-closed-audit, A13)
-- 치환: ${AUDIT_BUCKET} ${INV_BUCKET} ${LEDGER_BUCKET} ${ACCOUNT_ID} ${REGION}  (terraform output 참조)
-- 실행용 분할 사본: closed-network/tests/managed/sql/athena_tables.sql · sql/v_request_audit.sql (태스크 11)
-- ══════════════════════════════════════════════════════════════════════════════
CREATE DATABASE IF NOT EXISTS llm_gateway_closed_audit;

-- 5) CloudTrail 관리 이벤트 (A2) — trail 접두어 cloudtrail/AWSLogs/<account>/CloudTrail/<region>/yyyy/MM/dd/
--    파티션 프로젝션: region(enum) × date(yyyy/MM/dd, 시작일 = trail 생성일). MSCK 불필요.
--    게이트웨이의 Bedrock 호출: eventsource='bedrock.amazonaws.com', eventname IN ('InvokeModel','InvokeModelWithResponseStream','Converse','ConverseStream'),
--    useridentity.sessioncontext.sessionissuer.arn = IRSA 역할 → 사용자 식별은 requestid ↔ usage_logs.bedrock_request_id 조인(요구 2.5).
--    additionaleventdata 의 $.inferenceRegion 이 있으면 실제 처리 리전(CRIS).
CREATE EXTERNAL TABLE IF NOT EXISTS llm_gateway_closed_audit.cloudtrail_logs (
  eventversion STRING,
  useridentity STRUCT<
    type:STRING, principalid:STRING, arn:STRING, accountid:STRING, invokedby:STRING, accesskeyid:STRING, username:STRING,
    sessioncontext:STRUCT<
      attributes:STRUCT<mfaauthenticated:STRING, creationdate:STRING>,
      sessionissuer:STRUCT<type:STRING, principalid:STRING, arn:STRING, accountid:STRING, username:STRING>,
      ec2roledelivery:STRING, webidfederationdata:MAP<STRING,STRING>>>,
  eventtime STRING, eventsource STRING, eventname STRING, awsregion STRING, sourceipaddress STRING, useragent STRING,
  errorcode STRING, errormessage STRING, requestparameters STRING, responseelements STRING, additionaleventdata STRING,
  requestid STRING, eventid STRING, resources ARRAY<STRUCT<arn:STRING, accountid:STRING, type:STRING>>,
  eventtype STRING, apiversion STRING, readonly STRING, recipientaccountid STRING, serviceeventdetails STRING,
  sharedeventid STRING, vpcendpointid STRING,
  tlsdetails STRUCT<tlsversion:STRING, ciphersuite:STRING, clientprovidedhostheader:STRING>
)
PARTITIONED BY (`region` STRING, `date` STRING)
ROW FORMAT SERDE 'com.amazon.emr.hive.serde.CloudTrailSerde'
STORED AS INPUTFORMAT 'com.amazon.emr.cloudtrail.CloudTrailInputFormat'
OUTPUTFORMAT 'org.apache.hadoop.hive.ql.io.HiveIgnoreKeyTextOutputFormat'
LOCATION 's3://${AUDIT_BUCKET}/cloudtrail/AWSLogs/${ACCOUNT_ID}/CloudTrail/'
TBLPROPERTIES (
  'projection.enabled'='true',
  'projection.region.type'='enum',
  'projection.region.values'='ap-northeast-2,us-east-1,us-east-2,us-west-2',
  'projection.date.type'='date',
  'projection.date.range'='2026/10/15,NOW',
  'projection.date.format'='yyyy/MM/dd',
  'projection.date.interval'='1',
  'projection.date.interval.unit'='DAYS',
  'storage.location.template'='s3://${AUDIT_BUCKET}/cloudtrail/AWSLogs/${ACCOUNT_ID}/CloudTrail/${region}/${date}'
);

-- Q4. 최근 1일 게이트웨이 Bedrock 호출(관리 이벤트) — requestid 로 원장과 대조(V5)
-- SELECT eventtime, eventname, requestid, awsregion, json_extract_scalar(additionaleventdata, '$.inferenceRegion') AS inference_region,
--        useridentity.sessioncontext.sessionissuer.arn AS role_arn, sourceipaddress, errorcode
-- FROM llm_gateway_closed_audit.cloudtrail_logs
-- WHERE region = 'ap-northeast-2' AND date >= date_format(current_date - interval '1' day, '%Y/%m/%d')
--   AND eventsource = 'bedrock.amazonaws.com' AND eventname LIKE 'Invoke%' ORDER BY eventtime DESC LIMIT 50;

-- 6) 원장 내보내기 (A7) — Aurora 클러스터 → S3 Parquet, 경로 ledger/ledger-<exec-id>/gateway/<schema>.<table>/<n>/part-*.parquet
--    실행마다 전체 사본이 새 접두어로 생기므로(7일 lifecycle), 뷰 v_usage_latest 가 "$path" 에서 가장 최근 실행만 고른다.
CREATE EXTERNAL TABLE IF NOT EXISTS llm_gateway_closed_audit.usage_logs_ledger (
  id string, request_id string, user_id string, team_id string, dept_id string, model_alias string, provider string,
  input_tokens int, output_tokens int, cache_creation_tokens int, cache_read_tokens int, reasoning_tokens int, web_search_count int,
  cost_usd string, latency_ms int, ttft_ms int, status string, requested_at string, completed_at string,  -- RDS export: numeric/timestamptz → string
  is_streaming boolean, estimated_usage boolean, downgraded_from string, availability_fallback_from string,
  sso_subject string, bedrock_request_id string, client string, context_tier string
)
PARTITIONED BY (export_run string)
STORED AS PARQUET
LOCATION 's3://${LEDGER_BUCKET}/ledger/'
TBLPROPERTIES ('parquet.compression'='SNAPPY');
-- ⚠️ LOCATION 이 ledger/ 루트라 audit_logs 파티션도 섹터에 들어온다 → 조회는 반드시 "$path" LIKE '%usage.usage_logs%' 로 가른다(뷰가 처리).

CREATE EXTERNAL TABLE IF NOT EXISTS llm_gateway_closed_audit.audit_logs_ledger (
  id string, `timestamp` string, actor_user_id string, actor_role string, action string, resource_type string, resource_id string,
  changes string, result string, ip_address string, request_id string
)
PARTITIONED BY (export_run string)
STORED AS PARQUET
LOCATION 's3://${LEDGER_BUCKET}/ledger/'
TBLPROPERTIES ('parquet.compression'='SNAPPY');

-- 가장 최근 내보내기 실행(ledger-<id>)의 usage_logs 만
CREATE OR REPLACE VIEW llm_gateway_closed_audit.v_usage_latest AS
-- export_run = Glue 파티션(내보내기 실행 ID; 등록은 ALTER TABLE ADD PARTITION — v06 --ledger-run). 사전순 최대 = 최신 가정(G10: 실행 ID 가 시간순이 아니면 날짜형 식별자로 바꿀 것).
WITH latest AS (
  SELECT max(export_run) AS export_run FROM llm_gateway_closed_audit.usage_logs_ledger
)
SELECT f.* FROM llm_gateway_closed_audit.usage_logs_ledger f JOIN latest l ON f.export_run = l.export_run;

-- Q5. 내보내기 실행 목록(어느 접두어가 최신인지) — `aws s3 ls s3://${LEDGER_BUCKET}/ledger/` 또는
-- SELECT regexp_extract("$path", 'ledger/(ledger-[A-Za-z0-9-]+)/', 1) AS run, count(*) FROM llm_gateway_closed_audit.usage_logs_ledger GROUP BY 1;

-- 7) Bedrock invocation logs 전량 S3 사본 (A3 + enable_audit_athena → s3_delivery_enabled). 객체 경로:
--    invocations/AWSLogs/<account>/BedrockModelInvocationLogs/<region>/yyyy/MM/dd/HH/*.json.gz (레코드 1건 = JSON 1줄).
--    ⚠️ 이 사본은 원문(CloudWatch 데이터 보호 미적용) — 버킷 읽기는 audit-reader 역할만. input/output 본문은 inputBodyJson/outputBodyJson(≤100 KB) 또는 *S3Path.
CREATE EXTERNAL TABLE IF NOT EXISTS llm_gateway_closed_audit.bedrock_invocations (
  schematype string, schemaversion string, `timestamp` string, accountid string, region string, requestid string, operation string, modelid string,
  identity struct<arn:string>,
  input struct<inputcontenttype:string, inputbodyjson:string, inputbodys3path:string, inputtokencount:int>,
  output struct<outputcontenttype:string, outputbodyjson:string, outputbodys3path:string, outputtokencount:int>,
  inferenceregion string
)
PARTITIONED BY (dt string)
ROW FORMAT SERDE 'org.openx.data.jsonserde.JsonSerDe'
WITH SERDEPROPERTIES ('ignore.malformed.json'='true', 'case.insensitive'='true')
LOCATION 's3://${INV_BUCKET}/invocations/AWSLogs/${ACCOUNT_ID}/BedrockModelInvocationLogs/${REGION}/'
TBLPROPERTIES (
  'projection.enabled'='true',
  'projection.dt.type'='date', 'projection.dt.range'='2026/10/15,NOW', 'projection.dt.format'='yyyy/MM/dd', 'projection.dt.interval'='1', 'projection.dt.interval.unit'='DAYS',
  'storage.location.template'='s3://${INV_BUCKET}/invocations/AWSLogs/${ACCOUNT_ID}/BedrockModelInvocationLogs/${REGION}/${dt}'
);
-- JsonSerDe 는 inputBodyJson 이 **객체** 인 경우 string 컬럼으로 못 읽는다(실측 뒤 필요하면 input struct 를 string 전체로 받고 json_extract 로 분해 — 태스크 11 에서 확정).

-- Q6. requestId 1건 조회(V7 대조) — SELECT requestid, modelid, operation, identity.arn, input.inputtokencount, output.outputtokencount, inferenceregion
--     FROM llm_gateway_closed_audit.bedrock_invocations WHERE dt >= '2026/10/15' AND requestid = '<id>';

-- 8) (옵션) CloudWatch Logs → S3 내보내기(A10 create-export-task)로 떨어진 앱 로그 — 로그인 이벤트(oidc.exchange) 시각 열의 출처.
--    객체 = <prefix>/<task-id>/<stream>/000000.gz, 행 = "<ISO ts> <json>" → regexp_extract 로 분해. 마스킹 유지 여부는 V16 이 객체로 확인.
CREATE EXTERNAL TABLE IF NOT EXISTS llm_gateway_closed_audit.app_logs_export (line string)
ROW FORMAT DELIMITED FIELDS TERMINATED BY '\001'
LOCATION 's3://${AUDIT_BUCKET}/cwl/'
TBLPROPERTIES ('recursive.directories'='true');

-- 9) 조인 뷰 — request_id 1행에 원장·invocation·CloudTrail·ALB·로그인(옵션)을 모은다 (A13, 요구 13.1).
--    조인 키: usage_logs.bedrock_request_id = invocation.requestid = cloudtrail.requestid ; ALB 는 ±5초(사용자 출발지는 ENI SNAT 라 식별 불가) ;
--    로그인은 sso_subject(누구) + app_logs_export(언제, 옵션 — 비어 있으면 NULL = GAP 아님).
CREATE OR REPLACE VIEW llm_gateway_closed_audit.v_request_audit AS
WITH logins AS (
  SELECT json_extract_scalar(j, '$.sso_subject') AS sso_subject, max(CAST(from_iso8601_timestamp(json_extract_scalar(j, '$.timestamp')) AS timestamp)) AS last_login_ts  -- 뷰 열은 timestamp with time zone 불가(Athena)
  FROM (SELECT regexp_extract(line, '^\S+\s+(\{.*\})$', 1) AS j FROM llm_gateway_closed_audit.app_logs_export) t
  WHERE j IS NOT NULL AND json_extract_scalar(j, '$.event') = 'oidc.exchange' AND json_extract_scalar(j, '$.result') = 'ok'
  GROUP BY 1
)
SELECT u.request_id, u.user_id, u.sso_subject, u.team_id, u.model_alias, u.provider, u.status, u.requested_at, u.completed_at, u.is_streaming,
       u.bedrock_request_id,
       i.modelid AS inv_model_id, i."timestamp" AS inv_ts, i.input.inputtokencount AS inv_input_tokens, i.output.outputtokencount AS inv_output_tokens,
       i.input.inputbodys3path AS inv_input_s3, i.inferenceregion AS inv_inference_region,
       c.eventtime AS ct_time, c.eventname AS ct_event, c.sourceipaddress AS ct_source_ip, c.useridentity.sessioncontext.sessionissuer.arn AS ct_role_arn,
       json_extract_scalar(c.additionaleventdata, '$.inferenceRegion') AS ct_inference_region,
       a."time" AS alb_time, a.elb_status_code AS alb_status, a.client_ip AS alb_client_ip, a.request_url AS alb_url,
       l.last_login_ts
FROM llm_gateway_closed_audit.v_usage_latest u
LEFT JOIN llm_gateway_closed_audit.bedrock_invocations i ON i.requestid = u.bedrock_request_id
LEFT JOIN llm_gateway_closed_audit.cloudtrail_logs c ON c.requestid = u.bedrock_request_id AND c.eventsource = 'bedrock.amazonaws.com'
LEFT JOIN llm_gateway_closed_logs.alb_access a
       ON a.request_url LIKE '%/v1/messages%'
      AND from_iso8601_timestamp(a."time") BETWEEN CAST(substr(u.requested_at, 1, 26) AS timestamp) - INTERVAL '5' SECOND AND CAST(substr(u.completed_at, 1, 26) AS timestamp) + INTERVAL '5' SECOND
LEFT JOIN logins l ON l.sso_subject = u.sso_subject;

-- Q7. 요청 1건 감사(V6): SELECT * FROM llm_gateway_closed_audit.v_request_audit WHERE request_id = '<gateway request_id>';
