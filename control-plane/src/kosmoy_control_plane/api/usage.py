from datetime import datetime
from decimal import Decimal
from typing import Annotated, Literal
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Query
from pydantic import BaseModel, Field, JsonValue
from sqlalchemy import ColumnElement, func, or_, select
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.api.dependencies import get_session, require_permission
from kosmoy_control_plane.api.pagination import DEFAULT_PER_PAGE, MAX_PER_PAGE
from kosmoy_control_plane.db.models.configuration import ProviderAccount, ProviderKind
from kosmoy_control_plane.db.models.identity import User
from kosmoy_control_plane.db.models.usage import UsageChargeLine, UsageDimension, UsageEvent
from kosmoy_control_plane.usage_pricing import (
    ApiSurface,
    PricingCalculator,
    PricingConfig,
    UsageDialect,
)

router = APIRouter(prefix="/api/v1")


class UsageRead(BaseModel):
    event_id: UUID
    requested_at: datetime
    gateway_id: str
    model_name: str | None
    outcome: str
    request_bytes: int
    response_bytes: int
    cost_usd: Decimal | None
    usage_status: Literal["complete", "partial", "absent", "overflow"]
    usage_dialect: UsageDialect | None
    calculation_status: Literal["not_priced", "calculated", "provider_reported"]
    provider_reported_cost: Decimal | None
    calculated_cost: Decimal | None


class UsageDimensionRead(BaseModel):
    namespace: str
    metric: str
    unit: str
    quantity: Decimal
    source_path: str
    ordinal: int
    attributes: dict[str, object]


class UsageChargeLineRead(BaseModel):
    metric: str
    unit: str
    quantity: Decimal
    rate: Decimal
    amount: Decimal
    currency: str
    calculator: str
    source_dimension_ordinal: int
    source_dimension_id: UUID
    source_dimension_namespace: str


class UsageDetail(UsageRead):
    provider_kind: str | None
    pricing_calculator: PricingCalculator | None
    api_surface: ApiSurface | None
    raw_usage: JsonValue | None
    provider_reported_total: Decimal | None
    provider_reported_currency: str | None
    calculated_currency: str | None
    pricing_config_snapshot: PricingConfig | None
    dimensions: list[UsageDimensionRead]
    charge_lines: list[UsageChargeLineRead]


class MetricsRequestItem(BaseModel):
    request_id: UUID
    requested_at: datetime
    gateway_id: str
    provider_account_id: str
    model_name: str
    downstream_status: int | None
    end_to_end_ms: float
    upstream_ms: float
    delivery_ms: float
    gateway_overhead_ms: float
    total_tokens: int
    cost_usd: float | None
    outcome: str


class MetricsSummary(BaseModel):
    requests: int
    error_rate: float
    avg_end_to_end_ms: float
    avg_first_byte_ms: float
    total_tokens: int
    total_cost_usd: float


class MetricsWindow(BaseModel):
    from_: datetime = Field(alias="from")
    to: datetime


class MetricsPage(BaseModel):
    page: int
    pages: int
    items: int


class MetricsResponse(BaseModel):
    window: MetricsWindow
    summary: MetricsSummary
    page: MetricsPage
    requests: list[MetricsRequestItem]


@router.get("/usage/events", response_model=list[UsageRead], tags=["usage"])
async def usage_events(
    _: Annotated[User, Depends(require_permission("usage.read"))],
    session: Annotated[AsyncSession, Depends(get_session)],
    limit: Annotated[int, Query(ge=1, le=512)] = 100,
) -> list[UsageRead]:
    rows = list(
        await session.scalars(
            select(UsageEvent).order_by(UsageEvent.requested_at.desc()).limit(limit)
        )
    )
    return [UsageRead.model_validate(row, from_attributes=True) for row in rows]


@router.get("/usage/events/{event_id}", response_model=UsageDetail, tags=["usage"])
async def usage_event_detail(
    event_id: UUID,
    _: Annotated[User, Depends(require_permission("usage.read"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> UsageDetail:
    row = await session.get(UsageEvent, event_id)
    if row is None:
        raise HTTPException(404)
    dimensions = list(
        await session.scalars(
            select(UsageDimension)
            .where(UsageDimension.event_id == event_id)
            .order_by(UsageDimension.ordinal)
        )
    )
    charges = list(
        await session.scalars(
            select(UsageChargeLine)
            .where(UsageChargeLine.event_id == event_id)
            .order_by(UsageChargeLine.id)
        )
    )
    return UsageDetail(
        **UsageRead.model_validate(row, from_attributes=True).model_dump(),
        provider_kind=row.provider_kind,
        api_surface=row.api_surface,
        pricing_calculator=row.pricing_calculator,
        raw_usage=row.raw_usage,
        provider_reported_total=row.provider_reported_total,
        provider_reported_currency=row.provider_reported_currency,
        calculated_currency=row.calculated_currency,
        pricing_config_snapshot=row.pricing_config_snapshot,
        dimensions=[
            UsageDimensionRead.model_validate(item, from_attributes=True) for item in dimensions
        ],
        charge_lines=[
            UsageChargeLineRead.model_validate(item, from_attributes=True) for item in charges
        ],
    )


@router.get("/usage/metrics", response_model=MetricsResponse, tags=["usage"])
async def usage_metrics(
    _: Annotated[User, Depends(require_permission("usage.read"))],
    session: Annotated[AsyncSession, Depends(get_session)],
    from_: Annotated[datetime, Query(alias="from")],
    to: datetime,
    page: Annotated[int, Query(ge=1)] = 1,
    per_page: Annotated[int, Query(ge=1, le=MAX_PER_PAGE)] = DEFAULT_PER_PAGE,
    gateway_id: Annotated[UUID | None, Query()] = None,
    provider_id: Annotated[UUID | None, Query()] = None,
    provider_type: Annotated[ProviderKind | None, Query()] = None,
) -> MetricsResponse:
    if to <= from_:
        raise HTTPException(422, "invalid window")
    where: list[ColumnElement[bool]] = [
        UsageEvent.requested_at >= from_,
        UsageEvent.requested_at < to,
    ]
    if gateway_id is not None:
        where.append(UsageEvent.gateway_id == str(gateway_id))
    if provider_id is not None:
        where.append(UsageEvent.provider_account_id == str(provider_id))
    if provider_type is not None:
        provider_ids = list(
            await session.scalars(
                select(ProviderAccount.id).where(ProviderAccount.kind == provider_type)
            )
        )
        where.append(UsageEvent.provider_account_id.in_([str(value) for value in provider_ids]))
    items = await session.scalar(select(func.count()).select_from(UsageEvent).where(*where)) or 0
    aggregates = (
        await session.execute(
            select(
                func.count(),
                func.count().filter(
                    or_(UsageEvent.outcome != "ok", UsageEvent.downstream_status >= 400)
                ),
                func.coalesce(func.avg(UsageEvent.end_to_end_us), 0),
                func.coalesce(func.avg(UsageEvent.first_byte_us), 0),
                func.coalesce(
                    func.sum(
                        func.coalesce(UsageEvent.prompt_tokens, 0)
                        + func.coalesce(UsageEvent.completion_tokens, 0)
                    ),
                    0,
                ),
                func.coalesce(func.sum(UsageEvent.cost_usd), 0),
            ).where(*where)
        )
    ).one()
    rows = list(
        await session.scalars(
            select(UsageEvent)
            .where(*where)
            .order_by(UsageEvent.requested_at.desc(), UsageEvent.event_id)
            .offset((page - 1) * per_page)
            .limit(per_page)
        )
    )
    return MetricsResponse(
        window=MetricsWindow.model_validate({"from": from_, "to": to}),
        summary=MetricsSummary(
            requests=aggregates[0],
            error_rate=(aggregates[1] / aggregates[0] if aggregates[0] else 0),
            avg_end_to_end_ms=float(aggregates[2]) / 1000,
            avg_first_byte_ms=float(aggregates[3]) / 1000,
            total_tokens=aggregates[4],
            total_cost_usd=float(aggregates[5]),
        ),
        page=MetricsPage(
            page=page,
            pages=(items + per_page - 1) // per_page,
            items=items,
        ),
        requests=[
            MetricsRequestItem(
                request_id=row.event_id,
                requested_at=row.requested_at,
                gateway_id=row.gateway_id,
                provider_account_id=row.provider_account_id or "",
                model_name=row.model_name or "",
                downstream_status=row.downstream_status,
                end_to_end_ms=(row.end_to_end_us or 0) / 1000,
                upstream_ms=(row.transfer_us or 0) / 1000,
                delivery_ms=(row.downstream_write_us or 0) / 1000,
                gateway_overhead_ms=((row.queue_wait_us or 0) + (row.preparation_us or 0)) / 1000,
                total_tokens=(row.prompt_tokens or 0) + (row.completion_tokens or 0),
                cost_usd=float(row.cost_usd) if row.cost_usd is not None else None,
                outcome=row.outcome,
            )
            for row in rows
        ],
    )
