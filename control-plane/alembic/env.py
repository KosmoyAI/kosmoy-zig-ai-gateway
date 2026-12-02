import asyncio
import os
from logging.config import fileConfig

from sqlalchemy import pool
from sqlalchemy.ext.asyncio import async_engine_from_config

import kosmoy_control_plane.db.models  # noqa: F401
from alembic import context
from kosmoy_control_plane.db.base import Base

config = context.config
# The alembic CLI configures logging from alembic.ini. When the application runs
# the migrations in its lifespan it owns logging, and fileConfig would disable
# every logger that already exists (uvicorn's and the application's).
if config.config_file_name and config.attributes.get("configure_logging", True):
    fileConfig(config.config_file_name)

database_url = config.get_main_option("sqlalchemy.url") or os.environ.get(
    "KOSMOY_CONTROL_PLANE_DATABASE_URL"
)
if not database_url:
    raise RuntimeError("sqlalchemy.url is required for migrations")
config.set_main_option("sqlalchemy.url", database_url.replace("%", "%%"))
target_metadata = Base.metadata


def run_migrations_offline() -> None:
    context.configure(
        url=database_url,
        target_metadata=target_metadata,
        literal_binds=True,
        dialect_opts={"paramstyle": "named"},
        compare_type=True,
    )
    with context.begin_transaction():
        context.run_migrations()


def do_run_migrations(connection: object) -> None:
    context.configure(connection=connection, target_metadata=target_metadata, compare_type=True)
    with context.begin_transaction():
        context.run_migrations()


async def run_async_migrations() -> None:
    engine = async_engine_from_config(
        config.get_section(config.config_ini_section, {}),
        prefix="sqlalchemy.",
        poolclass=pool.NullPool,
    )
    async with engine.connect() as connection:
        await connection.run_sync(do_run_migrations)
    await engine.dispose()


def run_migrations_online() -> None:
    asyncio.run(run_async_migrations())


if context.is_offline_mode():
    run_migrations_offline()
else:
    run_migrations_online()
