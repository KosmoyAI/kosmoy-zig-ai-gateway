from typing import Annotated

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel
from sqlalchemy import func, select
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.api.dependencies import get_session, require_permission
from kosmoy_control_plane.db.models.configuration import (
    McpServer,
    Model,
    ProviderAccount,
    VirtualGateway,
)
from kosmoy_control_plane.db.models.identity import User
from kosmoy_control_plane.db.models.runtime import RuntimeOutbox, RuntimeState
from kosmoy_control_plane.services.control import mutate_runtime

router = APIRouter(prefix="/api/v1")


class RuntimeRead(BaseModel):
    revision: int
    unpublished_events: int
    provider_accounts: int
    models: int
    mcp_servers: int
    gateways: int


@router.get("/runtime", response_model=RuntimeRead, tags=["runtime"])
async def runtime_get(
    _: Annotated[User, Depends(require_permission("runtime.read"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> RuntimeRead:
    revision = await session.scalar(select(RuntimeState.revision).where(RuntimeState.id == 1))
    pending = await session.scalar(
        select(func.count()).select_from(RuntimeOutbox).where(RuntimeOutbox.published_at.is_(None))
    )
    if revision is None:
        raise HTTPException(503, "runtime unavailable")
    provider_count, model_count, mcp_count, gateway_count = (
        await session.scalar(select(func.count()).select_from(ProviderAccount)),
        await session.scalar(select(func.count()).select_from(Model)),
        await session.scalar(select(func.count()).select_from(McpServer)),
        await session.scalar(select(func.count()).select_from(VirtualGateway)),
    )
    return RuntimeRead(
        revision=revision,
        unpublished_events=pending or 0,
        provider_accounts=provider_count or 0,
        models=model_count or 0,
        mcp_servers=mcp_count or 0,
        gateways=gateway_count or 0,
    )


@router.post("/runtime/reload", response_model=RuntimeRead, tags=["runtime"])
async def runtime_reload(
    _: Annotated[User, Depends(require_permission("runtime.reload"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> RuntimeRead:
    async def op() -> None:
        return None

    await mutate_runtime(session, "full_reload", None, op)
    return await runtime_get(_, session)
