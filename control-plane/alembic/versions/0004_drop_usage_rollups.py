"""drop usage rollups

Revision ID: 0004
Revises: 0003
"""

from collections.abc import Sequence

import sqlalchemy as sa

from alembic import op

revision: str = "0004"
down_revision: str | Sequence[str] | None = "0003"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    op.drop_table("usage_rollups_1m")


def downgrade() -> None:
    op.create_table(
        "usage_rollups_1m",
        sa.Column("minute", sa.DateTime(timezone=True), nullable=False),
        sa.Column("gateway_id", sa.String(length=64), nullable=False),
        sa.Column("model_name", sa.String(length=1024), nullable=False),
        sa.Column("provider_account_id", sa.String(length=64), nullable=False),
        sa.Column("outcome", sa.String(length=64), nullable=False),
        sa.Column("request_count", sa.BigInteger(), nullable=False),
        sa.Column("request_bytes", sa.BigInteger(), nullable=False),
        sa.Column("response_bytes", sa.BigInteger(), nullable=False),
        sa.Column("prompt_tokens", sa.BigInteger(), nullable=False),
        sa.Column("completion_tokens", sa.BigInteger(), nullable=False),
        sa.Column("cost_usd", sa.Numeric(precision=20, scale=10), nullable=False),
        sa.PrimaryKeyConstraint(
            "minute",
            "gateway_id",
            "model_name",
            "provider_account_id",
            "outcome",
            name=op.f("pk_usage_rollups_1m"),
        ),
    )
    op.execute(
        """
        INSERT INTO usage_rollups_1m (
            minute, gateway_id, model_name, provider_account_id, outcome,
            request_count, request_bytes, response_bytes, prompt_tokens,
            completion_tokens, cost_usd
        )
        SELECT
            date_trunc('minute', requested_at), gateway_id,
            coalesce(model_name, ''), coalesce(provider_account_id, ''), outcome,
            count(*), sum(request_bytes), sum(response_bytes),
            coalesce(sum(prompt_tokens), 0), coalesce(sum(completion_tokens), 0),
            coalesce(sum(cost_usd), 0)
        FROM usage_events
        GROUP BY date_trunc('minute', requested_at), gateway_id,
            coalesce(model_name, ''), coalesce(provider_account_id, ''), outcome
        """
    )
