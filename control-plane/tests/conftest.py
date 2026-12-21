from collections.abc import AsyncIterator
from pathlib import Path

import asyncpg  # type: ignore[import-untyped]
import httpx
import pytest
import pytest_asyncio
from pydantic import SecretStr
from sqlalchemy import delete

import kosmoy_control_plane.main as main_module
from kosmoy_control_plane.config import Settings
from kosmoy_control_plane.db.base import Base
from kosmoy_control_plane.db.migrations import run_startup_migrations
from kosmoy_control_plane.db.models.runtime import RuntimeState
from kosmoy_control_plane.db.session import Database


@pytest.fixture
def integration_settings() -> Settings:
    return Settings(
        database_url=SecretStr("postgresql+asyncpg://kosmoy@127.0.0.1:5432/kosmoy_test"),
        jwt_secret=SecretStr("test-jwt-secret-value-32-bytes!!"),
        gateway_key_secret=SecretStr("test-gateway-key-secret-32-bytes"),
        encryption_key=SecretStr("test-encryption-value-32-bytes!!"),
        runtime_sync_token=SecretStr("test-runtime-token-value-32bytes"),
        bootstrap_password=SecretStr("test-administrator-password"),
    )


@pytest_asyncio.fixture(scope="session")
async def test_database() -> AsyncIterator[None]:
    connection = await asyncpg.connect(
        user="kosmoy", host="127.0.0.1", port=5432, database="postgres"
    )
    try:
        exists = await connection.fetchval(
            "SELECT 1 FROM pg_database WHERE datname = 'kosmoy_test'"
        )
        if not exists:
            await connection.execute("CREATE DATABASE kosmoy_test")
    finally:
        await connection.close()
    yield


@pytest_asyncio.fixture
async def clean_database(
    integration_settings: Settings, test_database: None
) -> AsyncIterator[Database]:
    await run_startup_migrations(integration_settings, Path("alembic.ini"))
    database = Database(integration_settings)
    async with database.sessions.begin() as session:
        for table in reversed(Base.metadata.sorted_tables):
            await session.execute(delete(table))
        session.add(RuntimeState(id=1, revision=1))
    try:
        yield database
    finally:
        await database.close()


@pytest_asyncio.fixture
async def api_client(
    monkeypatch: pytest.MonkeyPatch,
    clean_database: Database,
    integration_settings: Settings,
) -> AsyncIterator[httpx.AsyncClient]:
    monkeypatch.setattr(main_module, "get_settings", lambda: integration_settings)
    app = main_module.create_app()
    async with app.router.lifespan_context(app):
        transport = httpx.ASGITransport(app=app)
        async with httpx.AsyncClient(transport=transport, base_url="http://test") as client:
            yield client


@pytest_asyncio.fixture
async def admin_headers(api_client: httpx.AsyncClient) -> dict[str, str]:
    response = await api_client.post(
        "/api/v1/auth/login",
        json={"username": "administrator", "password": "test-administrator-password"},
    )
    assert response.status_code == 200
    return {"Authorization": f"Bearer {response.json()['access_token']}"}
