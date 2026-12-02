from datetime import datetime
from decimal import Decimal
from uuid import UUID

from sqlalchemy import (
    BigInteger,
    Boolean,
    CheckConstraint,
    DateTime,
    ForeignKey,
    Index,
    Integer,
    Numeric,
    String,
    UniqueConstraint,
    Uuid,
    func,
)
from sqlalchemy.dialects.postgresql import JSONB
from sqlalchemy.orm import Mapped, mapped_column

from kosmoy_control_plane.db.base import Base, UUIDPrimaryKey


class UsageEvent(Base):
    __tablename__ = "usage_events"

    event_id: Mapped[UUID] = mapped_column(Uuid, primary_key=True)
    process_instance_id: Mapped[UUID] = mapped_column(Uuid, nullable=False)
    request_sequence: Mapped[int] = mapped_column(BigInteger, nullable=False)
    requested_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), nullable=False, index=True
    )
    gateway_id: Mapped[str] = mapped_column(String(64), nullable=False, index=True)
    credential_id: Mapped[str] = mapped_column(String(64), nullable=False)
    model_name: Mapped[str | None] = mapped_column(String(1024), index=True)
    provider_account_id: Mapped[str | None] = mapped_column(String(64), index=True)
    model_remote_id: Mapped[str | None] = mapped_column(String(64), index=True)
    provider_kind: Mapped[str | None] = mapped_column(String(32))
    api_surface: Mapped[str | None] = mapped_column(String(32))
    usage_dialect: Mapped[str | None] = mapped_column(String(64))
    pricing_calculator: Mapped[str | None] = mapped_column(String(64))
    usage_status: Mapped[str] = mapped_column(String(16), nullable=False, default="absent")
    raw_usage: Mapped[object | None] = mapped_column(JSONB(none_as_null=False))
    provider_reported_total: Mapped[Decimal | None] = mapped_column(Numeric(20, 6))
    provider_reported_cost: Mapped[Decimal | None] = mapped_column(Numeric(20, 10))
    provider_reported_currency: Mapped[str | None] = mapped_column(String(3))
    pricing_config_snapshot: Mapped[dict[str, object] | None] = mapped_column(JSONB)
    calculation_status: Mapped[str] = mapped_column(
        String(32), nullable=False, default="not_priced"
    )
    calculated_cost: Mapped[Decimal | None] = mapped_column(Numeric(20, 10))
    calculated_currency: Mapped[str | None] = mapped_column(String(3))
    mcp_server_name: Mapped[str | None] = mapped_column(String(256))
    outcome: Mapped[str] = mapped_column(String(64), nullable=False, index=True)
    streaming: Mapped[bool] = mapped_column(Boolean, nullable=False)
    downstream_status: Mapped[int | None] = mapped_column(Integer)
    upstream_status: Mapped[int | None] = mapped_column(Integer)
    request_bytes: Mapped[int] = mapped_column(BigInteger, nullable=False)
    response_bytes: Mapped[int] = mapped_column(BigInteger, nullable=False)
    prompt_tokens: Mapped[int | None] = mapped_column(BigInteger)
    cached_prompt_tokens: Mapped[int | None] = mapped_column(BigInteger)
    completion_tokens: Mapped[int | None] = mapped_column(BigInteger)
    queue_wait_us: Mapped[int | None] = mapped_column(BigInteger)
    preparation_us: Mapped[int | None] = mapped_column(BigInteger)
    transfer_us: Mapped[int | None] = mapped_column(BigInteger)
    first_byte_us: Mapped[int | None] = mapped_column(BigInteger)
    downstream_write_us: Mapped[int | None] = mapped_column(BigInteger)
    end_to_end_us: Mapped[int | None] = mapped_column(BigInteger)
    cost_usd: Mapped[Decimal | None] = mapped_column(Numeric(20, 10))
    input_price_per_million: Mapped[Decimal | None] = mapped_column(Numeric(18, 8))
    output_price_per_million: Mapped[Decimal | None] = mapped_column(Numeric(18, 8))
    cache_price_per_million: Mapped[Decimal | None] = mapped_column(Numeric(18, 8))
    persisted_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), nullable=False, server_default=func.now()
    )
    __table_args__ = (
        UniqueConstraint("process_instance_id", "request_sequence"),
        Index("ix_usage_events_gateway_requested_at", "gateway_id", "requested_at"),
        Index("ix_usage_events_model_requested_at", "model_name", "requested_at"),
        Index("ix_usage_events_provider_requested_at", "provider_account_id", "requested_at"),
        CheckConstraint(
            "usage_status IN ('complete', 'partial', 'absent', 'overflow')",
            name="ck_usage_events_usage_status",
        ),
        CheckConstraint(
            "((usage_status IN ('complete', 'partial')) = (raw_usage IS NOT NULL))",
            name="ck_usage_events_raw_usage_status",
        ),
        CheckConstraint(
            "calculation_status IN ('not_priced', 'calculated', 'provider_reported')",
            name="ck_usage_events_calculation_status",
        ),
    )


class UsageDimension(UUIDPrimaryKey, Base):
    __tablename__ = "usage_dimensions"
    event_id: Mapped[UUID] = mapped_column(
        ForeignKey("usage_events.event_id", ondelete="CASCADE"), nullable=False, index=True
    )
    namespace: Mapped[str] = mapped_column(String(64), nullable=False)
    metric: Mapped[str] = mapped_column(String(64), nullable=False)
    unit: Mapped[str] = mapped_column(String(32), nullable=False)
    quantity: Mapped[Decimal] = mapped_column(Numeric(24, 6), nullable=False)
    source_path: Mapped[str] = mapped_column(String(512), nullable=False)
    ordinal: Mapped[int] = mapped_column(Integer, nullable=False)
    attributes: Mapped[dict[str, object]] = mapped_column(JSONB, nullable=False, default=dict)
    __table_args__ = (UniqueConstraint("event_id", "ordinal"),)


class UsageChargeLine(UUIDPrimaryKey, Base):
    __tablename__ = "usage_charge_lines"
    event_id: Mapped[UUID] = mapped_column(
        ForeignKey("usage_events.event_id", ondelete="CASCADE"), nullable=False, index=True
    )
    dimension_id: Mapped[UUID] = mapped_column(
        ForeignKey("usage_dimensions.id", ondelete="CASCADE"), nullable=False
    )
    metric: Mapped[str] = mapped_column(String(64), nullable=False)
    unit: Mapped[str] = mapped_column(String(32), nullable=False)
    quantity: Mapped[Decimal] = mapped_column(Numeric(24, 6), nullable=False)
    rate: Mapped[Decimal] = mapped_column(Numeric(18, 8), nullable=False)
    amount: Mapped[Decimal] = mapped_column(Numeric(20, 10), nullable=False)
    currency: Mapped[str] = mapped_column(String(3), nullable=False)
    calculator: Mapped[str] = mapped_column(String(64), nullable=False)
    source_dimension_ordinal: Mapped[int] = mapped_column(Integer, nullable=False)
    source_dimension_id: Mapped[UUID] = mapped_column(Uuid, nullable=False)
    source_dimension_namespace: Mapped[str] = mapped_column(String(64), nullable=False)
