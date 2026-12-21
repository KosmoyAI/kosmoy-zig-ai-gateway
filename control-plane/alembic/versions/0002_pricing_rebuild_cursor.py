"""durable pricing rebuild cursor

Revision ID: 0002
Revises: 0001
"""

import sqlalchemy as sa
from alembic import op

revision = "0002"
down_revision = "0001"
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.add_column("pricing_rebuild_jobs", sa.Column("cursor_event_id", sa.Uuid(), nullable=True))
    op.add_column(
        "pricing_rebuild_jobs",
        sa.Column("processed_rows", sa.BigInteger(), nullable=False, server_default="0"),
    )


def downgrade() -> None:
    op.drop_column("pricing_rebuild_jobs", "processed_rows")
    op.drop_column("pricing_rebuild_jobs", "cursor_event_id")
