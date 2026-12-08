# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

"""usage.request_files (0046) 영속화 단위 테스트.

  * 파일 이벤트가 있으면 같은 트랜잭션에서 SAVEPOINT 안에 INSERT 한다.
  * 이벤트가 없으면 SQL 이 한 줄도 늘지 않는다(기능 OFF = 오늘과 같다).
  * 이 INSERT 가 실패해도 usage_logs / budget_usages 는 커밋된다(과금 행 보호).
  * 깨진 이벤트는 그 이벤트만 버려지고 엔트리는 파싱된다. 구 gateway 엔트리도 파싱된다.
"""
from __future__ import annotations

from decimal import Decimal
from unittest.mock import AsyncMock, MagicMock

import pytest

from worker.batch_flusher import _INSERT_REQUEST_FILES, BatchFlusher
from worker.schemas.cost_stream import CostStreamEntry

SHA = "a" * 64


def _entry(files=None, request_id="req-1") -> CostStreamEntry:
    raw = dict(
        request_id=request_id,
        user_id="00000000-0000-0000-0000-000000000001",
        team_id="00000000-0000-0000-0000-000000000002",
        dept_id="00000000-0000-0000-0000-000000000003",
        model_alias="claude-sonnet-4-6",
        provider="BEDROCK",
        input_tokens=1,
        output_tokens=1,
        cost_usd=Decimal("0.01"),
        latency_ms=1,
        requested_at="2026-12-08T10:00:00+00:00",
        completed_at="2026-12-08T10:00:01+00:00",
        period="2026-12",
        date="2026-12-08",
        client="claude-code",
    )
    if files is not None:
        raw["files"] = files
    return CostStreamEntry(**raw)


GOOD = {"direction": "IN", "kind": "document", "name": "a.pdf", "media_type": "application/pdf",
        "size_bytes": 10, "sha256": SHA, "tool_name": None}
GOOD_OUT = {"direction": "OUT", "kind": "tool_write", "name": "/p/x.py", "size_bytes": 3,
            "sha256": SHA, "tool_name": "Write"}


def _session(begin_nested_error: Exception | None = None):
    session = AsyncMock()
    session.__aenter__ = AsyncMock(return_value=session)
    session.__aexit__ = AsyncMock(return_value=None)
    session.execute = AsyncMock()
    session.commit = AsyncMock()
    nested = MagicMock()
    nested.__aenter__ = AsyncMock(return_value=None)
    nested.__aexit__ = AsyncMock(return_value=False)
    session.begin_nested = MagicMock(return_value=nested)
    if begin_nested_error is not None:
        session.execute = AsyncMock(
            side_effect=lambda stmt, *a, **k: (_ for _ in ()).throw(begin_nested_error)
            if stmt is _INSERT_REQUEST_FILES
            else None
        )
    return session


def test_insert_sql_is_idempotent_and_names_every_column():
    sql = str(_INSERT_REQUEST_FILES)
    assert "ON CONFLICT (request_id, seq) DO NOTHING" in sql
    for col in ("request_id", "seq", "direction", "kind", "name", "media_type", "size_bytes",
                "sha256", "tool_name", "user_id", "team_id", "client", "requested_at"):
        assert f":{col}" in sql and col in sql


@pytest.mark.asyncio
@pytest.mark.unit
async def test_params_carry_seq_and_request_context():
    session = _session()
    flusher = BatchFlusher(session_factory=MagicMock(), redis=MagicMock())
    await flusher._insert_request_files(session, [_entry([GOOD, GOOD_OUT]), _entry([GOOD], "req-2")])

    stmt, params = session.execute.await_args.args
    assert stmt is _INSERT_REQUEST_FILES
    assert [(p["request_id"], p["seq"]) for p in params] == [("req-1", 0), ("req-1", 1), ("req-2", 0)]
    first = params[0]
    assert first["name"] == "a.pdf" and first["sha256"] == SHA and first["client"] == "claude-code"
    assert first["user_id"] == "00000000-0000-0000-0000-000000000001"
    assert first["requested_at"].isoformat() == "2026-12-08T10:00:00+00:00"
    assert params[1]["tool_name"] == "Write" and params[1]["direction"] == "OUT"
    session.begin_nested.assert_called_once()


@pytest.mark.asyncio
@pytest.mark.unit
async def test_no_files_means_no_sql_and_no_savepoint():
    session = _session()
    flusher = BatchFlusher(session_factory=MagicMock(), redis=MagicMock())
    await flusher._insert_request_files(session, [_entry(), _entry([], "req-2")])
    session.execute.assert_not_called()
    session.begin_nested.assert_not_called()


@pytest.mark.asyncio
@pytest.mark.unit
async def test_a_failing_file_insert_is_swallowed_so_the_ledger_still_commits():
    session = _session(begin_nested_error=RuntimeError('relation "usage.request_files" does not exist'))
    session_factory = MagicMock(return_value=session)
    pipe = MagicMock()
    pipe.execute = AsyncMock()
    redis = MagicMock()
    redis.pipeline = MagicMock(return_value=pipe)
    redis.publish = AsyncMock()

    # _filter_replays 의 SELECT 는 execute 가 None 을 돌려줘도 통과하도록 패치.
    import worker.batch_flusher as bf

    orig = bf._filter_replays
    bf._filter_replays = AsyncMock(side_effect=lambda s, entries: entries)
    try:
        await BatchFlusher(session_factory=session_factory, redis=redis).flush([_entry([GOOD])])
    finally:
        bf._filter_replays = orig

    session.commit.assert_awaited_once()
    stmts = [c.args[0] for c in session.execute.await_args_list]
    assert _INSERT_REQUEST_FILES in stmts  # 시도는 했고
    assert len(stmts) >= 3  # usage_logs INSERT + 파일 INSERT + budget UPSERT 가 모두 시도됐다


@pytest.mark.asyncio
@pytest.mark.unit
async def test_flush_order_is_usage_then_files_then_budget():
    session = _session()
    import worker.batch_flusher as bf

    orig = bf._filter_replays
    bf._filter_replays = AsyncMock(side_effect=lambda s, entries: entries)
    pipe = MagicMock()
    pipe.execute = AsyncMock()
    redis = MagicMock()
    redis.pipeline = MagicMock(return_value=pipe)
    redis.publish = AsyncMock()
    try:
        await BatchFlusher(session_factory=MagicMock(return_value=session), redis=redis).flush(
            [_entry([GOOD])]
        )
    finally:
        bf._filter_replays = orig
    sqls = [str(c.args[0]).lower() for c in session.execute.await_args_list]
    assert "insert into usage.usage_logs" in sqls[0]
    assert "insert into usage.request_files" in sqls[1]
    assert "budget" in sqls[2]


def test_entry_without_files_field_parses_to_empty_list():
    e = _entry()
    assert e.files == []
    raw = e.model_dump(mode="json")
    raw.pop("files")
    assert CostStreamEntry.model_validate(raw).files == []


def test_null_files_from_gateway_is_empty_list():
    raw = _entry().model_dump(mode="json")
    raw["files"] = None
    assert CostStreamEntry.model_validate(raw).files == []


def test_malformed_events_are_dropped_individually_and_never_fail_the_entry():
    bad = [
        "oops", 3, None,
        {"direction": "SIDEWAYS", "kind": "document"},
        {"direction": "IN", "kind": "video"},
        {"direction": "IN", "kind": "document", "name": "n" * 5000, "size_bytes": -4,
         "sha256": "NOT-HEX", "media_type": "m" * 500, "tool_name": 7},
        GOOD,
    ]
    e = _entry(bad)
    assert len(e.files) == 2
    odd = e.files[0]
    assert len(odd.name) == 1024 and odd.size_bytes is None and odd.sha256 is None
    assert len(odd.media_type) == 128 and odd.tool_name is None
    assert e.files[1].name == "a.pdf"


def test_files_not_a_list_becomes_empty():
    assert _entry({"direction": "IN"}).files == []
    assert _entry("x").files == []


def test_files_are_capped_per_entry():
    assert len(_entry([GOOD] * 500).files) == 100


def test_bool_is_not_a_size():
    e = _entry([{**GOOD, "size_bytes": True}])
    assert e.files[0].size_bytes is None
