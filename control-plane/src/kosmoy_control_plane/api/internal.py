import hmac
import logging
from typing import Annotated

from fastapi import APIRouter, Depends, Header, HTTPException, Query, Request, Response, status
from pydantic import BaseModel, ConfigDict, Field, JsonValue, ValidationError
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.api.dependencies import get_session, get_settings
from kosmoy_control_plane.config import Settings
from kosmoy_control_plane.db.models.runtime import RuntimeState
from kosmoy_control_plane.runtime.contracts import RuntimeSnapshot
from kosmoy_control_plane.runtime.snapshots import build_snapshot
from kosmoy_control_plane.workers.usage import UsageMessage, persist_messages

router = APIRouter(prefix="/internal/v1", tags=["internal"], include_in_schema=False)
logger = logging.getLogger(__name__)


class UsageBatch(BaseModel):
    model_config = ConfigDict(extra="forbid")

    # Records are validated one by one, so one invalid record is dropped
    # instead of failing the whole batch.
    events: list[dict[str, JsonValue]] = Field(min_length=1, max_length=512)


class UsageAccepted(BaseModel):
    model_config = ConfigDict(extra="forbid")

    accepted: int
    rejected: int


class RuntimeEventResponse(BaseModel):
    model_config = ConfigDict(extra="forbid")

    revision: int = Field(gt=0)


async def authorize_runtime_sync(
    settings: Annotated[Settings, Depends(get_settings)],
    authorization: Annotated[str | None, Header()] = None,
) -> None:
    # Compare bytes: compare_digest raises TypeError for a str with non-ASCII
    # characters, which a client controls through the header.
    expected = f"Bearer {settings.runtime_sync_token.get_secret_value()}".encode()
    if authorization is None or not hmac.compare_digest(authorization.encode(), expected):
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED)


@router.get("/runtime-snapshot", response_model=RuntimeSnapshot)
async def runtime_snapshot(
    response: Response,
    _: Annotated[None, Depends(authorize_runtime_sync)],
    session: Annotated[AsyncSession, Depends(get_session)],
    request: Request,
) -> RuntimeSnapshot:
    async with session.begin():
        snapshot = await build_snapshot(session, request.app.state.secret_box)
    if snapshot is None:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE)
    response.headers["Cache-Control"] = "no-store"
    response.headers["ETag"] = f'"runtime-{snapshot.revision}"'
    response.headers["X-Kosmoy-Runtime-Revision"] = str(snapshot.revision)
    return snapshot


@router.get("/runtime-events", response_model=RuntimeEventResponse)
async def runtime_events(
    after: Annotated[int, Query(ge=0)],
    _: Annotated[None, Depends(authorize_runtime_sync)],
    session: Annotated[AsyncSession, Depends(get_session)],
    request: Request,
) -> RuntimeEventResponse:
    current = await session.scalar(select(RuntimeState.revision).where(RuntimeState.id == 1))
    if current is None:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE)
    if current > after:
        return RuntimeEventResponse(revision=current)
    await session.rollback()

    await request.app.state.runtime_notifications.wait()
    session.expire_all()
    current = await session.scalar(select(RuntimeState.revision).where(RuntimeState.id == 1))
    if current is None:
        raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE)
    return RuntimeEventResponse(revision=current)


@router.post("/usage-events", response_model=UsageAccepted, status_code=status.HTTP_202_ACCEPTED)
async def usage_events(
    body: UsageBatch,
    _: Annotated[None, Depends(authorize_runtime_sync)],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> UsageAccepted:
    messages: list[UsageMessage] = []
    for event in body.events:
        try:
            messages.append(UsageMessage.model_validate(event))
        except ValidationError:
            pass
    rejected = len(body.events) - len(messages)
    if rejected:
        # Counts only: records can carry request metadata and are not logged.
        logger.warning("usage batch dropped %d of %d invalid records", rejected, len(body.events))
    if messages:
        async with session.begin():
            await persist_messages(session, messages)
    return UsageAccepted(accepted=len(messages), rejected=rejected)
