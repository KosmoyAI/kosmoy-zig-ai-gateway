"""provider usage dialects and remote pricing policies

Revision ID: 0007
Revises: 0006
"""

from collections.abc import Sequence

import sqlalchemy as sa
from sqlalchemy.dialects import postgresql

from alembic import op

revision: str = "0007"
down_revision: str | Sequence[str] | None = "0006"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.execute('CREATE EXTENSION IF NOT EXISTS btree_gist')
    op.add_column(
        "model_remotes",
        sa.Column("api_surface", sa.String(32), nullable=False, server_default="openai_chat"),
    )
    op.add_column(
        "model_remotes",
        sa.Column("usage_dialect", sa.String(64), nullable=False, server_default="openai_chat.v1"),
    )
    op.add_column(
        "model_remotes",
        sa.Column(
            "pricing_calculator", sa.String(64), nullable=False, server_default="openai_chat.v1"
        ),
    )
    op.execute(
        """
        UPDATE model_remotes AS remote
        SET api_surface = 'anthropic_messages',
            usage_dialect = 'anthropic_messages.v1',
            pricing_calculator = 'anthropic_messages.v1'
        FROM provider_accounts AS provider
        WHERE provider.id = remote.provider_account_id
          AND provider.kind = 'anthropic_compatible'
        """
    )
    op.alter_column("model_remotes", "api_surface", server_default=None)
    op.alter_column("model_remotes", "usage_dialect", server_default=None)
    op.alter_column("model_remotes", "pricing_calculator", server_default=None)
    op.create_table(
        "remote_pricing_policies",
        sa.Column("id", sa.Uuid(), primary_key=True),
        sa.Column(
            "model_remote_id",
            sa.Uuid(),
            sa.ForeignKey("model_remotes.id", ondelete="CASCADE"),
            nullable=False,
        ),
        sa.Column("valid_from", sa.DateTime(timezone=True), nullable=False),
        sa.Column("valid_to", sa.DateTime(timezone=True)),
        sa.Column("calculator", sa.String(64), nullable=False),
        sa.Column("config", postgresql.JSONB(), nullable=False),
        sa.Column(
            "created_at", sa.DateTime(timezone=True), nullable=False, server_default=sa.func.now()
        ),
        sa.UniqueConstraint("model_remote_id", "valid_from"),
    )
    op.create_index(
        "ix_remote_pricing_policies_model_remote_id", "remote_pricing_policies", ["model_remote_id"]
    )
    op.create_check_constraint(
        "ck_remote_pricing_policies_window",
        "remote_pricing_policies",
        "valid_to IS NULL OR valid_to > valid_from",
    )
    op.create_check_constraint(
        "ck_remote_pricing_policies_config_calculator",
        "remote_pricing_policies",
        "calculator = config ->> 'calculator'",
    )
    op.create_exclude_constraint(
        "ex_remote_pricing_policies_no_overlap",
        "remote_pricing_policies",
        ("model_remote_id", "="),
        (sa.func.tstzrange(sa.column("valid_from"), sa.column("valid_to"), "[)"), "&&"),
        using="gist",
    )
    for name, type_ in (
        ("model_remote_id", sa.String(64)),
        ("provider_kind", sa.String(32)),
        ("api_surface", sa.String(32)),
        ("usage_dialect", sa.String(64)),
        ("pricing_calculator", sa.String(64)),
        ("provider_reported_currency", sa.String(3)),
        ("calculated_currency", sa.String(3)),
    ):
        op.add_column("usage_events", sa.Column(name, type_))
    op.create_index("ix_usage_events_model_remote_id", "usage_events", ["model_remote_id"])
    op.add_column(
        "usage_events",
        sa.Column("usage_status", sa.String(16), nullable=False, server_default="absent"),
    )
    op.add_column("usage_events", sa.Column("raw_usage", postgresql.JSONB(none_as_null=False)))
    op.add_column("usage_events", sa.Column("provider_reported_total", sa.Numeric(20, 6)))
    op.add_column("usage_events", sa.Column("provider_reported_cost", sa.Numeric(20, 10)))
    op.add_column("usage_events", sa.Column("pricing_config_snapshot", postgresql.JSONB()))
    op.add_column(
        "usage_events",
        sa.Column("calculation_status", sa.String(32), nullable=False, server_default="not_priced"),
    )
    op.add_column("usage_events", sa.Column("calculated_cost", sa.Numeric(20, 10)))
    op.create_table(
        "usage_dimensions",
        sa.Column("id", sa.Uuid(), primary_key=True),
        sa.Column(
            "event_id",
            sa.Uuid(),
            sa.ForeignKey("usage_events.event_id", ondelete="CASCADE"),
            nullable=False,
        ),
        sa.Column("namespace", sa.String(64), nullable=False),
        sa.Column("metric", sa.String(64), nullable=False),
        sa.Column("unit", sa.String(32), nullable=False),
        sa.Column("quantity", sa.Numeric(24, 6), nullable=False),
        sa.Column("source_path", sa.String(512), nullable=False),
        sa.Column("ordinal", sa.Integer(), nullable=False),
        sa.Column("attributes", postgresql.JSONB(), nullable=False),
        sa.UniqueConstraint("event_id", "ordinal"),
    )
    op.create_index("ix_usage_dimensions_event_id", "usage_dimensions", ["event_id"])
    op.create_table(
        "usage_charge_lines",
        sa.Column("id", sa.Uuid(), primary_key=True),
        sa.Column(
            "event_id",
            sa.Uuid(),
            sa.ForeignKey("usage_events.event_id", ondelete="CASCADE"),
            nullable=False,
        ),
        sa.Column(
            "dimension_id",
            sa.Uuid(),
            sa.ForeignKey("usage_dimensions.id", ondelete="CASCADE"),
            nullable=False,
        ),
        sa.Column("metric", sa.String(64), nullable=False),
        sa.Column("unit", sa.String(32), nullable=False),
        sa.Column("quantity", sa.Numeric(24, 6), nullable=False),
        sa.Column("rate", sa.Numeric(18, 8), nullable=False),
        sa.Column("amount", sa.Numeric(20, 10), nullable=False),
        sa.Column("currency", sa.String(3), nullable=False),
        sa.Column("calculator", sa.String(64), nullable=False),
        sa.Column("source_dimension_ordinal", sa.Integer(), nullable=False),
        sa.Column("source_dimension_id", sa.Uuid(), nullable=False),
        sa.Column("source_dimension_namespace", sa.String(64), nullable=False),
    )
    op.create_index("ix_usage_charge_lines_event_id", "usage_charge_lines", ["event_id"])
    op.create_check_constraint(
        "ck_usage_events_usage_status",
        "usage_events",
        "usage_status IN ('complete', 'partial', 'absent', 'overflow')",
    )
    op.create_check_constraint(
        "ck_usage_events_raw_usage_status",
        "usage_events",
        "((usage_status IN ('complete', 'partial')) = (raw_usage IS NOT NULL))",
    )
    op.create_check_constraint(
        "ck_usage_events_calculation_status",
        "usage_events",
        "calculation_status IN ('not_priced', 'calculated', 'provider_reported')",
    )
    op.drop_table("pricing_rebuild_jobs")
    op.drop_table("model_prices")


def downgrade() -> None:
    raise RuntimeError("0007 removes obsolete pricing data and cannot be downgraded safely")
