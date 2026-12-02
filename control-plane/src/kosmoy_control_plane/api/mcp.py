from datetime import datetime
from typing import Annotated, Literal
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Query, Request
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.api.dependencies import get_session, require_permission
from kosmoy_control_plane.api.helpers import (
    McpName,
    UpstreamUrl,
    conflict,
    ensure_runtime_capacity,
    not_found,
    reload_for_update,
    unprocessable,
    url_origin,
)
from kosmoy_control_plane.api.helpers import secret_box as box
from kosmoy_control_plane.api.pagination import DEFAULT_PER_PAGE, MAX_PER_PAGE, Page, fetch_page
from kosmoy_control_plane.db.models.configuration import (
    McpServer,
    VirtualGatewayMcp,
)
from kosmoy_control_plane.db.models.identity import User
from kosmoy_control_plane.repositories.control import get_by_id
from kosmoy_control_plane.runtime import gateway_rules
from kosmoy_control_plane.services.control import mutate_runtime

router = APIRouter(prefix="/api/v1")
Strict = ConfigDict(extra="forbid")


class McpWrite(BaseModel):
    model_config = Strict
    name: McpName
    upstream_url: UpstreamUrl
    header: str | None = Field(default=None, max_length=1024)
    active: bool = True


class McpPatch(BaseModel):
    model_config = Strict
    upstream_url: UpstreamUrl | None = None
    header: str | None = Field(default=None, max_length=1024)
    active: bool | None = None


def encrypted_header(request: Request, header: str | None) -> bytes | None:
    """Encrypt a header line after the gateway's grammar check; empty means none."""
    if not header:
        return None
    try:
        gateway_rules.check_header_line(header)
    except ValueError as error:
        raise unprocessable(f"header {error}") from None
    return box(request).encrypt_json({"header": header})


class McpCredentialRead(BaseModel):
    kind: Literal["none", "header"]
    configured: bool


class McpRead(BaseModel):
    id: UUID
    name: str
    upstream_url: str
    active: bool
    header_configured: bool
    updated_at: datetime
    credential: McpCredentialRead


def mcp_dto(row: McpServer) -> McpRead:
    return McpRead(
        id=row.id,
        name=row.name,
        upstream_url=row.upstream_url,
        active=row.active,
        header_configured=row.encrypted_header is not None,
        updated_at=row.updated_at,
        credential={
            "kind": "header" if row.encrypted_header is not None else "none",
            "configured": row.encrypted_header is not None,
        },
    )


@router.get("/mcp-servers", response_model=Page[McpRead], tags=["mcp"])
async def mcps_list(
    _: Annotated[User, Depends(require_permission("mcp.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
    gateway_id: Annotated[UUID | None, Query()] = None,
    page: Annotated[int, Query(ge=1)] = 1,
    per_page: Annotated[int, Query(ge=1, le=MAX_PER_PAGE)] = DEFAULT_PER_PAGE,
) -> Page[McpRead]:
    stmt = select(McpServer).order_by(McpServer.id)
    if gateway_id is not None:
        stmt = stmt.join(VirtualGatewayMcp, VirtualGatewayMcp.mcp_server_id == McpServer.id).where(
            VirtualGatewayMcp.virtual_gateway_id == gateway_id
        )
    rows, total, pages = await fetch_page(session, stmt, page, per_page, distinct_id=McpServer.id)
    return Page(page=page, pages=pages, items=total, data=[mcp_dto(row) for row in rows])


@router.get("/mcp-servers/{mcp_id}", response_model=McpRead, tags=["mcp"])
async def mcps_get(
    mcp_id: str,
    _: Annotated[User, Depends(require_permission("mcp.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> McpRead:
    try:
        identifier = UUID(mcp_id)
    except ValueError:
        row = await session.scalar(select(McpServer).where(McpServer.name == mcp_id))
    else:
        row = await get_by_id(session, McpServer, identifier)
    if row is None:
        raise not_found()
    return mcp_dto(row)


@router.post("/mcp-servers", response_model=McpRead, status_code=201, tags=["mcp"])
async def mcps_create(
    body: McpWrite,
    request: Request,
    _: Annotated[User, Depends(require_permission("mcp.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> McpRead:
    row = McpServer(
        name=body.name,
        upstream_url=str(body.upstream_url),
        encrypted_header=encrypted_header(request, body.header),
        active=body.active,
    )

    async def op() -> None:
        if row.active:
            await ensure_runtime_capacity(session, McpServer, "MCP servers")
        session.add(row)
        await session.flush()

    try:
        await mutate_runtime(session, "mcp", row.id, op)
    except IntegrityError:
        raise conflict() from None
    return mcp_dto(row)


@router.patch("/mcp-servers/{mcp_id}", response_model=McpRead, tags=["mcp"])
async def mcps_patch(
    mcp_id: UUID,
    body: McpPatch,
    request: Request,
    _: Annotated[User, Depends(require_permission("mcp.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> McpRead:
    row = await get_by_id(session, McpServer, mcp_id)
    if row is None:
        raise not_found()
    header = encrypted_header(request, body.header)

    async def op() -> None:
        await reload_for_update(session, row)
        origin = url_origin(row.upstream_url)
        if body.upstream_url is not None:
            row.upstream_url = str(body.upstream_url)
        if (
            url_origin(row.upstream_url) != origin
            and row.encrypted_header is not None
            and "header" not in body.model_fields_set
        ):
            # The stored header was entered for the old host; never send it elsewhere.
            raise HTTPException(
                422, "moving an MCP server to another origin requires a new or cleared header"
            )
        if "header" in body.model_fields_set:
            row.encrypted_header = header
        if body.active is not None:
            if body.active and not row.active:
                await ensure_runtime_capacity(session, McpServer, "MCP servers")
            row.active = body.active

    await mutate_runtime(session, "mcp", row.id, op)
    return mcp_dto(row)


@router.delete("/mcp-servers/{mcp_id}", status_code=204, tags=["mcp"])
async def mcps_delete(
    mcp_id: UUID,
    _: Annotated[User, Depends(require_permission("mcp.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> None:
    row = await get_by_id(session, McpServer, mcp_id)
    if row is None:
        raise not_found()

    async def op() -> None:
        await reload_for_update(session, row)
        await session.delete(row)

    try:
        await mutate_runtime(session, "mcp", row.id, op)
    except IntegrityError:
        raise conflict() from None
