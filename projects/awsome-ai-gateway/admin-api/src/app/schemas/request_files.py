# Copyright 2026 © Amazon.com and Affiliates: This deliverable is considered Developed Content as defined in the AWS Service Terms.

from __future__ import annotations

from pydantic import BaseModel

from app.schemas.common import PaginationMeta


class RequestFileItem(BaseModel):
    """요청에 딸린 파일 이벤트 한 줄. 내용은 없다(이름/종류/크기/해시/도구 이름뿐)."""

    id: int
    request_id: str
    seq: int
    direction: str  # IN | OUT
    kind: str  # document | image | tool_read | tool_write
    name: str | None = None
    media_type: str | None = None
    size_bytes: int | None = None
    sha256: str | None = None
    tool_name: str | None = None
    user_id: str
    user_email: str | None = None
    user_display_name: str | None = None
    team_id: str
    client: str | None = None
    requested_at: str


class RequestFileListResponse(BaseModel):
    items: list[RequestFileItem]
    pagination: PaginationMeta
