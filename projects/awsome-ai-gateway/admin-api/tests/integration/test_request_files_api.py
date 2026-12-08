# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

"""GET /admin/monitoring/files, GET /admin/monitoring/requests/{id}/files (마이그레이션 0046).

  * 인가: 모니터링 엔드포인트와 똑같이 ADMIN 전용(무토큰 401, 개발자/팀리더 403).
  * 필터가 실제 SQL 로 들어가는지(컴파일된 문장으로 검사), 이름 검색의 LIKE 와일드카드 이스케이프.
  * 페이지네이션: limit 경계, 다음 페이지 커서, 깨진 커서·구간 역전은 400(앱의 ValidationError 규약).
  * 응답 모양: 사용자 정보 조인, sha256/NULL 처리.
"""

import uuid
from datetime import datetime, timezone
from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock

import pytest
from fastapi import Request
from sqlalchemy.dialects import postgresql

from app.core.db import SESSION_STATE_ATTR, get_db_session
from app.routers.monitoring import _decode_files_cursor, _encode_files_cursor, _escape_like

USER = uuid.UUID("00000000-0000-0000-0000-0000000000aa")
TEAM = uuid.UUID("00000000-0000-0000-0000-0000000000bb")
SHA = "b" * 64


def _row(i: int, *, name="/home/u/a.py", kind="tool_read", direction="OUT", ts=None, sha=None):
    return SimpleNamespace(
        id=i, request_id=f"req-{i}", seq=0, direction=direction, kind=kind, name=name,
        media_type=None, size_bytes=12 if sha else None, sha256=sha, tool_name="Read",
        user_id=USER, team_id=TEAM, client="claude-code",
        requested_at=ts or datetime(2026, 12, 8, 1, 0, i % 60, tzinfo=timezone.utc),
    )


class _Result:
    def __init__(self, rows):
        self._rows = rows

    def all(self):
        return self._rows


def _install_session(test_app, rows):
    """execute 에 들어온 문장을 captured 에 모으고 rows 를 돌려주는 세션으로 교체."""
    captured: list = []

    async def _override(request: Request):
        session = AsyncMock()
        session.info = {}

        async def _execute(stmt, *a, **k):
            captured.append(stmt)
            return _Result(rows)

        session.execute = AsyncMock(side_effect=_execute)
        session.in_transaction = MagicMock(return_value=False)
        session.commit = AsyncMock()
        session.rollback = AsyncMock()
        setattr(request.state, SESSION_STATE_ATTR, session)
        yield session

    test_app.dependency_overrides[get_db_session] = _override
    return captured


def _sql(stmt) -> str:
    return str(stmt.compile(dialect=postgresql.dialect(), compile_kwargs={"literal_binds": True}))


# ───────────── 인가 ─────────────


@pytest.mark.asyncio
@pytest.mark.parametrize("path", ["/admin/monitoring/files", "/admin/monitoring/requests/req-1/files"])
async def test_only_admin_can_read(client, admin_headers, leader_headers, dev_headers, path):
    assert (await client.get(path)).status_code in (401, 403)
    assert (await client.get(path, headers={"Authorization": "Bearer nope"})).status_code in (401, 403)
    assert (await client.get(path, headers=dev_headers)).status_code == 403
    assert (await client.get(path, headers=leader_headers)).status_code == 403
    assert (await client.get(path, headers=admin_headers)).status_code == 200


# ───────────── 응답 모양 / 조인 ─────────────


@pytest.mark.asyncio
async def test_list_returns_items_with_user_join_and_null_safety(test_app, client, admin_headers):
    rows = [
        (_row(2, name="a.pdf", kind="document", direction="IN", sha=SHA), "dev@example.com", "Dev One"),
        (_row(1, name=None, kind="image", direction="IN"), None, None),
    ]
    _install_session(test_app, rows)
    res = await client.get("/admin/monitoring/files", headers=admin_headers)
    assert res.status_code == 200, res.text
    body = res.json()
    first, second = body["items"]
    assert first["name"] == "a.pdf" and first["sha256"] == SHA and first["size_bytes"] == 12
    assert first["user_email"] == "dev@example.com" and first["user_id"] == str(USER)
    assert first["requested_at"].startswith("2026-12-08T01:00:02")
    assert second["name"] is None and second["user_email"] is None and second["sha256"] is None
    assert body["pagination"] == {"cursor": None, "limit": 50, "has_more": False}


@pytest.mark.asyncio
async def test_files_of_one_request_are_filtered_by_request_id_and_ordered(test_app, client, admin_headers):
    captured = _install_session(test_app, [(_row(5), "x@example.com", "X")])
    res = await client.get("/admin/monitoring/requests/req-5/files", headers=admin_headers)
    assert res.status_code == 200 and res.json()["items"][0]["request_id"] == "req-5"
    sql = _sql(captured[0])
    assert "request_files.request_id = 'req-5'" in sql and "ORDER BY usage.request_files.seq" in sql


# ───────────── 필터 ─────────────


@pytest.mark.asyncio
async def test_every_filter_reaches_the_sql(test_app, client, admin_headers):
    captured = _install_session(test_app, [])
    params = {
        "start": "2026-12-01T00:00:00Z", "end": "2026-12-08T00:00:00Z",
        "user_id": str(USER), "team_id": str(TEAM), "name": "report",
        "kind": "document", "direction": "IN", "limit": "10",
    }
    res = await client.get("/admin/monitoring/files", params=params, headers=admin_headers)
    assert res.status_code == 200, res.text
    sql = _sql(captured[0])
    assert "request_files.requested_at >= '2026-12-01 00:00:00+00:00'" in sql
    assert "request_files.requested_at < '2026-12-08 00:00:00+00:00'" in sql
    assert f"request_files.user_id = '{USER}'" in sql
    assert f"request_files.team_id = '{TEAM}'" in sql
    assert "ILIKE '%%report%%'" in sql
    assert "request_files.kind = 'document'" in sql and "request_files.direction = 'IN'" in sql
    assert "LIMIT 11" in sql  # limit + 1 로 has_more 판단
    assert "ORDER BY usage.request_files.requested_at DESC, usage.request_files.id DESC" in sql


@pytest.mark.asyncio
async def test_no_filter_still_bounds_the_time_range(test_app, client, admin_headers):
    captured = _install_session(test_app, [])
    await client.get("/admin/monitoring/files", headers=admin_headers)
    sql = _sql(captured[0])
    assert "requested_at >=" in sql and "requested_at <" in sql


@pytest.mark.asyncio
async def test_name_search_escapes_like_wildcards(test_app, client, admin_headers):
    captured = _install_session(test_app, [])
    await client.get("/admin/monitoring/files", params={"name": "100%_a\\b"}, headers=admin_headers)
    assert _escape_like("100%_a\\b") == "100\\%\\_a\\\\b"
    assert "ESCAPE" in _sql(captured[0])


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "params",
    [{"kind": "video"}, {"direction": "SIDE"}, {"user_id": "not-a-uuid"}, {"team_id": "x"},
     {"start": "yesterday"}, {"name": ""}, {"name": "x" * 300}],
)
async def test_invalid_filters_are_422(test_app, client, admin_headers, params):
    _install_session(test_app, [])
    res = await client.get("/admin/monitoring/files", params=params, headers=admin_headers)
    assert res.status_code == 422


# ───────────── 페이지네이션 ─────────────


@pytest.mark.asyncio
@pytest.mark.parametrize("bad", ["0", "-1", "201", "1000000"])
async def test_limit_is_bounded(test_app, client, admin_headers, bad):
    _install_session(test_app, [])
    res = await client.get("/admin/monitoring/files", params={"limit": bad}, headers=admin_headers)
    assert res.status_code == 422 and "limit" in res.json()["error"]["message"]


@pytest.mark.asyncio
@pytest.mark.parametrize("ok", ["1", "200"])
async def test_limit_boundaries_are_accepted(test_app, client, admin_headers, ok):
    _install_session(test_app, [])
    res = await client.get("/admin/monitoring/files", params={"limit": ok}, headers=admin_headers)
    assert res.status_code == 200, res.text


@pytest.mark.asyncio
async def test_has_more_gives_a_cursor_that_the_next_request_applies(test_app, client, admin_headers):
    # limit=2 인데 3행이 돌아오면 다음 페이지가 있다.
    rows = [(_row(i), None, None) for i in (30, 20, 10)]
    captured = _install_session(test_app, rows)
    res = await client.get("/admin/monitoring/files", params={"limit": "2"}, headers=admin_headers)
    body = res.json()
    assert [i["id"] for i in body["items"]] == [30, 20]
    assert body["pagination"]["has_more"] is True and body["pagination"]["cursor"]

    cursor = body["pagination"]["cursor"]
    ts, row_id = _decode_files_cursor(cursor)
    assert row_id == 20 and ts == rows[1][0].requested_at

    await client.get("/admin/monitoring/files", params={"cursor": cursor}, headers=admin_headers)
    sql = _sql(captured[-1])
    assert "request_files.id < 20" in sql


def test_cursor_roundtrip():
    row = _row(7, ts=datetime(2026, 12, 8, 3, 4, 5, 678000, tzinfo=timezone.utc))
    assert _decode_files_cursor(_encode_files_cursor(row)) == (row.requested_at, 7)


@pytest.mark.asyncio
@pytest.mark.parametrize("cursor", ["!!!", "bm90LWEtY3Vyc29y", ""])
async def test_garbage_cursor_is_400_not_500(test_app, client, admin_headers, cursor):
    _install_session(test_app, [])
    res = await client.get("/admin/monitoring/files", params={"cursor": cursor}, headers=admin_headers)
    # 빈 cursor 는 "없음" 과 같다(200). 나머지는 앱 규약의 검증 오류(400).
    assert res.status_code == (200 if cursor == "" else 400)


@pytest.mark.asyncio
async def test_start_not_before_end_is_400(test_app, client, admin_headers):
    _install_session(test_app, [])
    res = await client.get(
        "/admin/monitoring/files",
        params={"start": "2026-12-08T00:00:00Z", "end": "2026-12-08T00:00:00Z"}, headers=admin_headers)
    assert res.status_code == 400
