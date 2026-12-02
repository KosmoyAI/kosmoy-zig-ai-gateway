import logging
from pathlib import Path
from typing import Any

import pytest
import uvicorn
from pydantic import ValidationError

import kosmoy_control_plane.main as main_module
from kosmoy_control_plane.config import Settings
from kosmoy_control_plane.db.migrations import run_startup_migrations


@pytest.mark.asyncio
async def test_startup_migrations_leave_application_logging_alone(
    integration_settings: Settings, test_database: None
) -> None:
    application = logging.getLogger("kosmoy_control_plane.startup-probe")
    access = logging.getLogger("uvicorn.access")
    root = logging.getLogger()
    root_handlers, root_level = list(root.handlers), root.level

    await run_startup_migrations(integration_settings, Path("alembic.ini"))

    assert not application.disabled
    assert not access.disabled
    assert root.handlers == root_handlers and root.level == root_level


def test_bootstrap_password_is_required_with_the_api_minimum(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    for name, value in {
        "DATABASE_URL": "postgresql+asyncpg://kosmoy@127.0.0.1:5432/kosmoy_test",
        "JWT_SECRET": "j" * 32,
        "GATEWAY_KEY_SECRET": "g" * 32,
        "ENCRYPTION_KEY": "e" * 32,
        "RUNTIME_SYNC_TOKEN": "r" * 32,
    }.items():
        monkeypatch.setenv(f"KOSMOY_CONTROL_PLANE_{name}", value)
    monkeypatch.delenv("KOSMOY_CONTROL_PLANE_BOOTSTRAP_PASSWORD", raising=False)

    with pytest.raises(ValidationError, match="bootstrap_password"):
        Settings()
    monkeypatch.setenv("KOSMOY_CONTROL_PLANE_BOOTSTRAP_PASSWORD", "kosmoy")
    with pytest.raises(ValidationError, match="at least 12"):
        Settings()
    monkeypatch.setenv("KOSMOY_CONTROL_PLANE_BOOTSTRAP_PASSWORD", "twelve-chars")
    assert Settings().bootstrap_password.get_secret_value() == "twelve-chars"


def test_native_entry_point_listens_on_loopback(monkeypatch: pytest.MonkeyPatch) -> None:
    calls: list[dict[str, Any]] = []
    monkeypatch.setattr(uvicorn, "run", lambda *args, **kwargs: calls.append(kwargs))

    main_module.run()

    assert calls[0]["host"] == "127.0.0.1"
