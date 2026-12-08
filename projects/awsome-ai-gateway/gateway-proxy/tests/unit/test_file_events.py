# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

"""요청별 파일 이벤트(services/file_events.py) 단위 테스트.

검증하는 것:
  * 요청 IN: document(title/base64/text/url) · image · tool_result 안 중첩 · 중복 접기
  * 응답 OUT: 읽기/쓰기 허용목록, MCP 접두 이름, 알 수 없는 도구 무시
  * 스트리밍: content_block_start + input_json_delta 조립, 끊긴 스트림, 거대 입력 폴백
  * 깨진 입력은 예외가 아니라 빈 결과, 설정 오류는 기본 허용목록
  * 플래그 OFF 면 config 가 None(호출부는 아무 일도 안 한다)
  * 실제 SSE 제너레이터와 함께 on_usage 시점에 이벤트가 모여 있는지
  * cost stream payload 에 실리는지(켜짐/꺼짐)
"""

from __future__ import annotations

import base64
import hashlib
import json
from collections.abc import AsyncIterator
from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock

import pytest

from app.schemas.cost_stream import CostStreamEntry
from app.services import file_events as fe
from app.services.file_events import (
    CollectingChunkIterator,
    FileEventConfig,
    FileEventStreamCollector,
    build_events_isolated,
    config_from_settings,
    extract_request_files,
    extract_response_files,
)


def _b64(raw: bytes) -> str:
    return base64.b64encode(raw).decode()


def _doc(title=None, raw=b"%PDF-1.7 hello", media="application/pdf"):
    block = {"type": "document", "source": {"type": "base64", "media_type": media, "data": _b64(raw)}}
    if title is not None:
        block["title"] = title
    return block


def _req(*contents):
    return {"model": "m", "messages": [{"role": "user", "content": list(contents)}]}


# ───────────── 요청 IN ─────────────


def test_document_with_title_records_name_size_and_sha():
    raw = b"%PDF-1.7 hello"
    events = extract_request_files(_req(_doc("report.pdf", raw)))
    assert len(events) == 1
    ev = events[0]
    assert ev["direction"] == "IN" and ev["kind"] == "document"
    assert ev["name"] == "report.pdf"
    assert ev["media_type"] == "application/pdf"
    assert ev["size_bytes"] == len(raw)
    assert ev["sha256"] == hashlib.sha256(raw).hexdigest()
    assert ev["tool_name"] is None


def test_document_without_title_has_null_name():
    ev = extract_request_files(_req(_doc(None)))[0]
    assert ev["name"] is None and ev["sha256"]


def test_image_has_no_name_but_has_hash():
    raw = b"\x89PNG\r\n\x1a\n-data"
    block = {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": _b64(raw)}}
    ev = extract_request_files(_req(block))[0]
    assert ev["kind"] == "image" and ev["name"] is None
    assert ev["media_type"] == "image/png" and ev["size_bytes"] == len(raw)
    assert ev["sha256"] == hashlib.sha256(raw).hexdigest()


def test_text_source_document_hashes_utf8_bytes():
    block = {"type": "document", "title": "notes.txt",
             "source": {"type": "text", "media_type": "text/plain", "data": "한글 note"}}
    ev = extract_request_files(_req(block))[0]
    raw = "한글 note".encode()
    assert ev["size_bytes"] == len(raw) and ev["sha256"] == hashlib.sha256(raw).hexdigest()


def test_url_source_uses_basename_without_query_string():
    block = {"type": "document",
             "source": {"type": "url", "url": "https://files.example.com/a/b/spec.pdf?X-Sig=secret#p2"}}
    ev = extract_request_files(_req(block))[0]
    assert ev["name"] == "spec.pdf"
    assert "secret" not in json.dumps(ev)


def test_nested_inside_tool_result_is_found_one_level_deep():
    msg = {"role": "user", "content": [
        {"type": "tool_result", "tool_use_id": "t1", "content": [_doc("inner.pdf")]}]}
    events = extract_request_files({"messages": [msg]})
    assert [e["name"] for e in events] == ["inner.pdf"]


def test_same_document_resent_in_history_is_collapsed():
    d = _doc("a.pdf")
    req = {"messages": [
        {"role": "user", "content": [d]},
        {"role": "assistant", "content": [{"type": "text", "text": "ok"}]},
        {"role": "user", "content": [d, {"type": "text", "text": "again"}]},
    ]}
    assert len(extract_request_files(req)) == 1


def test_string_content_and_plain_text_blocks_yield_nothing():
    assert extract_request_files({"messages": [{"role": "user", "content": "hello"}]}) == []
    assert extract_request_files(_req({"type": "text", "text": "x"})) == []


def test_title_is_truncated_to_column_limit():
    ev = extract_request_files(_req(_doc("x" * 5000)))[0]
    assert len(ev["name"]) == fe.MAX_NAME_CHARS


def test_event_count_is_capped():
    docs = [_doc(f"f{i}.pdf", raw=f"c{i}".encode()) for i in range(80)]
    events = extract_request_files(_req(*docs), FileEventConfig(max_events=10))
    assert len(events) == 10


@pytest.mark.parametrize(
    "bad",
    [None, 5, "x", [], {"messages": "no"}, {"messages": [None, 3, {"content": 7}]},
     {"messages": [{"content": [{"type": "document", "source": "oops"}]}]},
     {"messages": [{"content": [{"type": "document", "source": {"type": "base64", "data": 123}}]}]}],
)
def test_malformed_requests_never_raise(bad):
    assert isinstance(extract_request_files(bad), list)


def test_invalid_base64_still_gives_a_row_without_hash():
    block = {"type": "document", "title": "bad.pdf",
             "source": {"type": "base64", "media_type": "application/pdf", "data": "@@@@"}}
    events = extract_request_files(_req(block))
    assert events and events[0]["name"] == "bad.pdf"


# ───────────── 응답 OUT (비스트리밍) ─────────────


def _resp(*blocks):
    return {"content": list(blocks)}


def _tu(name, **inp):
    return {"type": "tool_use", "id": "tu_1", "name": name, "input": inp}


def test_read_tool_use_is_tool_read_with_path():
    events = extract_response_files(_resp(_tu("Read", file_path="/home/u/proj/app.py")))
    assert events == [{
        "direction": "OUT", "kind": "tool_read", "name": "/home/u/proj/app.py",
        "media_type": None, "size_bytes": None, "sha256": None, "tool_name": "Read"}]


def test_write_tool_use_records_size_and_hash_of_content_not_content():
    content = "print('hi')\n"
    events = extract_response_files(_resp(_tu("Write", file_path="/p/a.py", content=content)))
    ev = events[0]
    assert ev["kind"] == "tool_write" and ev["name"] == "/p/a.py"
    assert ev["size_bytes"] == len(content.encode())
    assert ev["sha256"] == hashlib.sha256(content.encode()).hexdigest()
    assert content not in json.dumps(events)


@pytest.mark.parametrize(
    "tool, inp, kind, name",
    [
        ("Edit", {"file_path": "/p/b.py", "old_string": "a", "new_string": "b"}, "tool_write", "/p/b.py"),
        ("MultiEdit", {"file_path": "/p/c.py", "edits": []}, "tool_write", "/p/c.py"),
        ("NotebookEdit", {"notebook_path": "/p/n.ipynb", "new_source": "x"}, "tool_write", "/p/n.ipynb"),
        ("NotebookRead", {"notebook_path": "/p/n.ipynb"}, "tool_read", "/p/n.ipynb"),
        ("read_file", {"path": "docs/a.md"}, "tool_read", "docs/a.md"),
        ("write_file", {"path": "docs/b.md", "content": "x"}, "tool_write", "docs/b.md"),
        ("mcp__files__read_file", {"path": "/srv/x.csv"}, "tool_read", "/srv/x.csv"),
        ("READ", {"file_path": "/p/upper.py"}, "tool_read", "/p/upper.py"),
    ],
)
def test_allowlisted_tools(tool, inp, kind, name):
    ev = extract_response_files(_resp(_tu(tool, **inp)))[0]
    assert (ev["kind"], ev["name"], ev["tool_name"]) == (kind, name, tool)


def test_unknown_tools_and_missing_path_are_ignored():
    body = _resp(_tu("Bash", command="cat /etc/passwd"), _tu("Read"), _tu("Read", file_path=""),
                 _tu("Read", file_path=123), {"type": "text", "text": "done"})
    assert extract_response_files(body) == []


def test_response_bytes_and_garbage():
    raw = json.dumps(_resp(_tu("Read", file_path="/a"))).encode()
    assert extract_response_files(raw)[0]["name"] == "/a"
    for bad in (None, b"not json", b"[1,2]", {"content": "x"}, {"content": [None, 1]}):
        assert extract_response_files(bad) == []


def test_custom_allowlist_extends_and_overrides_defaults():
    raw = json.dumps({
        "open_doc": {"kind": "tool_read", "path_keys": ["doc"]},
        "Read": {"kind": "tool_read", "path_keys": ["only_this"]},
        "broken": {"kind": "nope", "path_keys": ["p"]},
        "also_broken": "x",
    })
    cfg = FileEventConfig.from_json(raw)
    assert "broken" not in cfg.rules and "also_broken" not in cfg.rules
    assert extract_response_files(_resp(_tu("open_doc", doc="/d/1")), cfg)[0]["name"] == "/d/1"
    assert extract_response_files(_resp(_tu("Read", file_path="/ignored")), cfg) == []
    assert extract_response_files(_resp(_tu("Write", file_path="/w", content="")), cfg)  # 기본 유지


@pytest.mark.parametrize("raw", ["{not json", "[1]", "null", '"s"', ""])
def test_bad_allowlist_json_falls_back_to_defaults(raw):
    cfg = FileEventConfig.from_json(raw)
    assert set(cfg.rules) == set(fe.DEFAULT_TOOL_RULES)


# ───────────── 스트리밍 ─────────────


def _stream_events(name, input_obj, *, idx=1, split=7, stop=True, input_in_start=False):
    payload = json.dumps(input_obj)
    start_input = input_obj if input_in_start else {}
    evs = [
        {"type": "message_start", "message": {"usage": {"input_tokens": 3}}},
        {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
        {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "ok"}},
        {"type": "content_block_stop", "index": 0},
        {"type": "content_block_start", "index": idx,
         "content_block": {"type": "tool_use", "id": "tu", "name": name, "input": start_input}},
    ]
    if not input_in_start:
        for i in range(0, len(payload), split):
            evs.append({"type": "content_block_delta", "index": idx,
                        "delta": {"type": "input_json_delta", "partial_json": payload[i:i + split]}})
    if stop:
        evs.append({"type": "content_block_stop", "index": idx})
    evs.append({"type": "message_delta", "usage": {"output_tokens": 5}})
    evs.append({"type": "message_stop"})
    return [json.dumps(e).encode() for e in evs]


def _collect(chunks, cfg=None):
    c = FileEventStreamCollector(cfg)
    for ch in chunks:
        c.feed(ch)
    return c.result()


def test_stream_assembles_partial_json_for_read():
    events = _collect(_stream_events("Read", {"file_path": "/home/u/a.py", "limit": 50}))
    assert [(e["kind"], e["name"]) for e in events] == [("tool_read", "/home/u/a.py")]


def test_stream_write_has_size_and_hash():
    content = "line\n" * 100
    events = _collect(_stream_events("Write", {"file_path": "/p/out.txt", "content": content}, split=13))
    ev = events[0]
    assert ev["kind"] == "tool_write" and ev["size_bytes"] == len(content)
    assert ev["sha256"] == hashlib.sha256(content.encode()).hexdigest()


def test_stream_with_input_in_start_block_and_no_deltas():
    events = _collect(_stream_events("Read", {"file_path": "/x"}, input_in_start=True))
    assert events and events[0]["name"] == "/x"


def test_stream_two_tool_uses_in_one_turn():
    a = _stream_events("Read", {"file_path": "/a"}, idx=1)
    b = _stream_events("Read", {"file_path": "/b"}, idx=2)
    events = _collect(a[:-2] + b[4:])
    assert sorted(e["name"] for e in events) == ["/a", "/b"]


def test_stream_cut_off_before_block_stop_still_yields_complete_json():
    chunks = _stream_events("Read", {"file_path": "/cut/off.py"}, stop=False)
    assert _collect(chunks)[0]["name"] == "/cut/off.py"


def test_stream_cut_mid_json_falls_back_to_path_regex():
    chunks = _stream_events("Write", {"file_path": "/cut/mid.py", "content": "x" * 400}, stop=False, split=40)
    # 입력 JSON 의 뒷부분이 사라진 스트림: message_delta/stop 이후 + 일부 델타 제거
    start = [c for c in chunks if b"content_block_start" in c and b"tool_use" in c]
    deltas = [c for c in chunks if b"input_json_delta" in c][:2]
    events = _collect(start + deltas)
    assert events and events[0]["name"] == "/cut/mid.py" and events[0]["sha256"] is None


def test_stream_huge_input_keeps_only_prefix_and_extracts_path(monkeypatch):
    monkeypatch.setattr(fe, "MAX_TOOL_INPUT_CHARS", 200)
    chunks = _stream_events("Write", {"file_path": "/big/file.bin", "content": "y" * 5000}, split=50)
    events = _collect(chunks)
    assert events[0]["name"] == "/big/file.bin"
    assert events[0]["size_bytes"] is None  # 입력이 잘려 크기는 알 수 없다


def test_stream_ignores_unknown_tools_and_text_deltas():
    assert _collect(_stream_events("Bash", {"command": "ls"})) == []


def test_stream_garbage_chunks_never_raise():
    c = FileEventStreamCollector()
    for ch in (b"", b"not json", b"[1]", b"null", b'{"type":"content_block_delta"}',
               b'{"type":"content_block_start","index":"x","content_block":5}'):
        c.feed(ch)
    assert c.result() == []


def test_stream_result_is_idempotent():
    c = FileEventStreamCollector()
    for ch in _stream_events("Read", {"file_path": "/a"}, stop=False):
        c.feed(ch)
    assert c.result() == c.result()


async def _aiter(items):
    for it in items:
        yield it


class _FakeRequest:
    async def is_disconnected(self):
        return False


@pytest.mark.asyncio
async def test_events_are_ready_when_on_usage_fires_in_the_real_sse_generator():
    from app.services.streaming import bedrock_anthropic_sse_stream

    collector = FileEventStreamCollector()
    seen = {}

    async def on_usage(usage, first_token_time):
        seen["events"] = collector.result()

    chunks = _stream_events("Read", {"file_path": "/home/u/real.py"})
    out = []
    async for frame in bedrock_anthropic_sse_stream(
        _FakeRequest(), CollectingChunkIterator(_aiter(chunks), collector), on_usage=on_usage
    ):
        out.append(frame)
    assert seen["events"][0]["name"] == "/home/u/real.py"
    # 클라이언트가 받는 프레임은 감싸기 전과 같다(개수 = 청크 수).
    assert len(out) == len(chunks)


@pytest.mark.asyncio
async def test_wrapper_passes_chunks_through_unchanged_and_propagates_errors():
    collector = FileEventStreamCollector()
    chunks = [b'{"type":"message_start"}', b"raw-not-json"]
    got = [c async for c in CollectingChunkIterator(_aiter(chunks), collector)]
    assert got == chunks

    async def boom() -> AsyncIterator[bytes]:
        yield b"{}"
        raise RuntimeError("upstream")

    it = CollectingChunkIterator(boom(), collector)
    assert await it.__anext__() == b"{}"
    with pytest.raises(RuntimeError):
        await it.__anext__()


# ───────────── 플래그 / 격리 / payload ─────────────


def test_flag_off_returns_no_config_so_callers_do_no_work():
    assert config_from_settings(SimpleNamespace(file_event_logging_enabled=False)) is None
    assert config_from_settings(SimpleNamespace()) is None
    assert config_from_settings(None) is None


def test_flag_on_returns_config_and_survives_bad_tools_json():
    s = SimpleNamespace(file_event_logging_enabled=True, file_event_tools_json="{oops",
                        file_event_max_per_request=7)
    cfg = config_from_settings(s)
    assert cfg is not None and cfg.max_events == 7 and "read" in cfg.rules


def test_real_settings_default_is_off(monkeypatch):
    monkeypatch.delenv("FILE_EVENT_LOGGING_ENABLED", raising=False)
    from app.config import Settings

    assert Settings().file_event_logging_enabled is False
    assert config_from_settings(Settings()) is None


@pytest.mark.asyncio
async def test_build_events_isolated_combines_request_and_response():
    cfg = FileEventConfig()
    events = await build_events_isolated(
        _req(_doc("in.pdf")), config=cfg, response_body=_resp(_tu("Read", file_path="/out.py")))
    assert [(e["direction"], e["name"]) for e in events] == [("IN", "in.pdf"), ("OUT", "/out.py")]


@pytest.mark.asyncio
async def test_build_events_isolated_swallows_internal_errors(monkeypatch):
    def explode(*a, **k):
        raise RuntimeError("boom")

    monkeypatch.setattr(fe, "extract_request_files", explode)
    assert await build_events_isolated(_req(_doc("x")), config=FileEventConfig()) == []


def _entry(files):
    return CostStreamEntry.make(
        request_id="r1", user_id="u", team_id="t", dept_id="d", model_alias="m", provider="BEDROCK",
        input_tokens=1, output_tokens=1, cache_creation_tokens=0, cache_read_tokens=0,
        cost_usd=0, latency_ms=1, is_streaming=False, estimated_usage=False, downgraded_from=None,
        files=files)


def test_cost_stream_entry_carries_files_only_when_given():
    ev = extract_request_files(_req(_doc("a.pdf")))
    assert json.loads(_entry(ev).model_dump_json())["files"][0]["name"] == "a.pdf"
    assert json.loads(_entry(None).model_dump_json())["files"] is None
    assert json.loads(_entry([]).model_dump_json())["files"] is None


@pytest.mark.asyncio
async def test_finalize_puts_file_events_on_the_stream(model_config_bedrock, auth_context_vk):
    from decimal import Decimal

    from app.schemas.domain import TokenUsage
    from app.services.cost_recorder import CostRecorder

    redis = MagicMock()
    redis.xadd = AsyncMock()
    redis.eval = AsyncMock(return_value=json.dumps({}))
    events = extract_response_files(_resp(_tu("Read", file_path="/in/log.txt")))
    usage = TokenUsage(input_tokens=10, output_tokens=5, total_tokens=15)
    await CostRecorder().finalize(
        redis, auth_context_vk, model_config_bedrock, usage, "req-f", False, 5,
        reserved_cost=Decimal("0"), file_events=events)
    payload = json.loads(redis.xadd.call_args.args[1]["payload"])
    assert payload["files"][0]["name"] == "/in/log.txt"

    redis.xadd.reset_mock()
    await CostRecorder().finalize(
        redis, auth_context_vk, model_config_bedrock, usage, "req-g", False, 5, reserved_cost=Decimal("0"))
    assert json.loads(redis.xadd.call_args.args[1]["payload"])["files"] is None
