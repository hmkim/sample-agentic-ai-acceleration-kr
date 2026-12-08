# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

"""usage.request_files — 요청별 파일 이름 기록(내용 없음)

Revision ID: 0046
Revises: 0045
Create Date: 2026-12-08

## 왜 필요한가

관리자가 로그를 볼 때 "이 요청이 어떤 파일을 다뤘는가" 를 알 수 없었다. usage_logs 는 사용자·시각·
모델·토큰·비용만 갖는다. 이 테이블은 요청 한 건에 딸린 파일 이벤트를 한 줄씩 남긴다:

  * IN  — 모델에 보낸 document / image 블록(document 의 title, 미디어 타입, 크기, sha256).
  * OUT — 모델이 낸 읽기/쓰기 tool_use 의 파일 경로(Read / Write / Edit / read_file ... 허용목록).

**파일 내용은 저장하지 않는다.** 이름, 종류, 미디어 타입, 크기, sha256, 도구 이름뿐이다. 본문
로깅이 켜져 있으면 request_id 로 본문 로그에서 원본을 찾는다(docs/file-event-logging.md).

## 설계 선택

* ``request_id`` → ``usage.usage_logs(request_id)`` FK + ``ON DELETE CASCADE``. request_traces
  (init SQL) 와 같은 모양이라, usage_logs 보존정책으로 행을 지우면 이 테이블도 함께 지워진다.
* user_id / team_id / client / requested_at 을 **복사해 둔다.** 관리자 목록 조회가 usage_logs 조인
  없이 시간 범위와 사용자/팀으로 거를 수 있다. FK 는 걸지 않는다(원천이 usage_logs 이고, 두 번째
  FK 는 삽입 순서 제약만 늘린다).
* ``(request_id, seq)`` UNIQUE — cost-recorder-worker 가 같은 배치를 다시 처리해도
  ``ON CONFLICT DO NOTHING`` 으로 중복이 생기지 않는다.
* name 은 VARCHAR(1024)(게이트웨이/워커가 같은 길이로 자른다). **이름에는 사용자의 로컬 경로
  (홈 디렉터리 이름 등)가 들어갈 수 있다** — 접근은 ADMIN 전용이고 보존기간은 운영자가 정한다.

## ⚠ 배포 순서 — DB 먼저

worker 는 이 테이블 INSERT 를 SAVEPOINT 안에서 하고 실패를 삼키므로(과금 행 보호), 테이블이 없어도
사용량 기록은 멈추지 않는다. 다만 그동안의 파일 이벤트는 버려진다. 순서: (1) 0046 (또는 같은 내용의
init SQL), (2) 이미지. 기능 플래그(``file_event_logging_enabled``)는 기본 OFF 라, 이 마이그레이션만
적용해도 동작은 달라지지 않는다.

## 멱등 — init SQL 이 먼저 돈다

클라우드 모드에서는 init SQL(02_create_tables.sql)이 alembic 보다 먼저 같은 테이블을 만든다.
그래서 ``CREATE TABLE IF NOT EXISTS`` / ``CREATE INDEX IF NOT EXISTS`` 다(새 테이블이라 기존
테이블에 ACCESS EXCLUSIVE 를 잡는 문제는 없다).

## 되돌리기

worker 이미지를 먼저 되돌린 뒤(이 테이블에 INSERT 하지 않게) 테이블을 지운다. 순서가 반대여도 위
SAVEPOINT 덕에 과금 기록은 영향이 없다.
"""

from alembic import op

revision = "0046"
down_revision = "0045"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.execute(
        """
        CREATE TABLE IF NOT EXISTS usage.request_files (
            id            BIGSERIAL     PRIMARY KEY,
            request_id    VARCHAR(128)  NOT NULL
                          REFERENCES usage.usage_logs(request_id) ON DELETE CASCADE,
            seq           SMALLINT      NOT NULL,
            direction     VARCHAR(3)    NOT NULL,
            kind          VARCHAR(16)   NOT NULL,
            name          VARCHAR(1024),
            media_type    VARCHAR(128),
            size_bytes    BIGINT,
            sha256        CHAR(64),
            tool_name     VARCHAR(128),
            user_id       UUID          NOT NULL,
            team_id       UUID          NOT NULL,
            client        VARCHAR(64),
            requested_at  TIMESTAMPTZ   NOT NULL,
            created_at    TIMESTAMPTZ   NOT NULL DEFAULT now(),
            CONSTRAINT uq_request_files_request_seq UNIQUE (request_id, seq),
            CONSTRAINT ck_request_files_direction CHECK (direction IN ('IN', 'OUT')),
            CONSTRAINT ck_request_files_kind
                CHECK (kind IN ('document', 'image', 'tool_read', 'tool_write'))
        )
        """
    )
    op.execute(
        "CREATE INDEX IF NOT EXISTS idx_request_files_requested_at "
        "ON usage.request_files (requested_at DESC, id DESC)"
    )
    op.execute(
        "CREATE INDEX IF NOT EXISTS idx_request_files_user_time "
        "ON usage.request_files (user_id, requested_at DESC)"
    )
    op.execute(
        "CREATE INDEX IF NOT EXISTS idx_request_files_team_time "
        "ON usage.request_files (team_id, requested_at DESC)"
    )
    # 서비스별 롤(proxy_user / admin_api_user)은 NOLOGIN 컨테이너라 실 배포에서는 쓰이지 않는다.
    # 다만 init SQL(04)이 의도한 최소권한을 새 테이블에도 같게 둔다. 롤이 없는 환경에서는 건너뛴다.
    op.execute(
        """
        DO $$ BEGIN
            IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'proxy_user') THEN
                GRANT INSERT, SELECT ON usage.request_files TO proxy_user;
                GRANT USAGE, SELECT ON SEQUENCE usage.request_files_id_seq TO proxy_user;
            END IF;
            IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'admin_api_user') THEN
                GRANT SELECT ON usage.request_files TO admin_api_user;
            END IF;
        END $$
        """
    )


def downgrade() -> None:
    # 이미지를 먼저 되돌린 뒤 지울 것(위 배포 순서의 역순).
    op.execute("DROP TABLE IF EXISTS usage.request_files")
