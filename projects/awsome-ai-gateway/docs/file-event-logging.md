# 요청별 파일 이름 기록 (File Event Logging)

관리자가 로그를 볼 때 "이 요청이 어떤 파일을 다뤘는가" 를 알 수 있도록, 게이트웨이는 요청 한 건이
관여한 파일의 **이름과 메타데이터**를 `usage.request_files` 에 남길 수 있습니다. 기본은 **꺼져 있습니다.**

## 무엇을 기록하나

파일 **내용은 저장하지 않습니다.** 한 줄(이벤트)은 다음 값만 갖습니다.

| 열 | 뜻 |
|---|---|
| `direction` | `IN` = 모델에 보낸 것, `OUT` = 모델이 낸 도구 호출 |
| `kind` | `document`, `image`, `tool_read`, `tool_write` |
| `name` | document 의 `title`, 또는 도구 호출의 파일 경로. 없으면 NULL (image 는 이름이 없음) |
| `media_type`, `size_bytes`, `sha256` | 내용이 요청/도구 인자에 들어 있을 때만 (원본 바이트 기준) |
| `tool_name` | `Read`, `Write`, `Edit` 등 (OUT 일 때) |
| `request_id`, `seq` | 요청과 요청 안 순번. `usage.usage_logs.request_id` 와 조인 |
| `user_id`, `team_id`, `client`, `requested_at` | 조인 없이 거를 수 있도록 복사해 둔 값 |

기록되는 신호 (Anthropic Messages 형식, `/v1/messages`):

1. 요청 `messages[].content[]` 의 `document` / `image` 블록 → `IN`. `tool_result` 안에 중첩된 블록도 한 단계까지 봅니다.
2. 모델 응답의 읽기 도구 호출 (`Read`, `NotebookRead`, `read_file` ...) → `tool_read`, `OUT`.
   도구 결과(`tool_result`)에는 파일 이름이 없고 같은 읽기가 이후 요청 이력에 반복되므로, 읽기는 **호출 쪽에서 한 번만** 기록합니다.
3. 모델 응답의 쓰기 도구 호출 (`Write`, `Edit`, `MultiEdit`, `NotebookEdit`, `write_file`, `edit_file`) → `tool_write`, `OUT`.
   쓰는 내용의 크기와 sha256 만 남깁니다.

스트리밍 응답은 `content_block_start` 와 `input_json_delta` 조각을 모아 블록이 끝날 때 해석합니다.
스트림이 중간에 끊기거나 입력이 매우 큰 경우에는 경로만 건져 기록합니다 (크기/해시는 비어 있음).

## 켜는 방법

Helm 값 (`gatewayProxy.env`), 모두 기본값은 꺼짐/기본 목록입니다.

| 키 | 기본 | 설명 |
|---|---|---|
| `FILE_EVENT_LOGGING_ENABLED` | `"false"` | `"true"` 로 켭니다. 꺼져 있으면 요청 경로는 이전과 똑같이 동작합니다. |
| `FILE_EVENT_TOOLS_JSON` | `""` | 파일 경로로 취급할 도구 허용목록을 더하거나 덮어씁니다. 목록에 없는 도구는 무시합니다. |
| `FILE_EVENT_MAX_PER_REQUEST` | `"50"` | 요청 한 건에서 기록할 이벤트 상한 |

허용목록 형식:

```json
{"my_open_tool": {"kind": "tool_read", "path_keys": ["path"]},
 "my_save_tool": {"kind": "tool_write", "path_keys": ["path"], "content_keys": ["body"]}}
```

JSON 이 잘못되면 경고만 남기고 기본 목록을 씁니다 (요청에는 영향이 없습니다).

**배포 순서**: DB 마이그레이션 `0046` (또는 같은 내용의 init SQL) → 이미지 → 플래그 켜기.
테이블이 없어도 cost-recorder-worker 는 사용량 기록을 계속합니다 (파일 이벤트 INSERT 는 SAVEPOINT 안에서 실행되고 실패는 로그만 남깁니다).
다만 그동안의 파일 이벤트는 버려집니다.

## 조회 (관리자 전용)

모니터링 엔드포인트와 같이 ADMIN 역할만 호출할 수 있습니다.

- `GET /admin/monitoring/files` : 시간 범위 목록 (기본 최근 24시간, 최신순).
  필터 `user_id`, `team_id`, `name` (부분 일치, 대소문자 무시), `kind`, `direction`, 시간 범위 `start` / `end`,
  페이지네이션 `limit` (1-200) / `cursor`.
- `GET /admin/monitoring/requests/{request_id}/files` : 요청 한 건의 파일 이벤트 전부.

기능이 꺼져 있으면 목록은 오류가 아니라 빈 목록입니다. Admin UI 화면은 아직 없습니다 (API 로만 조회).

## 원본 파일을 찾는 방법

이 기능은 **이름만** 남기며 원본 다운로드는 범위 밖입니다. 본문 로깅이 켜져 있는 경우에만 원본에 접근할 수 있습니다.

1. 위 API 로 해당 이벤트의 `request_id` 를 얻습니다.
2. 본문 로그 (S3, `provider=<...>/client=<...>/dt=<날짜>/<request_id>.json` 또는 Firehose JSONL 안의 같은 `request_id` 레코드) 에서
   `request_body` 를 엽니다. 요청의 `document` 블록에는 base64 로 원본이 들어 있고, 모델이 쓴 파일 내용은 `response_body` 의
   `tool_use.input` (스트리밍이면 `sse_text` 안의 `input_json_delta`) 에 있습니다.
3. `sha256` 으로 꺼낸 바이트가 같은 파일인지 확인합니다.

본문 로깅이 꺼져 있었거나 보존기간이 지났다면 원본은 남아 있지 않습니다. 이름과 해시만 남습니다.

## 개인정보와 보존기간

- `name` 에는 사용자의 로컬 경로 (홈 디렉터리 이름, 프로젝트 이름 등) 가 들어갈 수 있습니다. 조회는 ADMIN 전용이지만 사내 개인정보 정책에 맞는지 먼저 확인하세요.
- `usage.request_files` 는 `usage.usage_logs` 에 `ON DELETE CASCADE` 로 묶여 있어, usage_logs 보존정책으로 행을 지우면 함께 지워집니다.
  usage_logs 를 오래 보관하면서 파일 이름만 일찍 지우려면 운영자가 주기적으로 지우는 작업이 필요합니다. 예:
  `DELETE FROM usage.request_files WHERE requested_at < now() - interval '90 days';`
- 이 기능은 지우는 작업을 자동으로 만들지 않습니다.

## 한계

- `/v1/messages` 경로만 다룹니다. 웹 검색 루프를 타는 요청, OpenAI 형식 라우트(`/v1/chat/completions`, `/v1/responses`)는 기록하지 않습니다.
- 같은 문서가 대화 이력으로 매 요청에 다시 실리면 그 요청마다 `IN` 이벤트가 한 줄씩 생깁니다 (한 요청 안의 중복은 접습니다).
- `image` 블록은 이름이 없습니다 (미디어 타입, 크기, sha256 만).
- `tool_result` 에는 이름이 없어, 읽기 이벤트는 도구 호출의 경로 인자에 의존합니다. 허용목록에 없는 도구가 읽은 파일은 기록되지 않습니다.
