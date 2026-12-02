from typing import Annotated
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Query, Request
from pydantic import BaseModel, ConfigDict, Field, HttpUrl
from sqlalchemy import select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.api.dependencies import get_session, require_permission
from kosmoy_control_plane.api.helpers import (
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
    Model,
    ModelRemote,
    ProviderAccount,
    ProviderKind,
    provider_protocol_family,
)
from kosmoy_control_plane.db.models.identity import User
from kosmoy_control_plane.repositories.control import get_by_id
from kosmoy_control_plane.runtime import gateway_rules
from kosmoy_control_plane.security.encryption import SecretBox
from kosmoy_control_plane.services.control import mutate_runtime
from kosmoy_control_plane.usage_pricing import (
    ApiSurface,
    PricingCalculator,
    UsageDialect,
    validate_pair,
)

router = APIRouter(prefix="/api/v1")
Strict = ConfigDict(extra="forbid")


async def ensure_provider_can_deactivate(session: AsyncSession, provider_id: UUID) -> None:
    active_remote_id = await session.scalar(
        select(ModelRemote.id).where(
            ModelRemote.provider_account_id == provider_id,
            ModelRemote.active.is_(True),
        )
    )
    if active_remote_id is not None:
        raise HTTPException(422, "a provider with active model remotes cannot be deactivated")


async def ensure_provider_kind_is_compatible(
    session: AsyncSession, provider_id: UUID, kind: ProviderKind
) -> None:
    affected_model_ids = list(
        await session.scalars(
            select(ModelRemote.model_id)
            .join(Model, Model.id == ModelRemote.model_id)
            .where(
                Model.active.is_(True),
                ModelRemote.active.is_(True),
                ModelRemote.provider_account_id == provider_id,
            )
            .distinct()
        )
    )
    if not affected_model_ids:
        return

    families_by_model: dict[UUID, set[str]] = {}
    rows = await session.execute(
        select(ModelRemote.model_id, ProviderAccount.id, ProviderAccount.kind)
        .join(ProviderAccount, ProviderAccount.id == ModelRemote.provider_account_id)
        .where(
            ModelRemote.model_id.in_(affected_model_ids),
            ModelRemote.active.is_(True),
        )
    )
    for model_id, remote_provider_id, stored_kind in rows:
        prospective_kind = kind if remote_provider_id == provider_id else stored_kind
        families_by_model.setdefault(model_id, set()).add(
            provider_protocol_family(prospective_kind)
        )
    if any(len(families) > 1 for families in families_by_model.values()):
        raise HTTPException(
            422, "provider kind would mix upstream protocol families in an active model"
        )


def endpoint_origin(kind: ProviderKind, config: dict[str, object]) -> tuple[str, str, int] | None:
    """Where the gateway sends this provider's api_key."""
    if kind == ProviderKind.AZURE_OPENAI:
        resource = config.get("resource_name")
        if not isinstance(resource, str) or not resource:
            return None
        return "https", f"{resource.lower()}.openai.azure.com", 443
    base_url = config.get("base_url")
    return url_origin(base_url) if isinstance(base_url, str) else None


async def ensure_provider_kind_supports_remotes(
    session: AsyncSession, provider_id: UUID, kind: ProviderKind
) -> None:
    """Every remote of the provider, active or not, must stay a supported combination."""
    remotes = await session.execute(
        select(
            ModelRemote.api_surface, ModelRemote.usage_dialect, ModelRemote.pricing_calculator
        ).where(ModelRemote.provider_account_id == provider_id)
    )
    if any(
        not validate_pair(
            kind.value, ApiSurface(surface), UsageDialect(dialect), PricingCalculator(calculator)
        )
        for surface, dialect, calculator in remotes
    ):
        raise HTTPException(
            422, "provider kind does not support the API surface of its model remotes"
        )


def checked_config(kind: ProviderKind, config: dict[str, object]) -> dict[str, object]:
    """Apply the gateway's config rules for ``kind``; the 422 never echoes the key."""
    try:
        gateway_rules.check_provider_config(kind.value, config)
    except ValueError as error:
        raise unprocessable(str(error)) from None
    return config


class ProviderConfig(BaseModel):
    model_config = Strict
    api_key: str = Field(min_length=1, max_length=4096)
    base_url: HttpUrl | None = None
    resource_name: str | None = Field(default=None, min_length=1, max_length=63)
    deployment: str | None = Field(default=None, min_length=1, max_length=63)
    api_version: str | None = Field(default=None, min_length=1, max_length=64)


class ProviderConfigPatch(BaseModel):
    model_config = Strict
    api_key: str | None = Field(default=None, min_length=1, max_length=4096)
    base_url: HttpUrl | None = None
    resource_name: str | None = Field(default=None, min_length=1, max_length=63)
    deployment: str | None = Field(default=None, min_length=1, max_length=63)
    api_version: str | None = Field(default=None, min_length=1, max_length=64)


class ProviderConfigRead(BaseModel):
    base_url: str | None = None
    resource_name: str | None = None
    deployment: str | None = None
    api_version: str | None = None


class ProviderWrite(BaseModel):
    model_config = Strict
    name: str = Field(min_length=1, max_length=256)
    kind: ProviderKind
    config: ProviderConfig
    active: bool = True


class ProviderPatch(BaseModel):
    model_config = Strict
    name: str | None = Field(default=None, min_length=1, max_length=256)
    kind: ProviderKind | None = None
    config: ProviderConfigPatch | None = None
    active: bool | None = None


class ProviderRead(BaseModel):
    id: UUID
    name: str
    kind: ProviderKind
    active: bool
    configured: bool
    config: ProviderConfigRead


def provider_dto(row: ProviderAccount, secret_box: SecretBox) -> ProviderRead:
    stored = secret_box.decrypt_json(row.encrypted_config)
    return ProviderRead(
        id=row.id,
        name=row.name,
        kind=row.kind,
        active=row.active,
        configured="api_key" in stored,
        config=ProviderConfigRead.model_validate(
            {key: value for key, value in stored.items() if key != "api_key"}
        ),
    )


@router.get("/providers", response_model=Page[ProviderRead], tags=["providers"])
async def providers_list(
    request: Request,
    _: Annotated[User, Depends(require_permission("providers.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
    kind: Annotated[ProviderKind | None, Query()] = None,
    page: Annotated[int, Query(ge=1)] = 1,
    per_page: Annotated[int, Query(ge=1, le=MAX_PER_PAGE)] = DEFAULT_PER_PAGE,
) -> Page[ProviderRead]:
    stmt = select(ProviderAccount).order_by(ProviderAccount.id)
    if kind is not None:
        stmt = stmt.where(ProviderAccount.kind == kind)
    rows, total, pages = await fetch_page(session, stmt, page, per_page)
    return Page(
        page=page,
        pages=pages,
        items=total,
        data=[provider_dto(row, box(request)) for row in rows],
    )


@router.get("/providers/{provider_id}", response_model=ProviderRead, tags=["providers"])
async def providers_get(
    provider_id: UUID,
    request: Request,
    _: Annotated[User, Depends(require_permission("providers.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> ProviderRead:
    row = await get_by_id(session, ProviderAccount, provider_id)
    if row is None:
        raise not_found()
    return provider_dto(row, box(request))


@router.post("/providers", response_model=ProviderRead, status_code=201, tags=["providers"])
async def providers_create(
    body: ProviderWrite,
    request: Request,
    _: Annotated[User, Depends(require_permission("providers.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> ProviderRead:
    config = checked_config(body.kind, body.config.model_dump(mode="json", exclude_none=True))
    row = ProviderAccount(
        name=body.name,
        kind=body.kind,
        encrypted_config=box(request).encrypt_json(config),
        active=body.active,
    )

    async def op() -> None:
        if row.active:
            await ensure_runtime_capacity(session, ProviderAccount, "providers")
        session.add(row)
        await session.flush()

    try:
        await mutate_runtime(session, "provider", row.id, op)
    except IntegrityError:
        raise conflict() from None
    return provider_dto(row, box(request))


@router.patch("/providers/{provider_id}", response_model=ProviderRead, tags=["providers"])
async def providers_patch(
    provider_id: UUID,
    body: ProviderPatch,
    request: Request,
    _: Annotated[User, Depends(require_permission("providers.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> ProviderRead:
    row = await get_by_id(session, ProviderAccount, provider_id)
    if row is None:
        raise not_found()

    async def op() -> None:
        await reload_for_update(session, row)
        stored = box(request).decrypt_json(row.encrypted_config)
        origin = endpoint_origin(row.kind, stored)
        if body.name is not None:
            row.name = body.name
        kind = body.kind if body.kind is not None else row.kind
        activating = body.active is True and not row.active
        config = stored
        if body.kind is not None or body.config is not None or activating:
            # Keys the resulting kind does not use are dropped, so switching the
            # kind replaces the old kind's endpoint fields instead of mixing them.
            allowed = gateway_rules.PROVIDER_CONFIG_KEYS[kind.value]
            config = {key: value for key, value in stored.items() if key in allowed}
            if body.config is not None:
                patch = body.config.model_dump(mode="json")
                for key in body.config.model_fields_set:
                    if patch[key] is None:
                        config.pop(key, None)
                    else:
                        config[key] = patch[key]
            row.encrypted_config = box(request).encrypt_json(checked_config(kind, config))
        replaces_key = body.config is not None and body.config.api_key is not None
        if endpoint_origin(kind, config) != origin and not replaces_key:
            # The stored key was entered for the old host; never send it elsewhere.
            raise HTTPException(422, "moving a provider to another origin requires a new api_key")
        if kind != row.kind:
            await ensure_provider_kind_is_compatible(session, row.id, kind)
            await ensure_provider_kind_supports_remotes(session, row.id, kind)
            row.kind = kind
        if body.active is not None:
            if not body.active:
                await ensure_provider_can_deactivate(session, row.id)
            elif activating:
                await ensure_runtime_capacity(session, ProviderAccount, "providers")
            row.active = body.active

    try:
        await mutate_runtime(session, "provider", row.id, op)
    except IntegrityError:
        raise conflict() from None
    return provider_dto(row, box(request))


@router.delete("/providers/{provider_id}", status_code=204, tags=["providers"])
async def providers_delete(
    provider_id: UUID,
    _: Annotated[User, Depends(require_permission("providers.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> None:
    row = await get_by_id(session, ProviderAccount, provider_id)
    if row is None:
        raise not_found()

    async def op() -> None:
        await reload_for_update(session, row)
        await ensure_provider_can_deactivate(session, row.id)
        await session.delete(row)

    try:
        await mutate_runtime(session, "provider", row.id, op)
    except IntegrityError:
        # Inactive remotes still reference the provider (ON DELETE RESTRICT).
        raise HTTPException(
            409, "a provider referenced by model remotes cannot be deleted"
        ) from None
