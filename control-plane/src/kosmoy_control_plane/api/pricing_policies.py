from datetime import datetime
from typing import Annotated
from uuid import UUID, uuid4

from fastapi import APIRouter, Depends, HTTPException
from pydantic import BaseModel, ConfigDict, model_validator
from sqlalchemy import or_, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.api.dependencies import get_session, require_permission
from kosmoy_control_plane.api.helpers import conflict, not_found
from kosmoy_control_plane.db.models.configuration import ModelRemote, RemotePricingPolicy
from kosmoy_control_plane.db.models.identity import User
from kosmoy_control_plane.usage_pricing import (
    PricingConfig,
    pricing_config_adapter,
    validate_pricing_config,
)

router = APIRouter(prefix="/api/v1", tags=["pricing-policies"])


class PricingPolicyWrite(BaseModel):
    model_config = ConfigDict(extra="forbid")
    valid_from: datetime
    valid_to: datetime | None = None
    config: PricingConfig

    @model_validator(mode="after")
    def valid_window(self) -> "PricingPolicyWrite":
        if self.valid_from.tzinfo is None or (
            self.valid_to is not None and self.valid_to.tzinfo is None
        ):
            raise ValueError("validity timestamps must include a timezone")
        if self.valid_to is not None and self.valid_to <= self.valid_from:
            raise ValueError("invalid validity window")
        return self


class PricingPolicyRead(PricingPolicyWrite):
    id: UUID
    model_remote_id: UUID


@router.get("/model-remotes/{remote_id}/pricing-policies", response_model=list[PricingPolicyRead])
async def pricing_policies_list(
    remote_id: UUID,
    _: Annotated[User, Depends(require_permission("models.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> list[PricingPolicyRead]:
    rows = await session.scalars(
        select(RemotePricingPolicy)
        .where(RemotePricingPolicy.model_remote_id == remote_id)
        .order_by(RemotePricingPolicy.valid_from)
    )
    return [
        PricingPolicyRead(
            id=row.id,
            model_remote_id=row.model_remote_id,
            valid_from=row.valid_from,
            valid_to=row.valid_to,
            config=pricing_config_adapter.validate_python(row.config),
        )
        for row in rows
    ]


@router.post(
    "/model-remotes/{remote_id}/pricing-policies", response_model=PricingPolicyRead, status_code=201
)
async def pricing_policies_create(
    remote_id: UUID,
    body: PricingPolicyWrite,
    _: Annotated[User, Depends(require_permission("models.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> PricingPolicyRead:
    remote = await session.get(ModelRemote, remote_id)
    if remote is None:
        raise not_found()
    try:
        config = validate_pricing_config(remote.pricing_calculator, body.config)
    except ValueError as error:
        raise HTTPException(422, str(error)) from error
    overlap = select(RemotePricingPolicy.id).where(
        RemotePricingPolicy.model_remote_id == remote_id,
        or_(RemotePricingPolicy.valid_to.is_(None), RemotePricingPolicy.valid_to > body.valid_from),
    )
    if body.valid_to is not None:
        overlap = overlap.where(RemotePricingPolicy.valid_from < body.valid_to)
    if await session.scalar(overlap) is not None:
        raise conflict()
    row = RemotePricingPolicy(
        id=uuid4(),
        model_remote_id=remote_id,
        valid_from=body.valid_from,
        valid_to=body.valid_to,
        calculator=config.calculator,
        config=config.model_dump(mode="json"),
    )
    session.add(row)
    try:
        await session.commit()
    except IntegrityError:
        await session.rollback()
        raise conflict() from None
    return PricingPolicyRead(
        id=row.id,
        model_remote_id=row.model_remote_id,
        valid_from=row.valid_from,
        valid_to=row.valid_to,
        config=config,
    )
