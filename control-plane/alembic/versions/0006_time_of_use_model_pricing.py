"""add time-of-use model pricing

Revision ID: 0006
Revises: 0005
"""

from collections.abc import Sequence

import sqlalchemy as sa
from sqlalchemy.dialects import postgresql

from alembic import op

revision: str = "0006"
down_revision: str | Sequence[str] | None = "0005"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    op.add_column("model_prices", sa.Column("schedule_timezone", sa.String(64)))
    op.add_column("model_prices", sa.Column("peak_windows", postgresql.JSONB(astext_type=sa.Text())))
    op.add_column(
        "model_prices", sa.Column("peak_input_price_per_million", sa.Numeric(18, 8))
    )
    op.add_column(
        "model_prices", sa.Column("peak_output_price_per_million", sa.Numeric(18, 8))
    )
    op.add_column(
        "model_prices", sa.Column("peak_cache_price_per_million", sa.Numeric(18, 8))
    )
    op.create_check_constraint(
        "ck_model_prices_schedule_complete",
        "model_prices",
        """
        (schedule_timezone IS NULL AND peak_windows IS NULL
         AND peak_input_price_per_million IS NULL
         AND peak_output_price_per_million IS NULL
         AND peak_cache_price_per_million IS NULL)
        OR
        (schedule_timezone IS NOT NULL AND peak_windows IS NOT NULL
         AND peak_input_price_per_million IS NOT NULL
         AND peak_output_price_per_million IS NOT NULL)
        """,
    )
    op.create_check_constraint(
        "ck_model_prices_peak_input_price_nonnegative",
        "model_prices",
        "peak_input_price_per_million >= 0",
    )
    op.create_check_constraint(
        "ck_model_prices_peak_output_price_nonnegative",
        "model_prices",
        "peak_output_price_per_million >= 0",
    )
    op.create_check_constraint(
        "ck_model_prices_peak_cache_price_nonnegative",
        "model_prices",
        "peak_cache_price_per_million >= 0",
    )


def downgrade() -> None:
    op.drop_constraint(
        "ck_model_prices_peak_cache_price_nonnegative", "model_prices", type_="check"
    )
    op.drop_constraint(
        "ck_model_prices_peak_output_price_nonnegative", "model_prices", type_="check"
    )
    op.drop_constraint(
        "ck_model_prices_peak_input_price_nonnegative", "model_prices", type_="check"
    )
    op.drop_constraint("ck_model_prices_schedule_complete", "model_prices", type_="check")
    op.drop_column("model_prices", "peak_cache_price_per_million")
    op.drop_column("model_prices", "peak_output_price_per_million")
    op.drop_column("model_prices", "peak_input_price_per_million")
    op.drop_column("model_prices", "peak_windows")
    op.drop_column("model_prices", "schedule_timezone")
