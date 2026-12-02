"""add model remotes and evaluator configuration

Revision ID: 0005
Revises: 0004
"""

from collections.abc import Sequence

import sqlalchemy as sa

from alembic import op

revision: str = "0005"
down_revision: str | Sequence[str] | None = "0004"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    op.add_column("models", sa.Column("evaluator", sa.JSON(), nullable=True))
    op.create_table(
        "model_remotes",
        sa.Column("model_id", sa.Uuid(), nullable=False),
        sa.Column("provider_account_id", sa.Uuid(), nullable=False),
        sa.Column("upstream_model", sa.String(length=1024), nullable=False),
        sa.Column("position", sa.SmallInteger(), nullable=False),
        sa.Column("active", sa.Boolean(), nullable=False),
        sa.Column("id", sa.Uuid(), nullable=False),
        sa.ForeignKeyConstraint(
            ["model_id"], ["models.id"], name=op.f("fk_model_remotes_model_id_models"), ondelete="CASCADE"
        ),
        sa.ForeignKeyConstraint(
            ["provider_account_id"],
            ["provider_accounts.id"],
            name=op.f("fk_model_remotes_provider_account_id_provider_accounts"),
            ondelete="RESTRICT",
        ),
        sa.PrimaryKeyConstraint("id", name=op.f("pk_model_remotes")),
    )
    op.create_index(op.f("ix_model_remotes_model_id"), "model_remotes", ["model_id"])
    op.create_index(
        op.f("ix_model_remotes_provider_account_id"), "model_remotes", ["provider_account_id"]
    )
    op.execute(
        """
        INSERT INTO model_remotes (
            id, model_id, provider_account_id, upstream_model, position, active
        )
        SELECT id, id, provider_account_id, upstream_model, 0, true FROM models
        """
    )
    op.drop_index(op.f("ix_models_provider_account_id"), table_name="models")
    op.drop_constraint(
        op.f("fk_models_provider_account_id_provider_accounts"),
        "models",
        type_="foreignkey",
    )
    op.drop_column("models", "provider_account_id")
    op.drop_column("models", "upstream_model")


def downgrade() -> None:
    op.add_column(
        "models", sa.Column("provider_account_id", sa.Uuid(), nullable=True)
    )
    op.add_column(
        "models", sa.Column("upstream_model", sa.String(length=1024), nullable=True)
    )
    op.execute(
        """
        UPDATE models
        SET
            provider_account_id = (
                SELECT remote.provider_account_id
                FROM model_remotes AS remote
                WHERE remote.model_id = models.id
                ORDER BY remote.position, remote.id
                LIMIT 1
            ),
            upstream_model = (
                SELECT remote.upstream_model
                FROM model_remotes AS remote
                WHERE remote.model_id = models.id
                ORDER BY remote.position, remote.id
                LIMIT 1
            )
        """
    )
    op.execute(
        """
        DO $$
        BEGIN
            IF EXISTS (
                SELECT 1 FROM models
                WHERE provider_account_id IS NULL OR upstream_model IS NULL
            ) THEN
                RAISE EXCEPTION 'cannot downgrade: every model must have at least one remote';
            END IF;
        END $$
        """
    )
    op.alter_column("models", "provider_account_id", nullable=False)
    op.alter_column("models", "upstream_model", nullable=False)
    op.create_foreign_key(
        op.f("fk_models_provider_account_id_provider_accounts"),
        "models",
        "provider_accounts",
        ["provider_account_id"],
        ["id"],
        ondelete="RESTRICT",
    )
    op.create_index(
        op.f("ix_models_provider_account_id"),
        "models",
        ["provider_account_id"],
    )
    op.drop_index(op.f("ix_model_remotes_provider_account_id"), table_name="model_remotes")
    op.drop_index(op.f("ix_model_remotes_model_id"), table_name="model_remotes")
    op.drop_table("model_remotes")
    op.drop_column("models", "evaluator")
