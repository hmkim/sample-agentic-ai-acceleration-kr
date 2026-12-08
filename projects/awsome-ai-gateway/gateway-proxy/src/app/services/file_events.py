# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

"""요청별 파일 이벤트 추출 — 어떤 파일이 이 요청에 관여했는지(이름·종류·크기·sha256)만 남긴다.

관리자가 로그를 볼 때 "이 요청이 어떤 파일을 다뤘는가" 를 알 수 있게 한다. **파일 내용은
저장하지 않는다**(이름/미디어 타입/크기/해시/도구 이름만). 원본이 필요하면 본문 로깅이 켜져
있을 때 request_id 로 본문 로그에서 찾는다(docs/file-event-logging.md).

세 가지 신호(Anthropic Messages 형식):
  1. 요청 ``messages[].content[]`` 의 ``document`` / ``image`` 블록 → direction=IN
     (document 는 ``title`` 이 있으면 이름, image 는 이름 없음).
  2. 응답의 ``tool_use`` 중 읽기 도구(Read / read_file / NotebookRead 등) → kind=tool_read, OUT.
     결과 텍스트(``tool_result``)에는 이름이 없고 같은 읽기가 이후 요청 이력에 반복되므로
     **tool_use 쪽에서 한 번만** 기록한다.
  3. 응답의 ``tool_use`` 중 쓰기 도구(Write / Edit / write_file / NotebookEdit 등) →
     kind=tool_write, OUT. 쓰는 내용의 크기·sha256 은 남기고 내용은 버린다.

설계 원칙:
  - **기본 OFF**(``file_event_logging_enabled``). 꺼져 있으면 이 모듈은 호출되지 않는다.
  - **격리**: 어떤 입력에서도 예외를 밖으로 내지 않는다. 호출부는 결과가 비면 아무 일도 안 한다.
  - **허용목록 방식**: 파일 경로로 취급하는 도구 이름/인자 키는 설정 가능한 허용목록뿐이다.
    목록에 없는 도구는 무시한다.
  - 스트리밍은 ``content_block_start`` + ``input_json_delta`` 조각을 모아 블록이 끝날 때 파싱한다.
"""

from __future__ import annotations

import base64
import binascii
import hashlib
import json
import re
from collections.abc import AsyncIterator
from dataclasses import dataclass, field
from typing import Any

import structlog

logger = structlog.get_logger(__name__)

KIND_DOCUMENT = "document"
KIND_IMAGE = "image"
KIND_TOOL_READ = "tool_read"
KIND_TOOL_WRITE = "tool_write"
_KINDS = (KIND_DOCUMENT, KIND_IMAGE, KIND_TOOL_READ, KIND_TOOL_WRITE)

#: 요청당 기록할 이벤트 상한(폭주 방지). 넘으면 앞에서부터 자른다.
MAX_EVENTS_PER_REQUEST = 50
#: 이름(title/경로) 절단 상한(문자). DB 컬럼 상한과 같다.
MAX_NAME_CHARS = 1024
#: base64 문자열이 이보다 길면 크기만 계산하고 sha256 은 건너뛴다(이벤트 루프 점유 방지).
MAX_HASH_B64_CHARS = 48 * 1024 * 1024
#: 스트리밍 tool_use 한 블록의 입력 JSON 누적 상한(문자). 넘으면 앞부분만 남긴다.
MAX_TOOL_INPUT_CHARS = 8 * 1024 * 1024
#: 앞부분만 남길 때 보존하는 길이. 경로 키는 보통 입력 JSON 맨 앞에 온다.
_PREFIX_KEEP_CHARS = 8192
#: 한 스트림에서 동시에 추적하는 tool_use 블록 수 / 누적 총량 상한.
MAX_TRACKED_BLOCKS = 64
MAX_TOTAL_INPUT_CHARS = 32 * 1024 * 1024


@dataclass(frozen=True)
class ToolRule:
    """허용목록 한 줄: 이 도구는 어떤 종류이며 경로/내용은 어느 인자 키에 있는가."""

    kind: str  # tool_read | tool_write
    path_keys: tuple[str, ...]
    content_keys: tuple[str, ...] = ()


#: 기본 허용목록. 이름은 소문자 비교. MCP 도구(``mcp__<server>__<tool>``)는 마지막 ``__`` 뒤
#: 이름으로도 찾는다.
DEFAULT_TOOL_RULES: dict[str, ToolRule] = {
    # Claude Code
    "read": ToolRule(KIND_TOOL_READ, ("file_path", "path")),
    "notebookread": ToolRule(KIND_TOOL_READ, ("notebook_path", "file_path", "path")),
    "write": ToolRule(KIND_TOOL_WRITE, ("file_path", "path"), ("content",)),
    "edit": ToolRule(KIND_TOOL_WRITE, ("file_path", "path"), ("new_string",)),
    "multiedit": ToolRule(KIND_TOOL_WRITE, ("file_path", "path")),
    "notebookedit": ToolRule(
        KIND_TOOL_WRITE, ("notebook_path", "file_path", "path"), ("new_source",)
    ),
    # Cowork / 일반 MCP 파일 도구
    "read_file": ToolRule(KIND_TOOL_READ, ("path", "file_path")),
    "write_file": ToolRule(KIND_TOOL_WRITE, ("path", "file_path"), ("content",)),
    "edit_file": ToolRule(KIND_TOOL_WRITE, ("path", "file_path"), ("new_string", "content")),
}


@dataclass(frozen=True)
class FileEventConfig:
    """추출기 설정. ``from_json`` 은 잘못된 입력에서도 기본값으로 안전하게 떨어진다."""

    rules: dict[str, ToolRule] = field(default_factory=lambda: dict(DEFAULT_TOOL_RULES))
    max_events: int = MAX_EVENTS_PER_REQUEST

    @classmethod
    def from_json(cls, raw: str | None, *, max_events: int = MAX_EVENTS_PER_REQUEST) -> FileEventConfig:
        """``{"tool_name": {"kind": "tool_read|tool_write", "path_keys": [...], "content_keys": [...]}}``.

        **기본 허용목록에 더하는(덮어쓰는) 방식**이다. 항목 하나가 잘못되면 그 항목만 버린다.
        빈 문자열/None 은 기본값 그대로. JSON 자체가 깨졌으면 로그만 남기고 기본값 — 설정 오타로
        게이트웨이가 못 뜨거나 요청이 실패해서는 안 된다.
        """
        rules = dict(DEFAULT_TOOL_RULES)
        if raw and raw.strip():
            try:
                parsed = json.loads(raw)
                if not isinstance(parsed, dict):
                    raise ValueError("not an object")
                for name, spec in parsed.items():
                    rule = _parse_rule(spec)
                    if isinstance(name, str) and name.strip() and rule is not None:
                        rules[name.strip().lower()] = rule
            except Exception:
                logger.warning("file_event_tools_config_invalid")
        return cls(rules=rules, max_events=max(1, int(max_events)))


def _parse_rule(spec: Any) -> ToolRule | None:
    if not isinstance(spec, dict):
        return None
    kind = spec.get("kind")
    path_keys = spec.get("path_keys")
    if kind not in (KIND_TOOL_READ, KIND_TOOL_WRITE):
        return None
    if not isinstance(path_keys, list) or not path_keys:
        return None
    if not all(isinstance(k, str) and k for k in path_keys):
        return None
    content_keys = spec.get("content_keys") or []
    if not isinstance(content_keys, list) or not all(isinstance(k, str) for k in content_keys):
        content_keys = []
    return ToolRule(kind, tuple(path_keys), tuple(content_keys))


_CONFIG_CACHE: dict[tuple[str, int], FileEventConfig] = {}


def config_from_settings(settings: Any) -> FileEventConfig | None:
    """기능이 꺼져 있으면 None(호출부는 아무것도 하지 않는다). 켜져 있으면 캐시된 설정.

    설정 오류는 None 이 아니라 기본 허용목록으로 떨어진다(``FileEventConfig.from_json``).
    """
    try:
        if not getattr(settings, "file_event_logging_enabled", False):
            return None
        raw = getattr(settings, "file_event_tools_json", "") or ""
        limit = int(getattr(settings, "file_event_max_per_request", MAX_EVENTS_PER_REQUEST))
        key = (raw, limit)
        cfg = _CONFIG_CACHE.get(key)
        if cfg is None:
            cfg = FileEventConfig.from_json(raw, max_events=limit)
            _CONFIG_CACHE[key] = cfg
        return cfg
    except Exception:
        logger.warning("file_event_config_failed", exc_info=True)
        return None


# ───────────────────────────── 공통 헬퍼 ─────────────────────────────


def _clean_name(value: Any) -> str | None:
    if not isinstance(value, str):
        return None
    value = value.strip()
    if not value:
        return None
    return value[:MAX_NAME_CHARS]


def _event(
    direction: str,
    kind: str,
    *,
    name: str | None = None,
    media_type: str | None = None,
    size_bytes: int | None = None,
    sha256: str | None = None,
    tool_name: str | None = None,
) -> dict[str, Any]:
    return {
        "direction": direction,
        "kind": kind,
        "name": name,
        "media_type": media_type[:128] if isinstance(media_type, str) else None,
        "size_bytes": size_bytes,
        "sha256": sha256,
        "tool_name": tool_name[:128] if isinstance(tool_name, str) else None,
    }


def _b64_decoded_len(data: str) -> int:
    n = len(data)
    pad = 2 if data.endswith("==") else 1 if data.endswith("=") else 0
    return max(0, n * 3 // 4 - pad)


def _b64_size_and_hash(data: str) -> tuple[int | None, str | None]:
    size = _b64_decoded_len(data)
    if len(data) > MAX_HASH_B64_CHARS:
        return size, None
    try:
        raw = base64.b64decode(data, validate=False)
    except (binascii.Error, ValueError):
        return size, None
    return len(raw), hashlib.sha256(raw).hexdigest()


def _text_size_and_hash(text: str) -> tuple[int, str]:
    raw = text.encode("utf-8", errors="replace")
    return len(raw), hashlib.sha256(raw).hexdigest()


def _url_basename(url: str) -> str | None:
    """URL 소스 문서의 이름: 쿼리/프래그먼트를 버린 마지막 경로 조각(서명 URL 의 토큰 보호)."""
    path = url.split("#", 1)[0].split("?", 1)[0].rstrip("/")
    seg = path.rsplit("/", 1)[-1]
    return _clean_name(seg)


def _media_block_event(block: dict) -> dict | None:
    btype = block.get("type")
    kind = KIND_DOCUMENT if btype == "document" else KIND_IMAGE
    source = block.get("source")
    source = source if isinstance(source, dict) else {}
    name = _clean_name(block.get("title")) if kind == KIND_DOCUMENT else None
    media_type = source.get("media_type")
    size: int | None = None
    digest: str | None = None
    stype = source.get("type")
    data = source.get("data")
    if stype == "base64" and isinstance(data, str):
        size, digest = _b64_size_and_hash(data)
    elif stype == "text" and isinstance(data, str):
        size, digest = _text_size_and_hash(data)
        media_type = media_type or "text/plain"
    elif stype == "url" and isinstance(source.get("url"), str):
        name = name or _url_basename(source["url"])
    elif stype == "file":
        # Files API 참조: 이름 대신 file_id 가 있다. 내용은 게이트웨이를 지나지 않는다.
        name = name or _clean_name(source.get("file_id"))
    elif stype == "content":
        pass
    return _event("IN", kind, name=name, media_type=media_type, size_bytes=size, sha256=digest)


def _walk_blocks(content: Any, out: list[dict], depth: int = 0) -> None:
    """content 가 리스트면 document/image 블록을 모은다. tool_result 안 중첩은 1단계까지."""
    if not isinstance(content, list):
        return
    for block in content:
        if not isinstance(block, dict):
            continue
        btype = block.get("type")
        if btype in ("document", "image"):
            ev = _media_block_event(block)
            if ev is not None:
                out.append(ev)
        elif btype == "tool_result" and depth == 0:
            _walk_blocks(block.get("content"), out, depth + 1)


def _dedup(events: list[dict]) -> list[dict]:
    """한 요청 안 중복(같은 방향/종류/이름/해시/도구)을 접는다. 순서 유지."""
    seen: set[tuple] = set()
    result: list[dict] = []
    for ev in events:
        key = (
            ev["direction"], ev["kind"], ev["name"], ev["sha256"],
            ev["tool_name"], ev["size_bytes"] if ev["sha256"] is None else None,
        )
        if key in seen:
            continue
        seen.add(key)
        result.append(ev)
    return result


# ───────────────────────────── 요청(IN) ─────────────────────────────


def extract_request_files(
    req_data: Any, config: FileEventConfig | None = None
) -> list[dict[str, Any]]:
    """요청 본문에서 document / image 블록을 이벤트로. 실패하면 빈 리스트(예외 없음)."""
    cfg = config or FileEventConfig()
    try:
        if not isinstance(req_data, dict):
            return []
        events: list[dict] = []
        messages = req_data.get("messages")
        if isinstance(messages, list):
            for msg in messages:
                if isinstance(msg, dict):
                    _walk_blocks(msg.get("content"), events)
        return _dedup(events)[: cfg.max_events]
    except Exception:
        logger.warning("file_event_request_extract_failed", exc_info=True)
        return []


# ───────────────────────────── 응답(OUT) ─────────────────────────────


def _rule_for(tool_name: Any, cfg: FileEventConfig) -> ToolRule | None:
    if not isinstance(tool_name, str):
        return None
    lowered = tool_name.strip().lower()
    rule = cfg.rules.get(lowered)
    if rule is None and "__" in lowered:
        rule = cfg.rules.get(lowered.rsplit("__", 1)[-1])
    return rule


def tool_use_to_event(
    tool_name: Any, tool_input: Any, cfg: FileEventConfig
) -> dict[str, Any] | None:
    """tool_use 한 건 → 이벤트. 허용목록에 없거나 경로 키가 없으면 None."""
    rule = _rule_for(tool_name, cfg)
    if rule is None or not isinstance(tool_input, dict):
        return None
    name = None
    for key in rule.path_keys:
        name = _clean_name(tool_input.get(key))
        if name:
            break
    if name is None:
        return None
    size = digest = None
    if rule.kind == KIND_TOOL_WRITE:
        for key in rule.content_keys:
            content = tool_input.get(key)
            if isinstance(content, str):
                size, digest = _text_size_and_hash(content)
                break
    return _event("OUT", rule.kind, name=name, size_bytes=size, sha256=digest, tool_name=tool_name)


def extract_response_files(
    response_body: Any, config: FileEventConfig | None = None
) -> list[dict[str, Any]]:
    """비스트리밍 응답(content[] 의 tool_use)에서 파일 이벤트를. 실패하면 빈 리스트."""
    cfg = config or FileEventConfig()
    try:
        if isinstance(response_body, (bytes, bytearray)):
            response_body = json.loads(response_body)
        if not isinstance(response_body, dict):
            return []
        blocks = response_body.get("content")
        if not isinstance(blocks, list):
            return []
        events: list[dict] = []
        for block in blocks:
            if isinstance(block, dict) and block.get("type") == "tool_use":
                ev = tool_use_to_event(block.get("name"), block.get("input"), cfg)
                if ev is not None:
                    events.append(ev)
        return _dedup(events)[: cfg.max_events]
    except Exception:
        logger.warning("file_event_response_extract_failed", exc_info=True)
        return []


# ───────────────────────────── 스트리밍(OUT) ─────────────────────────────

_PATH_FALLBACK_RE = re.compile(
    r'"(file_path|path|notebook_path)"\s*:\s*"((?:[^"\\]|\\.)*)"'
)


@dataclass
class _Block:
    name: Any
    parts: list[str] = field(default_factory=list)
    size: int = 0
    truncated: bool = False


class FileEventStreamCollector:
    """스트림의 JSON 이벤트 청크를 하나씩 받아 tool_use 입력을 모은다.

    ``feed(chunk)`` 는 절대 예외를 내지 않는다. 블록이 끝나거나(``content_block_stop``) 스트림이
    중간에 끊긴 채 ``result()`` 가 불리면 그때 입력 JSON 을 파싱한다. 입력이 너무 커서 앞부분만
    남긴 블록은 정규식으로 경로만 건진다(크기/해시는 알 수 없음).
    """

    def __init__(self, config: FileEventConfig | None = None) -> None:
        self._cfg = config or FileEventConfig()
        self._blocks: dict[int, _Block] = {}
        self._events: list[dict] = []
        self._total_chars = 0

    def feed(self, chunk: bytes | str) -> None:
        try:
            data = json.loads(chunk)
        except Exception:
            return
        try:
            self._handle(data)
        except Exception:
            logger.warning("file_event_stream_feed_failed", exc_info=True)

    def _handle(self, data: Any) -> None:
        if not isinstance(data, dict):
            return
        etype = data.get("type")
        idx = data.get("index")
        if etype == "content_block_start":
            cb = data.get("content_block")
            if (
                isinstance(cb, dict)
                and cb.get("type") == "tool_use"
                and isinstance(idx, int)
                and _rule_for(cb.get("name"), self._cfg) is not None
                and len(self._blocks) < MAX_TRACKED_BLOCKS
            ):
                block = _Block(name=cb.get("name"))
                initial = cb.get("input")
                if isinstance(initial, dict) and initial:
                    # 일부 상류는 start 에 입력을 통째로 싣는다(델타 없음).
                    block.parts.append(json.dumps(initial))
                self._blocks[idx] = block
        elif etype == "content_block_delta":
            block = self._blocks.get(idx) if isinstance(idx, int) else None
            delta = data.get("delta")
            if block is None or not isinstance(delta, dict):
                return
            piece = delta.get("partial_json")
            if delta.get("type") != "input_json_delta" or not isinstance(piece, str):
                return
            self._append(block, piece)
        elif etype == "content_block_stop":
            block = self._blocks.pop(idx, None) if isinstance(idx, int) else None
            if block is not None:
                self._finish(block)

    def _append(self, block: _Block, piece: str) -> None:
        if block.truncated:
            return
        if (
            block.size + len(piece) > MAX_TOOL_INPUT_CHARS
            or self._total_chars + len(piece) > MAX_TOTAL_INPUT_CHARS
        ):
            joined = "".join(block.parts)[:_PREFIX_KEEP_CHARS]
            self._total_chars -= block.size
            block.parts = [joined]
            block.size = len(joined)
            self._total_chars += block.size
            block.truncated = True
            return
        block.parts.append(piece)
        block.size += len(piece)
        self._total_chars += len(piece)

    def _finish(self, block: _Block) -> None:
        self._total_chars -= block.size
        raw = "".join(block.parts)
        event = None
        if not block.truncated:
            try:
                parsed = json.loads(raw) if raw.strip() else {}
                event = tool_use_to_event(block.name, parsed, self._cfg)
            except Exception:
                event = None
        if event is None and raw:
            event = self._fallback_event(block.name, raw)
        if event is not None and len(self._events) < self._cfg.max_events:
            self._events.append(event)

    def _fallback_event(self, tool_name: Any, raw: str) -> dict | None:
        """잘렸거나 끊긴 입력 JSON 에서 경로 키만 정규식으로 건진다."""
        rule = _rule_for(tool_name, self._cfg)
        if rule is None:
            return None
        found = {m.group(1): m.group(2) for m in _PATH_FALLBACK_RE.finditer(raw[:_PREFIX_KEEP_CHARS])}
        for key in rule.path_keys:
            if key in found:
                try:
                    value = json.loads(f'"{found[key]}"')
                except Exception:
                    value = found[key]
                return tool_use_to_event(tool_name, {key: value}, self._cfg)
        return None

    def result(self) -> list[dict[str, Any]]:
        """지금까지의 이벤트. 아직 안 닫힌 블록(끊긴 스트림)도 가능한 만큼 거둔다. 멱등."""
        try:
            for idx in list(self._blocks):
                self._finish(self._blocks.pop(idx))
            return _dedup(self._events)[: self._cfg.max_events]
        except Exception:
            logger.warning("file_event_stream_result_failed", exc_info=True)
            return []


class CollectingChunkIterator:
    """상류 청크 이터레이터를 감싸 각 청크를 collector 에 먹이고 그대로 흘려보낸다.

    제너레이터가 아니라 클래스인 이유: ``bedrock_anthropic_sse_stream`` 은 ``wait_for`` 로
    ``__anext__`` 를 부르다 타임아웃에서 취소한다. 제너레이터로 감싸면 그 취소가 래퍼를 닫아
    버리지만, 위임만 하는 클래스는 상류 이터레이터의 취소 의미를 바꾸지 않는다.
    """

    def __init__(self, inner: AsyncIterator[bytes], collector: FileEventStreamCollector) -> None:
        self._inner = inner.__aiter__()
        self._collector = collector

    def __aiter__(self) -> CollectingChunkIterator:
        return self

    async def __anext__(self) -> bytes:
        chunk = await self._inner.__anext__()
        self._collector.feed(chunk)
        return chunk


async def build_events_isolated(
    req_data: Any,
    *,
    config: FileEventConfig,
    response_body: Any = None,
    stream_collector: FileEventStreamCollector | None = None,
) -> list[dict[str, Any]]:
    """요청 + 응답(비스트리밍 본문 또는 스트림 collector) → 이벤트 목록.

    base64 해시는 CPU 작업이라 스레드로 보낸다(이벤트 루프 보호). 어떤 예외도 밖으로 내지 않는다.
    """
    import asyncio

    def _work() -> list[dict[str, Any]]:
        events = extract_request_files(req_data, config)
        if stream_collector is not None:
            events += stream_collector.result()
        elif response_body is not None:
            events += extract_response_files(response_body, config)
        return events[: config.max_events]

    try:
        return await asyncio.to_thread(_work)
    except Exception:
        logger.warning("file_event_build_failed", exc_info=True)
        return []
