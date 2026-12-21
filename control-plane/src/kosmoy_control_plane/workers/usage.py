from datetime import datetime
from decimal import Decimal, InvalidOperation
from typing import Annotated, Literal
from uuid import UUID, uuid4

from pydantic import BaseModel, ConfigDict, Field, JsonValue, TypeAdapter, model_validator
from sqlalchemy import null, or_, select
from sqlalchemy.dialects.postgresql import insert
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.db.models.configuration import RemotePricingPolicy
from kosmoy_control_plane.db.models.usage import UsageChargeLine, UsageDimension, UsageEvent
from kosmoy_control_plane.usage_pricing import (
    ApiSurface,
    PricingCalculator,
    UsageDialect,
    calculate,
    extract_dimensions,
    validate_pair,
    validate_pricing_config,
)

# Integer fields persist into signed BIGINT columns and decimals into NUMERIC
# columns; values beyond them make the record invalid instead of failing the
# INSERT, and with it the whole batch.
NonNegative = Annotated[int, Field(ge=0, le=2**63 - 1)]
MAX_RAW_USAGE_BYTES = 16 * 1024
QUANTITY_LIMIT = Decimal(10) ** 18  # NUMERIC(24, 6): dimension and charge quantities
AMOUNT_LIMIT = Decimal(10) ** 10  # NUMERIC(20, 10): costs and charge amounts
json_value_adapter: TypeAdapter[JsonValue] = TypeAdapter(JsonValue)


class UsageMessage(BaseModel):
    model_config = ConfigDict(extra="forbid")
    schema_version: Literal[2]
    event_id: UUID
    process_instance_id: UUID
    request_sequence: NonNegative
    requested_at: datetime
    gateway_id: Annotated[str, Field(min_length=1, max_length=64)]
    credential_id: Annotated[str, Field(max_length=64)] = ""
    model_name: Annotated[str | None, Field(max_length=1024)] = None
    provider_account_id: Annotated[str | None, Field(max_length=64)] = None
    model_remote_id: Annotated[str | None, Field(max_length=64)] = None
    provider_kind: Annotated[str | None, Field(max_length=32)] = None
    api_surface: ApiSurface | None = None
    usage_dialect: UsageDialect | None = None
    pricing_calculator: PricingCalculator | None = None
    usage_status: Literal["complete", "partial", "absent", "overflow"] = "absent"
    raw_usage: JsonValue | None = None
    provider_reported_total: Decimal | None = Field(default=None, ge=0, lt=Decimal(10) ** 14)
    provider_reported_cost: Decimal | None = Field(
        default=None, ge=0, lt=AMOUNT_LIMIT, max_digits=20, decimal_places=10
    )
    provider_reported_currency: str | None = Field(default=None, min_length=3, max_length=3)
    mcp_server_name: Annotated[str | None, Field(max_length=256)] = None
    outcome: Annotated[str, Field(min_length=1, max_length=64)]
    streaming: bool
    downstream_status: Annotated[int | None, Field(ge=100, le=599)] = None
    upstream_status: Annotated[int | None, Field(ge=100, le=599)] = None
    request_bytes: NonNegative
    response_bytes: NonNegative
    prompt_tokens: NonNegative | None = None
    cached_prompt_tokens: NonNegative | None = None
    completion_tokens: NonNegative | None = None
    queue_wait_us: NonNegative | None = None
    preparation_us: NonNegative | None = None
    transfer_us: NonNegative | None = None
    first_byte_us: NonNegative | None = None
    downstream_write_us: NonNegative | None = None
    end_to_end_us: NonNegative | None = None

    @model_validator(mode="after")
    def bounded_raw_usage(self) -> "UsageMessage":
        raw_usage_present = "raw_usage" in self.model_fields_set
        if (
            raw_usage_present
            and len(json_value_adapter.dump_json(self.raw_usage)) > MAX_RAW_USAGE_BYTES
        ):
            raise ValueError("raw_usage exceeds 16384 bytes")
        if self.usage_status in {"complete", "partial"} and (
            not raw_usage_present or self.raw_usage is None
        ):
            raise ValueError("captured usage requires non-null raw_usage")
        if self.usage_status in {"absent", "overflow"} and raw_usage_present:
            raise ValueError("absent or overflow usage cannot include raw_usage")
        identities = (
            self.model_remote_id,
            self.provider_kind,
            self.api_surface,
            self.usage_dialect,
            self.pricing_calculator,
        )
        if any(value is not None for value in identities):
            if not all(value is not None for value in identities):
                raise ValueError("model usage identity fields must be supplied together")
            assert self.provider_kind is not None
            assert self.api_surface is not None
            assert self.usage_dialect is not None
            assert self.pricing_calculator is not None
            if not validate_pair(
                self.provider_kind,
                self.api_surface,
                self.usage_dialect,
                self.pricing_calculator,
            ):
                raise ValueError("unsupported usage dialect and calculator identity")
        if self.provider_reported_currency is not None:
            if (
                not self.provider_reported_currency.isalpha()
                or not self.provider_reported_currency.isupper()
            ):
                raise ValueError(
                    "provider_reported_currency must be an uppercase ISO currency code"
                )
        return self


async def persist_messages(session: AsyncSession, messages: list[UsageMessage]) -> int:
    inserted_count = 0
    for message in messages:
        policy = None
        if message.model_remote_id is not None:
            try:
                remote_id = UUID(message.model_remote_id)
            except ValueError:
                remote_id = None
            if remote_id is not None:
                policy = await session.scalar(
                    select(RemotePricingPolicy)
                    .where(
                        RemotePricingPolicy.model_remote_id == remote_id,
                        RemotePricingPolicy.calculator == message.pricing_calculator,
                        RemotePricingPolicy.valid_from <= message.requested_at,
                        or_(
                            RemotePricingPolicy.valid_to.is_(None),
                            RemotePricingPolicy.valid_to > message.requested_at,
                        ),
                    )
                    .order_by(RemotePricingPolicy.valid_from.desc())
                    .limit(1)
                )
        dimensions = (
            extract_dimensions(message.usage_dialect, message.raw_usage)
            if message.usage_dialect and isinstance(message.raw_usage, dict)
            else []
        )
        if any(item.quantity >= QUANTITY_LIMIT for item in dimensions):
            # Usage the columns cannot represent stays in raw_usage, unpriced.
            dimensions, policy = [], None
        config = None
        if policy is not None and message.pricing_calculator is not None:
            try:
                config = validate_pricing_config(message.pricing_calculator, policy.config)
            except ValueError:
                policy = None
        try:
            charges = calculate(config, dimensions) if config is not None else []
        except InvalidOperation:
            # One pathological price/quantity must not roll back valid neighbors.
            config, policy, charges = None, None, []
        calculated_cost = (
            sum((line.amount for line in charges), Decimal(0))
            if config is not None and message.usage_status in {"complete", "partial"}
            else None
        )
        if calculated_cost is not None and calculated_cost >= AMOUNT_LIMIT:
            # Amounts are non-negative, so the sum bounds every charge line.
            config, policy, charges, calculated_cost = None, None, [], None
        authoritative_openrouter = (
            message.pricing_calculator == PricingCalculator.OPENROUTER_CHAT_V1
            and message.provider_reported_cost is not None
        )
        status = (
            "provider_reported"
            if authoritative_openrouter
            else "calculated"
            if calculated_cost is not None
            else "not_priced"
        )
        values = message.model_dump(exclude={"schema_version", "raw_usage"}) | {
            "raw_usage": message.raw_usage if "raw_usage" in message.model_fields_set else null(),
            "pricing_config_snapshot": policy.config if policy is not None else None,
            "calculation_status": status,
            "calculated_cost": calculated_cost,
            "calculated_currency": config.currency
            if calculated_cost is not None and config is not None
            else None,
            "cost_usd": message.provider_reported_cost
            if authoritative_openrouter and (message.provider_reported_currency or "USD") == "USD"
            else calculated_cost
            if config is not None and config.currency == "USD"
            else None,
        }
        event_id = await session.scalar(
            insert(UsageEvent)
            .values(values)
            .on_conflict_do_nothing()
            .returning(UsageEvent.event_id)
        )
        if event_id is None:
            continue
        inserted_count += 1
        rows: dict[int, UsageDimension] = {}
        for item in dimensions:
            row = UsageDimension(
                id=uuid4(),
                event_id=event_id,
                namespace=item.namespace,
                metric=item.metric,
                unit=item.unit,
                quantity=item.quantity,
                source_path=item.source_path,
                ordinal=item.ordinal,
                attributes=item.attributes,
            )
            session.add(row)
            rows[item.ordinal] = row
        await session.flush()
        for line in charges:
            assert config is not None
            session.add(
                UsageChargeLine(
                    id=uuid4(),
                    event_id=event_id,
                    dimension_id=rows[line.dimension.ordinal].id,
                    metric=line.dimension.metric,
                    unit=line.unit,
                    quantity=line.quantity,
                    rate=line.rate,
                    amount=line.amount,
                    currency=config.currency,
                    calculator=config.calculator,
                    source_dimension_ordinal=line.dimension.ordinal,
                    source_dimension_id=rows[line.dimension.ordinal].id,
                    source_dimension_namespace=line.dimension.namespace,
                )
            )
        if authoritative_openrouter:
            provider_cost_dimension = UsageDimension(
                id=uuid4(),
                event_id=event_id,
                namespace=PricingCalculator.OPENROUTER_CHAT_V1,
                metric="provider_reported_cost",
                unit="usd",
                quantity=message.provider_reported_cost,
                source_path="/cost",
                ordinal=len(dimensions),
                attributes={"authoritative": True},
            )
            session.add(provider_cost_dimension)
            await session.flush()
            session.add(
                UsageChargeLine(
                    id=uuid4(),
                    event_id=event_id,
                    dimension_id=provider_cost_dimension.id,
                    metric=provider_cost_dimension.metric,
                    unit=provider_cost_dimension.unit,
                    quantity=provider_cost_dimension.quantity,
                    rate=Decimal(1),
                    amount=provider_cost_dimension.quantity,
                    currency=message.provider_reported_currency or "USD",
                    calculator=PricingCalculator.OPENROUTER_CHAT_V1,
                    source_dimension_ordinal=provider_cost_dimension.ordinal,
                    source_dimension_id=provider_cost_dimension.id,
                    source_dimension_namespace=provider_cost_dimension.namespace,
                )
            )
    return inserted_count


async def persist_message(session: AsyncSession, message: UsageMessage) -> bool:
    return await persist_messages(session, [message]) == 1
