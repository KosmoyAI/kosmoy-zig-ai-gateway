from datetime import UTC, datetime
from typing import Annotated
from uuid import UUID, uuid4

import jwt
from fastapi import APIRouter, Depends, Query, Request
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import delete, func, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.api.dependencies import get_session, require_permission
from kosmoy_control_plane.api.helpers import (
    GatewayName,
    conflict,
    ensure_runtime_capacity,
    not_found,
    reload_for_update,
)
from kosmoy_control_plane.api.pagination import DEFAULT_PER_PAGE, MAX_PER_PAGE, Page, fetch_page
from kosmoy_control_plane.db.models.configuration import (
    GatewayCredential,
    McpServer,
    Model,
    ModelRemote,
    ProviderAccount,
    ProviderKind,
    VirtualGateway,
    VirtualGatewayMcp,
    VirtualGatewayModel,
)
from kosmoy_control_plane.db.models.identity import User
from kosmoy_control_plane.repositories.control import get_by_id
from kosmoy_control_plane.services.control import mutate_runtime

router = APIRouter(prefix="/api/v1")
Strict = ConfigDict(extra="forbid")


class GatewayWrite(BaseModel):
    model_config = Strict
    name: GatewayName
    active: bool = True
    model_ids: list[UUID] = Field(default_factory=list, max_length=4096)
    mcp_server_ids: list[UUID] = Field(default_factory=list, max_length=4096)


class GatewayPatch(BaseModel):
    model_config = Strict
    name: GatewayName | None = None
    active: bool | None = None
    model_ids: list[UUID] | None = Field(default=None, max_length=4096)
    mcp_server_ids: list[UUID] | None = Field(default=None, max_length=4096)


class CredentialRead(BaseModel):
    id: UUID
    label: str
    active: bool
    created_at: datetime


class GatewayRead(GatewayWrite):
    # Stored names are returned as they are; the gateway rules apply to writes.
    name: str = Field(min_length=1, max_length=256)
    id: UUID
    credentials: list[CredentialRead] = Field(max_length=256)


async def gateway_dto(session: AsyncSession, row: VirtualGateway) -> GatewayRead:
    mids = list(
        await session.scalars(
            select(VirtualGatewayModel.model_id).where(
                VirtualGatewayModel.virtual_gateway_id == row.id
            )
        )
    )
    sids = list(
        await session.scalars(
            select(VirtualGatewayMcp.mcp_server_id).where(
                VirtualGatewayMcp.virtual_gateway_id == row.id
            )
        )
    )
    # Revoked credentials are history, not configuration; they are unbounded
    # while active ones are capped at 256.
    credential_rows = list(
        await session.scalars(
            select(GatewayCredential)
            .where(
                GatewayCredential.virtual_gateway_id == row.id,
                GatewayCredential.active.is_(True),
            )
            .order_by(GatewayCredential.created_at, GatewayCredential.id)
        )
    )
    return GatewayRead(
        id=row.id,
        name=row.name,
        active=row.active,
        model_ids=mids,
        mcp_server_ids=sids,
        credentials=[
            CredentialRead(
                id=value.id,
                label=value.label,
                active=value.active,
                created_at=value.created_at,
            )
            for value in credential_rows
        ],
    )


async def validate_bindings(session: AsyncSession, mids: list[UUID], sids: list[UUID]) -> None:
    if len(set(mids)) != len(mids) or len(set(sids)) != len(sids):
        raise conflict()
    if len(list(await session.scalars(select(Model.id).where(Model.id.in_(mids))))) != len(mids):
        raise not_found()
    if len(list(await session.scalars(select(McpServer.id).where(McpServer.id.in_(sids))))) != len(
        sids
    ):
        raise not_found()


@router.get("/virtual-gateways", response_model=Page[GatewayRead], tags=["gateways"])
async def gateways_list(
    _: Annotated[User, Depends(require_permission("gateways.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
    provider_id: Annotated[UUID | None, Query()] = None,
    provider_type: Annotated[ProviderKind | None, Query()] = None,
    page: Annotated[int, Query(ge=1)] = 1,
    per_page: Annotated[int, Query(ge=1, le=MAX_PER_PAGE)] = DEFAULT_PER_PAGE,
) -> Page[GatewayRead]:
    stmt = select(VirtualGateway).order_by(VirtualGateway.id)
    if provider_id is not None or provider_type is not None:
        stmt = stmt.join(
            VirtualGatewayModel,
            VirtualGatewayModel.virtual_gateway_id == VirtualGateway.id,
        ).join(ModelRemote, ModelRemote.model_id == VirtualGatewayModel.model_id)
        if provider_id is not None:
            stmt = stmt.where(ModelRemote.provider_account_id == provider_id)
        if provider_type is not None:
            stmt = stmt.join(
                ProviderAccount, ProviderAccount.id == ModelRemote.provider_account_id
            ).where(ProviderAccount.kind == provider_type)
        stmt = stmt.distinct(VirtualGateway.id)
    rows, total, pages = await fetch_page(
        session, stmt, page, per_page, distinct_id=VirtualGateway.id
    )
    data = [await gateway_dto(session, row) for row in rows]
    return Page(page=page, pages=pages, items=total, data=data)


@router.get("/virtual-gateways/{gateway_id}", response_model=GatewayRead, tags=["gateways"])
async def gateways_get(
    gateway_id: UUID,
    _: Annotated[User, Depends(require_permission("gateways.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> GatewayRead:
    row = await get_by_id(session, VirtualGateway, gateway_id)
    if row is None:
        raise not_found()
    return await gateway_dto(session, row)


@router.post("/virtual-gateways", response_model=GatewayRead, status_code=201, tags=["gateways"])
async def gateways_create(
    body: GatewayWrite,
    _: Annotated[User, Depends(require_permission("gateways.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> GatewayRead:
    row = VirtualGateway(name=body.name, active=body.active)

    async def op() -> None:
        if row.active:
            await ensure_runtime_capacity(session, VirtualGateway, "virtual gateways")
        await validate_bindings(session, body.model_ids, body.mcp_server_ids)
        session.add(row)
        await session.flush()
        session.add_all(
            [
                VirtualGatewayModel(virtual_gateway_id=row.id, model_id=value)
                for value in body.model_ids
            ]
        )
        session.add_all(
            [
                VirtualGatewayMcp(virtual_gateway_id=row.id, mcp_server_id=value)
                for value in body.mcp_server_ids
            ]
        )

    try:
        await mutate_runtime(session, "gateway", row.id, op)
    except IntegrityError:
        raise conflict() from None
    return await gateway_dto(session, row)


@router.patch("/virtual-gateways/{gateway_id}", response_model=GatewayRead, tags=["gateways"])
async def gateways_patch(
    gateway_id: UUID,
    body: GatewayPatch,
    _: Annotated[User, Depends(require_permission("gateways.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> GatewayRead:
    row = await get_by_id(session, VirtualGateway, gateway_id)
    if row is None:
        raise not_found()

    async def op() -> None:
        await reload_for_update(session, row)
        if body.name is not None:
            row.name = body.name
        if body.active is not None:
            if body.active and not row.active:
                await ensure_runtime_capacity(session, VirtualGateway, "virtual gateways")
            row.active = body.active
        if body.model_ids is not None:
            await validate_bindings(session, body.model_ids, [])
            await session.execute(
                delete(VirtualGatewayModel).where(VirtualGatewayModel.virtual_gateway_id == row.id)
            )
            session.add_all(
                [
                    VirtualGatewayModel(virtual_gateway_id=row.id, model_id=value)
                    for value in body.model_ids
                ]
            )
        if body.mcp_server_ids is not None:
            await validate_bindings(session, [], body.mcp_server_ids)
            await session.execute(
                delete(VirtualGatewayMcp).where(VirtualGatewayMcp.virtual_gateway_id == row.id)
            )
            session.add_all(
                [
                    VirtualGatewayMcp(virtual_gateway_id=row.id, mcp_server_id=value)
                    for value in body.mcp_server_ids
                ]
            )

    await mutate_runtime(session, "gateway", row.id, op)
    return await gateway_dto(session, row)


@router.delete("/virtual-gateways/{gateway_id}", status_code=204, tags=["gateways"])
async def gateways_delete(
    gateway_id: UUID,
    _: Annotated[User, Depends(require_permission("gateways.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> None:
    row = await get_by_id(session, VirtualGateway, gateway_id)
    if row is None:
        raise not_found()

    async def op() -> None:
        await reload_for_update(session, row)
        await session.delete(row)

    await mutate_runtime(session, "gateway", row.id, op)


class CredentialWrite(BaseModel):
    model_config = Strict
    label: str = Field(min_length=1, max_length=256)


class CredentialCreated(BaseModel):
    id: UUID
    label: str
    token: str


@router.post(
    "/virtual-gateways/{gateway_id}/credentials",
    response_model=CredentialCreated,
    status_code=201,
    tags=["credentials"],
)
async def credentials_create(
    gateway_id: UUID,
    body: CredentialWrite,
    request: Request,
    _: Annotated[User, Depends(require_permission("gateways.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> CredentialCreated:
    row = GatewayCredential(
        virtual_gateway_id=gateway_id, token_subject=str(uuid4()), label=body.label, active=True
    )

    async def op() -> None:
        count = await session.scalar(
            select(func.count())
            .select_from(GatewayCredential)
            .where(
                GatewayCredential.virtual_gateway_id == gateway_id,
                GatewayCredential.active.is_(True),
            )
        )
        if await get_by_id(session, VirtualGateway, gateway_id) is None:
            raise not_found()
        if (count or 0) >= 256:
            raise conflict()
        session.add(row)
        await session.flush()

    await mutate_runtime(session, "credential", row.id, op)
    token = jwt.encode(
        {
            "iss": "kosmoy-gateway",
            "aud": "kosmoy-gateway-chat",
            "sub": row.token_subject,
            "vgw": str(gateway_id),
        },
        request.app.state.settings.gateway_key_secret.get_secret_value(),
        algorithm="HS256",
    )
    return CredentialCreated(id=row.id, label=row.label, token=token)


@router.delete(
    "/virtual-gateways/{gateway_id}/credentials/{credential_id}",
    status_code=204,
    tags=["credentials"],
)
async def credentials_revoke(
    gateway_id: UUID,
    credential_id: UUID,
    _: Annotated[User, Depends(require_permission("gateways.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> None:
    row = await get_by_id(session, GatewayCredential, credential_id)
    if row is None or row.virtual_gateway_id != gateway_id:
        raise not_found()

    async def op() -> None:
        await reload_for_update(session, row)
        row.active = False
        row.revoked_at = datetime.now(UTC)

    await mutate_runtime(session, "credential", row.id, op)
