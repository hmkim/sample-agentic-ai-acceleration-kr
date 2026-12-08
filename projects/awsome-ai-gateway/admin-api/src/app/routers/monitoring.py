# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

from __future__ import annotations

import base64
import uuid
from datetime import datetime, timedelta, timezone

from fastapi import APIRouter, Depends, Query, Request
from sqlalchemy import Text, cast, func, select
from sqlalchemy.ext.asyncio import AsyncSession

from app.core.auth import CurrentUser, require_admin
from app.core.config import get_settings
from app.core.db import get_db_session
from app.core.exceptions import ValidationError
from app.models.auth import User
from app.models.model import ModelAlias, ModelStatus
from app.models.usage import RequestFile, UsageLog, UsageStatus
from app.schemas.common import (
    PAGE_LIMIT_DEFAULT,
    PAGE_LIMIT_MAX,
    PAGE_LIMIT_MIN,
    PaginationMeta,
)
from app.schemas.request_files import RequestFileItem, RequestFileListResponse

router = APIRouter(prefix="/admin/monitoring", tags=["Monitoring"])


@router.get("/overview")
async def monitoring_overview(
    request: Request,
    admin: CurrentUser = Depends(require_admin),
    session: AsyncSession = Depends(get_db_session),
):
    now = datetime.now(timezone.utc)
    one_hour_ago = now - timedelta(hours=1)

    stmt = select(
        func.count().label("total_requests"),
        func.count().filter(UsageLog.status == UsageStatus.ERROR).label("error_count"),
        func.avg(UsageLog.latency_ms).label("avg_latency_ms"),
        func.percentile_cont(0.95).within_group(UsageLog.latency_ms).label("p95_latency_ms"),
        func.coalesce(func.sum(UsageLog.cost_usd), 0).label("total_cost_usd"),
    ).where(UsageLog.requested_at >= one_hour_ago)
    result = await session.execute(stmt)
    row = result.one()

    model_count_stmt = select(func.count()).where(ModelAlias.status == ModelStatus.ACTIVE)
    model_count = (await session.execute(model_count_stmt)).scalar_one()

    total = row.total_requests or 0
    errors = row.error_count or 0
    error_rate = (errors / total * 100) if total > 0 else 0

    return {
        "timestamp": now.isoformat(),
        "active_models": model_count,
        "last_1h": {
            "total_requests": total,
            "error_count": errors,
            "error_rate_pct": round(error_rate, 2),
            "avg_latency_ms": round(float(row.avg_latency_ms or 0)),
            "p95_latency_ms": round(float(row.p95_latency_ms or 0)),
            "total_cost_usd": round(float(row.total_cost_usd or 0), 4),
        },
    }


#: ``GET /admin/monitoring/models`` 의 세 번째 상태. 등록부(``model.model_aliases``)에 없는 alias 가
#: 최근 1시간 트래픽에 나타났다는 뜻이다 — ``usage.usage_logs.model_alias`` 는 FK 가 없는 free-text
#: 컬럼이라 alias 를 지우거나 이름을 바꾸면 로그 행만 남는다. ACTIVE/INACTIVE 로 접으면 그 행이
#: "정상" 으로 보고되므로 별도 값이어야 한다.
UNREGISTERED_MODEL_STATUS = "UNREGISTERED"


@router.get("/models")
async def monitoring_models(
    request: Request,
    admin: CurrentUser = Depends(require_admin),
    session: AsyncSession = Depends(get_db_session),
):
    """최근 1시간 alias 별 트래픽 + **등록부의 실제 status**.

    예전에는 ``"status": "ACTIVE"`` 리터럴이었다. 그래서 콘솔의 상태 열은 항상 초록 ACTIVE 였고,
    방금 INACTIVE 로 내린(= gateway-proxy 가 전면 거부하는) alias 조차 healthy 로 보였다 — 정보량이
    0 인 열은 없는 열보다 나쁘다.

    LEFT OUTER JOIN 이어야 한다. INNER JOIN 이면 등록부에 없는 alias 의 트래픽 행이 조용히 사라져,
    표시가 틀리는 결함이 **트래픽이 안 보이는** 결함으로 승격된다. ``cast(status, Text)``: 이 이미지의
    enum 이 DB 에 새로 생긴 값을 모를 수 있다(마이그레이션 선행 배포) — ORM enum 으로 읽으면 결과
    처리 중 ``LookupError`` 로 상태를 보고하는 엔드포인트가 상태값 때문에 죽는다.
    """
    now = datetime.now(timezone.utc)
    one_hour_ago = now - timedelta(hours=1)

    registry_status = cast(ModelAlias.status, Text)
    stmt = (
        select(
            UsageLog.model_alias,
            func.count().label("requests"),
            func.avg(UsageLog.latency_ms).label("avg_latency_ms"),
            func.count().filter(UsageLog.status == UsageStatus.ERROR).label("error_count"),
            func.max(UsageLog.requested_at).label("last_request_at"),
            registry_status.label("registry_status"),
        )
        .outerjoin(ModelAlias, ModelAlias.alias == UsageLog.model_alias)
        .where(UsageLog.requested_at >= one_hour_ago)
        .group_by(UsageLog.model_alias, registry_status)
        .order_by(func.count().desc())
    )
    result = await session.execute(stmt)

    models = []
    for row in result.all():
        total = row.requests or 0
        errors = row.error_count or 0
        error_rate = (errors / total * 100) if total > 0 else 0
        models.append({
            "alias": row.model_alias,
            # NULL = JOIN 이 매칭하지 못함 = 등록부에 없는 alias. ACTIVE 로 접지 않는다.
            "status": row.registry_status or UNREGISTERED_MODEL_STATUS,
            "last_1h_requests": total,
            "avg_latency_ms": round(float(row.avg_latency_ms or 0)),
            "error_rate_pct": round(error_rate, 2),
            "last_request_at": row.last_request_at.isoformat() if row.last_request_at else None,
        })

    return {"models": models}


@router.get("/events")
async def monitoring_events(
    request: Request,
    # ge=1 이 없으면 ?limit=-1 이 그대로 SQL LIMIT 으로 가서
    # PostgreSQL 이 "LIMIT must not be negative" 로 거부한다(정체불명 500).
    limit: int = Query(default=50, ge=PAGE_LIMIT_MIN, le=PAGE_LIMIT_MAX),
    event_type: str = Query(
        default="all",
        regex="^(all|success|error|timeout|slow|abnormal)$",
        description="all=전체, success=정상, error=에러, timeout=타임아웃, slow=첫 응답(TTFT) 3s 초과, abnormal=error+timeout+slow",
    ),
    admin: CurrentUser = Depends(require_admin),
    session: AsyncSession = Depends(get_db_session),
):
    settings = get_settings()
    slow_ms = settings.TTFT_SLOW_MS

    now = datetime.now(timezone.utc)
    one_day_ago = now - timedelta(days=1)

    # TTFT 우선, 없으면(구버전 데이터) latency_ms 로 폴백해 지연 판정.
    _effective = func.coalesce(UsageLog.ttft_ms, UsageLog.latency_ms)

    stmt = (
        select(
            UsageLog.requested_at,
            UsageLog.user_id,
            UsageLog.model_alias,
            UsageLog.status,
            UsageLog.latency_ms,
            UsageLog.ttft_ms,
            UsageLog.cost_usd,
            UsageLog.downgraded_from,
        )
        .where(UsageLog.requested_at >= one_day_ago)
    )

    if event_type == "abnormal":
        stmt = stmt.where(
            (UsageLog.status.in_([UsageStatus.ERROR, UsageStatus.TIMEOUT]))
            | (_effective > slow_ms)
        )
    elif event_type == "error":
        stmt = stmt.where(UsageLog.status == UsageStatus.ERROR)
    elif event_type == "timeout":
        stmt = stmt.where(UsageLog.status == UsageStatus.TIMEOUT)
    elif event_type == "slow":
        stmt = stmt.where(
            UsageLog.status == UsageStatus.SUCCESS,
            _effective > slow_ms,
        )
    elif event_type == "success":
        stmt = stmt.where(
            UsageLog.status == UsageStatus.SUCCESS,
            _effective <= slow_ms,
        )
    # event_type == "all": 추가 필터 없음

    stmt = stmt.order_by(UsageLog.requested_at.desc()).limit(limit)
    result = await session.execute(stmt)

    events = []
    for row in result.all():
        # event_type 결정: ERROR/TIMEOUT 우선, 그 외엔 TTFT(없으면 latency) 로 SLOW vs SUCCESS
        effective = row.ttft_ms if row.ttft_ms is not None else row.latency_ms
        if row.status == UsageStatus.ERROR:
            ev_type = "ERROR"
        elif row.status == UsageStatus.TIMEOUT:
            ev_type = "TIMEOUT"
        elif (effective or 0) > slow_ms:
            ev_type = "SLOW_REQUEST"
        else:
            ev_type = "SUCCESS"

        ttft_str = f"{row.ttft_ms}ms" if row.ttft_ms is not None else "-"
        events.append({
            "timestamp": row.requested_at.isoformat(),
            "user_id": str(row.user_id),
            "model_alias": row.model_alias,
            "downgraded_from": row.downgraded_from,
            "event_type": ev_type,
            "ttft_ms": row.ttft_ms,
            "latency_ms": row.latency_ms,
            "detail": f"ttft={ttft_str}, total={row.latency_ms}ms, cost=${float(row.cost_usd):.4f}",
        })

    return {"events": events}


@router.get("/users")
async def monitoring_users(
    request: Request,
    limit: int = Query(default=10, ge=1, le=100),
    admin: CurrentUser = Depends(require_admin),
    session: AsyncSession = Depends(get_db_session),
):
    now = datetime.now(timezone.utc)
    one_hour_ago = now - timedelta(hours=1)

    stmt = (
        select(
            UsageLog.user_id,
            User.email,
            User.display_name,
            func.count().label("requests"),
            func.coalesce(
                func.sum(
                    UsageLog.input_tokens
                    + UsageLog.output_tokens
                    + UsageLog.cache_creation_tokens
                    + UsageLog.cache_read_tokens
                ),
                0,
            ).label("tokens"),
            func.coalesce(func.sum(UsageLog.cost_usd), 0).label("cost_usd"),
            func.count().filter(UsageLog.status == UsageStatus.ERROR).label("error_count"),
            func.max(UsageLog.requested_at).label("last_request_at"),
        )
        .join(User, User.id == UsageLog.user_id)
        .where(UsageLog.requested_at >= one_hour_ago)
        .group_by(UsageLog.user_id, User.email, User.display_name)
        .order_by(func.sum(UsageLog.cost_usd).desc().nullslast())
        .limit(limit)
    )
    result = await session.execute(stmt)

    users = []
    for row in result.all():
        requests = row.requests or 0
        errors = row.error_count or 0
        error_rate = (errors / requests * 100) if requests > 0 else 0
        users.append({
            "user_id": str(row.user_id),
            "email": row.email,
            "display_name": row.display_name,
            "requests": requests,
            "tokens": int(row.tokens or 0),
            "cost_usd": round(float(row.cost_usd or 0), 4),
            "error_rate_pct": round(error_rate, 2),
            "last_request_at": row.last_request_at.isoformat() if row.last_request_at else None,
        })

    return {"users": users}


# ── 요청별 파일 이름 (마이그레이션 0046) ──
#
# 게이트웨이가 FILE_EVENT_LOGGING_ENABLED 일 때만 기록하므로 꺼져 있으면 목록은 비어 있다(오류 아님).
# 다른 모니터링 엔드포인트와 같이 ADMIN 전용이다. name 에는 사용자의 로컬 경로가 들어갈 수 있다.

_FILE_KINDS = "^(document|image|tool_read|tool_write)$"
_FILE_DIRECTIONS = "^(IN|OUT)$"
#: 기본 조회 구간(시간). start 가 없으면 end 에서 이만큼 거슬러 올라간다.
_FILES_DEFAULT_WINDOW_HOURS = 24


def _encode_files_cursor(row: RequestFile) -> str:
    raw = f"{row.requested_at.isoformat()}|{row.id}"
    return base64.urlsafe_b64encode(raw.encode()).decode()


def _decode_files_cursor(cursor: str) -> tuple[datetime, int]:
    try:
        raw = base64.urlsafe_b64decode(cursor.encode()).decode()
        ts, _, row_id = raw.rpartition("|")
        return datetime.fromisoformat(ts), int(row_id)
    except Exception:
        raise ValidationError("Invalid cursor") from None


def _escape_like(value: str) -> str:
    return value.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")


def _file_item(row, email: str | None, display_name: str | None) -> RequestFileItem:
    return RequestFileItem(
        id=row.id,
        request_id=row.request_id,
        seq=row.seq,
        direction=row.direction,
        kind=row.kind,
        name=row.name,
        media_type=row.media_type,
        size_bytes=row.size_bytes,
        sha256=(row.sha256 or None),
        tool_name=row.tool_name,
        user_id=str(row.user_id),
        user_email=email,
        user_display_name=display_name,
        team_id=str(row.team_id),
        client=row.client,
        requested_at=row.requested_at.isoformat(),
    )


@router.get("/files", response_model=RequestFileListResponse)
async def list_request_files(
    start: datetime | None = Query(default=None, description="구간 시작(포함). 기본: end 의 24시간 전"),
    end: datetime | None = Query(default=None, description="구간 끝(제외). 기본: 지금"),
    user_id: uuid.UUID | None = None,
    team_id: uuid.UUID | None = None,
    name: str | None = Query(default=None, min_length=1, max_length=256, description="파일 이름 부분 일치(대소문자 무시)"),
    kind: str | None = Query(default=None, pattern=_FILE_KINDS),
    direction: str | None = Query(default=None, pattern=_FILE_DIRECTIONS),
    cursor: str | None = None,
    limit: int = Query(default=PAGE_LIMIT_DEFAULT, ge=PAGE_LIMIT_MIN, le=PAGE_LIMIT_MAX),
    admin: CurrentUser = Depends(require_admin),
    session: AsyncSession = Depends(get_db_session),
):
    """시간 범위 안의 파일 이벤트 목록(최신순, 커서 페이지네이션).

    파일 내용은 저장하지 않는다. 원본이 필요하면 본문 로깅이 켜져 있을 때 ``request_id`` 로
    본문 로그에서 찾는다(docs/file-event-logging.md).
    """
    now = datetime.now(timezone.utc)
    end = end or now
    start = start or (end - timedelta(hours=_FILES_DEFAULT_WINDOW_HOURS))
    if start.tzinfo is None:
        start = start.replace(tzinfo=timezone.utc)
    if end.tzinfo is None:
        end = end.replace(tzinfo=timezone.utc)
    if start >= end:
        raise ValidationError("start must be before end")

    stmt = (
        select(RequestFile, User.email, User.display_name)
        .outerjoin(User, User.id == RequestFile.user_id)
        .where(RequestFile.requested_at >= start, RequestFile.requested_at < end)
    )
    if user_id is not None:
        stmt = stmt.where(RequestFile.user_id == user_id)
    if team_id is not None:
        stmt = stmt.where(RequestFile.team_id == team_id)
    if kind is not None:
        stmt = stmt.where(RequestFile.kind == kind)
    if direction is not None:
        stmt = stmt.where(RequestFile.direction == direction)
    if name is not None:
        stmt = stmt.where(RequestFile.name.ilike(f"%{_escape_like(name)}%", escape="\\"))
    if cursor:
        c_ts, c_id = _decode_files_cursor(cursor)
        stmt = stmt.where(
            (RequestFile.requested_at < c_ts)
            | ((RequestFile.requested_at == c_ts) & (RequestFile.id < c_id))
        )
    stmt = stmt.order_by(RequestFile.requested_at.desc(), RequestFile.id.desc()).limit(limit + 1)

    rows = (await session.execute(stmt)).all()
    has_more = len(rows) > limit
    rows = rows[:limit]
    items = [_file_item(r[0], r[1], r[2]) for r in rows]
    next_cursor = _encode_files_cursor(rows[-1][0]) if has_more and rows else None
    return RequestFileListResponse(
        items=items,
        pagination=PaginationMeta(cursor=next_cursor, limit=limit, has_more=has_more),
    )


@router.get("/requests/{request_id}/files", response_model=RequestFileListResponse)
async def list_files_of_request(
    request_id: str,
    admin: CurrentUser = Depends(require_admin),
    session: AsyncSession = Depends(get_db_session),
):
    """요청 한 건의 파일 이벤트 전부(seq 순). 요청에 파일이 없으면 빈 목록."""
    stmt = (
        select(RequestFile, User.email, User.display_name)
        .outerjoin(User, User.id == RequestFile.user_id)
        .where(RequestFile.request_id == request_id)
        .order_by(RequestFile.seq)
    )
    rows = (await session.execute(stmt)).all()
    return RequestFileListResponse(
        items=[_file_item(r[0], r[1], r[2]) for r in rows],
        pagination=PaginationMeta(cursor=None, limit=len(rows), has_more=False),
    )
