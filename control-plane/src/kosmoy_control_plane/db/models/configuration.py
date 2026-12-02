from datetime import datetime
from enum import StrEnum
from uuid import UUID

from sqlalchemy import (
    JSON,
    Boolean,
    CheckConstraint,
    DateTime,
    Enum,
    ForeignKey,
    LargeBinary,
    SmallInteger,
    String,
    UniqueConstraint,
    func,
)
from sqlalchemy.dialects.postgresql import JSONB, ExcludeConstraint
from sqlalchemy.orm import Mapped, mapped_column, relationship

from kosmoy_control_plane.db.base import Base, Timestamps, UUIDPrimaryKey


class ProviderKind(StrEnum):
    OPENAI = "openai"
    OPENAI_COMPATIBLE = "openai_compatible"
    ANTHROPIC_COMPATIBLE = "anthropic_compatible"
    AZURE_OPENAI = "azure_openai"


PROVIDER_PROTOCOL_FAMILIES: dict[ProviderKind, str] = {
    ProviderKind.OPENAI: "openai",
    ProviderKind.OPENAI_COMPATIBLE: "openai",
    ProviderKind.AZURE_OPENAI: "openai",
    ProviderKind.ANTHROPIC_COMPATIBLE: "anthropic",
}


def provider_protocol_family(kind: ProviderKind) -> str:
    return PROVIDER_PROTOCOL_FAMILIES[kind]


class ProviderAccount(UUIDPrimaryKey, Timestamps, Base):
    __tablename__ = "provider_accounts"

    name: Mapped[str] = mapped_column(String(256), nullable=False, unique=True)
    kind: Mapped[ProviderKind] = mapped_column(
        Enum(
            ProviderKind,
            name="provider_kind",
            native_enum=False,
            values_callable=lambda enum_type: [member.value for member in enum_type],
        ),
        nullable=False,
    )
    encrypted_config: Mapped[bytes] = mapped_column(LargeBinary, nullable=False)
    active: Mapped[bool] = mapped_column(Boolean, nullable=False, default=True)


class Model(UUIDPrimaryKey, Timestamps, Base):
    __tablename__ = "models"

    name: Mapped[str] = mapped_column(String(1024), nullable=False, unique=True)
    active: Mapped[bool] = mapped_column(Boolean, nullable=False, default=True)
    evaluator: Mapped[dict[str, object] | None] = mapped_column(JSON)
    remotes: Mapped[list["ModelRemote"]] = relationship(
        back_populates="model",
        cascade="all, delete-orphan",
        lazy="selectin",
        order_by=lambda: (ModelRemote.position, ModelRemote.id),
    )


class ModelRemote(UUIDPrimaryKey, Base):
    __tablename__ = "model_remotes"

    model_id: Mapped[UUID] = mapped_column(
        ForeignKey("models.id", ondelete="CASCADE"), nullable=False, index=True
    )
    provider_account_id: Mapped[UUID] = mapped_column(
        ForeignKey("provider_accounts.id", ondelete="RESTRICT"), nullable=False, index=True
    )
    upstream_model: Mapped[str] = mapped_column(String(1024), nullable=False)
    position: Mapped[int] = mapped_column(SmallInteger, nullable=False)
    active: Mapped[bool] = mapped_column(Boolean, nullable=False, default=True)
    api_surface: Mapped[str] = mapped_column(String(32), nullable=False)
    usage_dialect: Mapped[str] = mapped_column(String(64), nullable=False)
    pricing_calculator: Mapped[str] = mapped_column(String(64), nullable=False)
    model: Mapped[Model] = relationship(back_populates="remotes")
    pricing_policies: Mapped[list["RemotePricingPolicy"]] = relationship(
        back_populates="model_remote", cascade="all, delete-orphan"
    )


class RemotePricingPolicy(UUIDPrimaryKey, Base):
    __tablename__ = "remote_pricing_policies"

    model_remote_id: Mapped[UUID] = mapped_column(
        ForeignKey("model_remotes.id", ondelete="CASCADE"), nullable=False, index=True
    )
    valid_from: Mapped[datetime] = mapped_column(DateTime(timezone=True), nullable=False)
    valid_to: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    calculator: Mapped[str] = mapped_column(String(64), nullable=False)
    config: Mapped[dict[str, object]] = mapped_column(JSONB, nullable=False)
    created_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), nullable=False, server_default=func.now()
    )
    model_remote: Mapped[ModelRemote] = relationship(back_populates="pricing_policies")
    __table_args__ = (
        UniqueConstraint("model_remote_id", "valid_from"),
        CheckConstraint(
            "valid_to IS NULL OR valid_to > valid_from", name="ck_remote_pricing_policies_window"
        ),
        CheckConstraint(
            "calculator = config ->> 'calculator'",
            name="ck_remote_pricing_policies_config_calculator",
        ),
        ExcludeConstraint(
            ("model_remote_id", "="),
            (func.tstzrange(valid_from, valid_to, "[)"), "&&"),
            name="ex_remote_pricing_policies_no_overlap",
            using="gist",
        ),
    )


class McpServer(UUIDPrimaryKey, Timestamps, Base):
    __tablename__ = "mcp_servers"

    name: Mapped[str] = mapped_column(String(256), nullable=False, unique=True)
    upstream_url: Mapped[str] = mapped_column(String(4096), nullable=False)
    encrypted_header: Mapped[bytes | None] = mapped_column(LargeBinary)
    active: Mapped[bool] = mapped_column(Boolean, nullable=False, default=True)


class VirtualGateway(UUIDPrimaryKey, Timestamps, Base):
    __tablename__ = "virtual_gateways"

    name: Mapped[str] = mapped_column(String(256), nullable=False, unique=True)
    active: Mapped[bool] = mapped_column(Boolean, nullable=False, default=True)


class VirtualGatewayModel(Base):
    __tablename__ = "virtual_gateway_models"

    virtual_gateway_id: Mapped[UUID] = mapped_column(
        ForeignKey("virtual_gateways.id", ondelete="CASCADE"), primary_key=True
    )
    model_id: Mapped[UUID] = mapped_column(
        ForeignKey("models.id", ondelete="RESTRICT"), primary_key=True
    )


class VirtualGatewayMcp(Base):
    __tablename__ = "virtual_gateway_mcps"

    virtual_gateway_id: Mapped[UUID] = mapped_column(
        ForeignKey("virtual_gateways.id", ondelete="CASCADE"), primary_key=True
    )
    mcp_server_id: Mapped[UUID] = mapped_column(
        ForeignKey("mcp_servers.id", ondelete="RESTRICT"), primary_key=True
    )


class GatewayCredential(UUIDPrimaryKey, Base):
    __tablename__ = "gateway_credentials"

    virtual_gateway_id: Mapped[UUID] = mapped_column(
        ForeignKey("virtual_gateways.id", ondelete="CASCADE"), nullable=False, index=True
    )
    token_subject: Mapped[str] = mapped_column(String(64), nullable=False, unique=True)
    label: Mapped[str] = mapped_column(String(256), nullable=False)
    active: Mapped[bool] = mapped_column(Boolean, nullable=False, default=True)
    created_at: Mapped[datetime] = mapped_column(
        DateTime(timezone=True), nullable=False, server_default=func.now()
    )
    revoked_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
