import asyncio
from pathlib import Path

from alembic.config import Config

from alembic import command
from kosmoy_control_plane.config import Settings


def _upgrade_to_head(settings: Settings, config_path: Path) -> None:
    config = Config(str(config_path))
    config.attributes["configure_logging"] = False
    config.set_main_option(
        "sqlalchemy.url", settings.database_url.get_secret_value().replace("%", "%%")
    )
    command.upgrade(config, "head")


async def run_startup_migrations(
    settings: Settings, config_path: Path = Path("alembic.ini")
) -> None:
    if not settings.startup_migrations_enabled:
        return
    await asyncio.to_thread(_upgrade_to_head, settings, config_path)
