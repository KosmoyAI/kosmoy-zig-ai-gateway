from typing import Annotated, Literal
from uuid import UUID, uuid4

from fastapi import APIRouter, Depends, HTTPException, Query
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.api.dependencies import get_session, require_permission
from kosmoy_control_plane.api.helpers import (
    ModelName,
    conflict,
    ensure_runtime_capacity,
    not_found,
    reload_for_update,
)
from kosmoy_control_plane.api.pagination import DEFAULT_PER_PAGE, MAX_PER_PAGE, Page, fetch_page
from kosmoy_control_plane.db.models.configuration import (
    Model,
    ModelRemote,
    ProviderAccount,
    ProviderKind,
    VirtualGatewayModel,
    provider_protocol_family,
)
from kosmoy_control_plane.db.models.identity import User
from kosmoy_control_plane.repositories.control import get_by_id
from kosmoy_control_plane.services.control import mutate_runtime
from kosmoy_control_plane.usage_pricing import (
    ApiSurface,
    PricingCalculator,
    UsageDialect,
    validate_pair,
)

router = APIRouter(prefix="/api/v1")
Strict = ConfigDict(extra="forbid")


MAX_MODEL_REMOTES = 16


class PriorityEvaluator(BaseModel):
    model_config = Strict
    kind: Literal["priority"]


class QuotaFallbackEvaluator(BaseModel):
    model_config = Strict
    kind: Literal["quota_fallback"]
    probe_after_seconds: int = Field(default=60, ge=1, le=3600)


class LatencyEvaluator(BaseModel):
    model_config = Strict
    kind: Literal["latency"]


ModelEvaluator = Annotated[
    PriorityEvaluator | QuotaFallbackEvaluator | LatencyEvaluator,
    Field(discriminator="kind"),
]


class ModelRemoteWrite(BaseModel):
    model_config = Strict
    provider_account_id: UUID
    upstream_model: ModelName
    position: int = Field(ge=0, le=32767)
    active: bool = True
    api_surface: ApiSurface
    usage_dialect: UsageDialect
    pricing_calculator: PricingCalculator


class ModelRemotePatch(BaseModel):
    model_config = Strict
    provider_account_id: UUID | None = None
    upstream_model: ModelName | None = None
    position: int | None = Field(default=None, ge=0, le=32767)
    active: bool | None = None
    api_surface: ApiSurface | None = None
    usage_dialect: UsageDialect | None = None
    pricing_calculator: PricingCalculator | None = None


class ModelRemoteRead(ModelRemoteWrite):
    # Stored names are returned as they are; the gateway rules apply to writes.
    upstream_model: str = Field(min_length=1, max_length=1024)
    id: UUID


class ModelWrite(BaseModel):
    model_config = Strict
    name: ModelName
    active: bool = True
    remotes: list[ModelRemoteWrite] = Field(min_length=1, max_length=MAX_MODEL_REMOTES)
    evaluator: ModelEvaluator | None = None


class ModelPatch(BaseModel):
    model_config = Strict
    active: bool | None = None
    evaluator: ModelEvaluator | None = None


class ModelRead(BaseModel):
    id: UUID
    name: str
    active: bool
    remotes: list[ModelRemoteRead]
    evaluator: ModelEvaluator | None


def model_dto(row: Model) -> ModelRead:
    return ModelRead(
        id=row.id,
        name=row.name,
        active=row.active,
        evaluator=row.evaluator,
        remotes=[
            ModelRemoteRead.model_validate(remote, from_attributes=True)
            for remote in sorted(row.remotes, key=lambda remote: (remote.position, remote.id))
        ],
    )


async def validate_model(session: AsyncSession, row: Model) -> None:
    remotes = sorted(row.remotes, key=lambda remote: (remote.position, remote.id))
    provider_ids = {remote.provider_account_id for remote in remotes}
    providers = {
        provider.id: provider
        for provider in await session.scalars(
            select(ProviderAccount).where(ProviderAccount.id.in_(provider_ids))
        )
    }
    if len(providers) != len(provider_ids):
        raise not_found()

    active_remotes = [remote for remote in remotes if remote.active]
    if any(not providers[remote.provider_account_id].active for remote in active_remotes):
        raise HTTPException(422, "active remotes require active providers")
    if any(
        not validate_pair(
            providers[remote.provider_account_id].kind.value,
            ApiSurface(remote.api_surface),
            UsageDialect(remote.usage_dialect),
            PricingCalculator(remote.pricing_calculator),
        )
        for remote in remotes
    ):
        raise HTTPException(
            422, "unsupported provider, API surface, usage dialect and calculator combination"
        )
    if row.active and not active_remotes:
        raise HTTPException(422, "an active model requires at least one active remote")
    protocol_families = {
        provider_protocol_family(providers[remote.provider_account_id].kind)
        for remote in active_remotes
    }
    if row.active and len(protocol_families) > 1:
        raise HTTPException(422, "active model remotes must use the same upstream protocol family")
    if row.active and len(active_remotes) > 1 and row.evaluator is None:
        raise HTTPException(
            422, "an active model with multiple active remotes requires an evaluator"
        )


@router.get("/models", response_model=Page[ModelRead], tags=["models"])
async def models_list(
    _: Annotated[User, Depends(require_permission("models.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
    provider_id: Annotated[UUID | None, Query()] = None,
    provider_type: Annotated[ProviderKind | None, Query()] = None,
    gateway_id: Annotated[UUID | None, Query()] = None,
    page: Annotated[int, Query(ge=1)] = 1,
    per_page: Annotated[int, Query(ge=1, le=MAX_PER_PAGE)] = DEFAULT_PER_PAGE,
) -> Page[ModelRead]:
    stmt = select(Model).order_by(Model.id)
    needs_remote = provider_id is not None or provider_type is not None
    if needs_remote:
        stmt = stmt.join(ModelRemote, ModelRemote.model_id == Model.id)
        if provider_id is not None:
            stmt = stmt.where(ModelRemote.provider_account_id == provider_id)
        if provider_type is not None:
            stmt = stmt.join(
                ProviderAccount, ProviderAccount.id == ModelRemote.provider_account_id
            ).where(ProviderAccount.kind == provider_type)
    if gateway_id is not None:
        stmt = stmt.join(VirtualGatewayModel, VirtualGatewayModel.model_id == Model.id).where(
            VirtualGatewayModel.virtual_gateway_id == gateway_id
        )
    if needs_remote or gateway_id is not None:
        stmt = stmt.distinct(Model.id)
    rows, total, pages = await fetch_page(session, stmt, page, per_page, distinct_id=Model.id)
    return Page(page=page, pages=pages, items=total, data=[model_dto(row) for row in rows])


@router.get("/models/{model_id}", response_model=ModelRead, tags=["models"])
async def models_get(
    model_id: UUID,
    _: Annotated[User, Depends(require_permission("models.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> ModelRead:
    row = await get_by_id(session, Model, model_id)
    if row is None:
        raise not_found()
    return model_dto(row)


@router.post("/models", response_model=ModelRead, status_code=201, tags=["models"])
async def models_create(
    body: ModelWrite,
    _: Annotated[User, Depends(require_permission("models.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> ModelRead:
    row = Model(
        id=uuid4(),
        name=body.name,
        active=body.active,
        evaluator=body.evaluator.model_dump(mode="json") if body.evaluator is not None else None,
        remotes=[ModelRemote(id=uuid4(), **remote.model_dump()) for remote in body.remotes],
    )

    async def op() -> None:
        if row.active:
            await ensure_runtime_capacity(session, Model, "models")
        session.add(row)
        await validate_model(session, row)
        await session.flush()

    try:
        await mutate_runtime(session, "model", row.id, op)
    except IntegrityError:
        raise conflict() from None
    return model_dto(row)


@router.patch("/models/{model_id}", response_model=ModelRead, tags=["models"])
async def models_patch(
    model_id: UUID,
    body: ModelPatch,
    _: Annotated[User, Depends(require_permission("models.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> ModelRead:
    row = await get_by_id(session, Model, model_id)
    if row is None:
        raise not_found()

    async def op() -> None:
        await reload_for_update(session, row)
        if body.active is not None:
            if body.active and not row.active:
                await ensure_runtime_capacity(session, Model, "models")
            row.active = body.active
        if "evaluator" in body.model_fields_set:
            row.evaluator = (
                body.evaluator.model_dump(mode="json") if body.evaluator is not None else None
            )
        await validate_model(session, row)

    await mutate_runtime(session, "model", row.id, op)
    return model_dto(row)


@router.post(
    "/models/{model_id}/remotes",
    response_model=ModelRemoteRead,
    status_code=201,
    tags=["models"],
    operation_id="model_remotes_create",
)
async def model_remotes_create(
    model_id: UUID,
    body: ModelRemoteWrite,
    _: Annotated[User, Depends(require_permission("models.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> ModelRemoteRead:
    row = await get_by_id(session, Model, model_id)
    if row is None:
        raise not_found()
    remote = ModelRemote(id=uuid4(), model_id=row.id, **body.model_dump())

    async def op() -> None:
        await reload_for_update(session, row)
        if len(row.remotes) >= MAX_MODEL_REMOTES:
            raise HTTPException(422, f"a model supports at most {MAX_MODEL_REMOTES} remotes")
        row.remotes.append(remote)
        await validate_model(session, row)
        await session.flush()

    await mutate_runtime(session, "model", row.id, op)
    return ModelRemoteRead.model_validate(remote, from_attributes=True)


@router.patch(
    "/models/{model_id}/remotes/{remote_id}",
    response_model=ModelRemoteRead,
    tags=["models"],
    operation_id="model_remotes_patch",
)
async def model_remotes_patch(
    model_id: UUID,
    remote_id: UUID,
    body: ModelRemotePatch,
    _: Annotated[User, Depends(require_permission("models.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> ModelRemoteRead:
    row = await get_by_id(session, Model, model_id)
    if row is None:
        raise not_found()
    remote = next((item for item in row.remotes if item.id == remote_id), None)
    if remote is None:
        raise not_found()

    async def op() -> None:
        await reload_for_update(session, row)
        if remote not in row.remotes:
            raise not_found()
        for field in body.model_fields_set:
            value = getattr(body, field)
            if value is not None:
                setattr(remote, field, value)
        await validate_model(session, row)

    await mutate_runtime(session, "model", row.id, op)
    return ModelRemoteRead.model_validate(remote, from_attributes=True)


@router.delete(
    "/models/{model_id}/remotes/{remote_id}",
    status_code=204,
    tags=["models"],
    operation_id="model_remotes_delete",
)
async def model_remotes_delete(
    model_id: UUID,
    remote_id: UUID,
    _: Annotated[User, Depends(require_permission("models.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> None:
    row = await get_by_id(session, Model, model_id)
    if row is None:
        raise not_found()
    remote = next((item for item in row.remotes if item.id == remote_id), None)
    if remote is None:
        raise not_found()

    async def op() -> None:
        await reload_for_update(session, row)
        if remote not in row.remotes:
            raise not_found()
        row.remotes.remove(remote)
        await validate_model(session, row)

    await mutate_runtime(session, "model", row.id, op)


@router.delete("/models/{model_id}", status_code=204, tags=["models"])
async def models_delete(
    model_id: UUID,
    _: Annotated[User, Depends(require_permission("models.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> None:
    row = await get_by_id(session, Model, model_id)
    if row is None:
        raise not_found()

    async def op() -> None:
        await reload_for_update(session, row)
        row.active = False

    await mutate_runtime(session, "model", row.id, op)
