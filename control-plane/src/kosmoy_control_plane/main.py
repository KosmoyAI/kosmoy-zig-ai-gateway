import asyncio
import logging
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager

import uvicorn
from fastapi import FastAPI
from sqlalchemy import select
from sqlalchemy.exc import DBAPIError

from kosmoy_control_plane.api.auth import router as auth_router
from kosmoy_control_plane.api.health import router as health_router
from kosmoy_control_plane.api.internal import router as internal_router
from kosmoy_control_plane.api.router import router as resources_router
from kosmoy_control_plane.bootstrap import initialize_application
from kosmoy_control_plane.config import Settings, get_settings
from kosmoy_control_plane.db.migrations import run_startup_migrations
from kosmoy_control_plane.db.session import Database
from kosmoy_control_plane.runtime.notifications import RuntimeNotifications
from kosmoy_control_plane.security.encryption import SecretBox

logger = logging.getLogger(__name__)


async def initialize_when_database_available(app: FastAPI, settings: Settings) -> None:
    delay = 1
    while True:
        try:
            await run_startup_migrations(settings)
            async with app.state.database.sessions() as session:
                await session.execute(select(1))
            await initialize_application(app.state.database, settings)
            await app.state.runtime_notifications.start()
            return
        except (ConnectionError, OSError, DBAPIError):
            logger.warning("PostgreSQL unavailable during startup; retrying in %s seconds", delay)
            await app.state.runtime_notifications.close()
            await app.state.database.close()
            await asyncio.sleep(delay)
            delay = min(delay * 2, 30)
            app.state.database = Database(settings)
            app.state.runtime_notifications = RuntimeNotifications(
                settings.database_url.get_secret_value()
            )


@asynccontextmanager
async def lifespan(app: FastAPI) -> AsyncIterator[None]:
    settings = get_settings()
    app.state.settings = settings
    app.state.database = Database(settings)
    app.state.secret_box = SecretBox(settings.encryption_key.get_secret_value())
    app.state.runtime_notifications = RuntimeNotifications(settings.database_url.get_secret_value())
    app.state.ready = False
    try:
        await initialize_when_database_available(app, settings)
        app.state.ready = True
        yield
    finally:
        app.state.ready = False
        await app.state.runtime_notifications.close()
        await app.state.database.close()


def create_app() -> FastAPI:
    app = FastAPI(title="Kosmoy Zig AI Gateway Control Plane", version="1.0.0", lifespan=lifespan)
    app.include_router(auth_router)
    app.include_router(health_router)
    app.include_router(internal_router)
    app.include_router(resources_router)
    return app


app = create_app()


def run() -> None:
    """Native entry point; it listens on loopback only. Containers pass --host."""
    uvicorn.run("kosmoy_control_plane.main:app", host="127.0.0.1", port=8081, factory=False)
