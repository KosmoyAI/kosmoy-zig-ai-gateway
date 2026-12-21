import asyncio
import threading
import time
from collections.abc import AsyncIterator

import httpx
import pytest
import pytest_asyncio

import kosmoy_control_plane.main as main_module
from kosmoy_control_plane.config import Settings
from kosmoy_control_plane.db.session import Database
from kosmoy_control_plane.security import passwords


@pytest.mark.asyncio
async def test_hashes_run_off_the_event_loop_within_the_cap(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    loop = asyncio.get_running_loop()
    at_cap = asyncio.Event()
    lock = threading.Lock()
    release = threading.Event()
    running = peak = 0
    threads: set[int] = set()
    real_verify = passwords._verify

    def held(password_hash: str | None, password: str) -> bool:
        nonlocal running, peak
        with lock:
            running += 1
            peak = max(peak, running)
            threads.add(threading.get_ident())
            if running == passwords.MAX_CONCURRENT_HASHES:
                loop.call_soon_threadsafe(at_cap.set)
        release.wait(timeout=2)
        with lock:
            running -= 1
        return real_verify(password_hash, password)

    monkeypatch.setattr(passwords, "_verify", held)
    stored = await passwords.hash_password("correct horse battery")
    verifying = asyncio.gather(
        *(passwords.verify_password(stored, "correct horse battery") for _ in range(12))
    )
    try:
        # Workers stay inside their hash until released; the event loop keeps
        # running meanwhile, and no hash beyond the cap starts.
        await asyncio.wait_for(at_cap.wait(), timeout=5)
        await asyncio.sleep(0.1)
        assert running == passwords.MAX_CONCURRENT_HASHES
    finally:
        release.set()

    assert all(await verifying)
    assert peak == passwords.MAX_CONCURRENT_HASHES
    assert threading.get_ident() not in threads


@pytest_asyncio.fixture
async def one_connection_client(
    monkeypatch: pytest.MonkeyPatch, clean_database: Database, integration_settings: Settings
) -> AsyncIterator[httpx.AsyncClient]:
    settings = integration_settings.model_copy(update={"database_pool_size": 1})
    monkeypatch.setattr(main_module, "get_settings", lambda: settings)
    app = main_module.create_app()
    async with app.router.lifespan_context(app):
        transport = httpx.ASGITransport(app=app)
        async with httpx.AsyncClient(transport=transport, base_url="http://test") as client:
            yield client


@pytest.mark.asyncio
async def test_login_holds_no_database_connection_while_hashing(
    monkeypatch: pytest.MonkeyPatch, one_connection_client: httpx.AsyncClient
) -> None:
    real_verify = passwords._verify

    def slow(password_hash: str | None, password: str) -> bool:
        time.sleep(0.3)
        return real_verify(password_hash, password)

    monkeypatch.setattr(passwords, "_verify", slow)

    async def finished(request: asyncio.Future[httpx.Response]) -> tuple[int, float]:
        response = await request
        return response.status_code, time.monotonic()

    login = asyncio.create_task(
        finished(
            asyncio.ensure_future(
                one_connection_client.post(
                    "/api/v1/auth/login",
                    json={"username": "administrator", "password": "test-administrator-password"},
                )
            )
        )
    )
    await asyncio.sleep(0.1)
    ready_status, ready_at = await finished(
        asyncio.ensure_future(one_connection_client.get("/health/ready"))
    )
    login_status, login_at = await login

    assert (ready_status, login_status) == (200, 200)
    assert ready_at < login_at
