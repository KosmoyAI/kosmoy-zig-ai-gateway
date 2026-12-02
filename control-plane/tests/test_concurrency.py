"""Runtime writes that race each other must each see the other's result.

Every request here resolves its target while another transaction holds the
runtime state lock, so all of them read before any of them can write.
"""

import asyncio
from collections.abc import Coroutine
from typing import Any

import httpx
import pytest
from sqlalchemy import select

from kosmoy_control_plane.db.models.runtime import RuntimeState
from kosmoy_control_plane.db.session import Database

SYNC_HEADERS = {"Authorization": "Bearer test-runtime-token-value-32bytes"}
BASE_URL = "https://provider.example/v1"


async def behind_the_runtime_lock(
    database: Database, requests: list[Coroutine[Any, Any, httpx.Response]]
) -> list[int]:
    async with database.sessions.begin() as blocker:
        await blocker.scalar(select(RuntimeState).where(RuntimeState.id == 1).with_for_update())
        tasks = [asyncio.create_task(request) for request in requests]
        await asyncio.sleep(0.3)
    return sorted(response.status_code for response in await asyncio.gather(*tasks))


async def create_provider(client: httpx.AsyncClient, headers: dict[str, str]) -> str:
    response = await client.post(
        "/api/v1/providers",
        headers=headers,
        json={
            "name": "provider",
            "kind": "openai",
            "config": {"api_key": "sk-original", "base_url": BASE_URL},
        },
    )
    assert response.status_code == 201, response.text
    provider_id: str = response.json()["id"]
    return provider_id


def remote(provider_id: str, position: int) -> dict[str, object]:
    return {
        "provider_account_id": provider_id,
        "upstream_model": f"upstream-{position}",
        "position": position,
        "api_surface": "openai_chat",
        "usage_dialect": "openai_chat.v1",
        "pricing_calculator": "openai_chat.v1",
    }


async def create_model(
    client: httpx.AsyncClient, headers: dict[str, str], provider_id: str, remotes: int
) -> dict[str, Any]:
    response = await client.post(
        "/api/v1/models",
        headers=headers,
        json={
            "name": "model",
            "evaluator": {"kind": "priority"},
            "remotes": [remote(provider_id, position) for position in range(remotes)],
        },
    )
    assert response.status_code == 201, response.text
    model: dict[str, Any] = response.json()
    return model


@pytest.mark.asyncio
async def test_concurrent_remote_deactivations_keep_one_active_remote(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str], clean_database: Database
) -> None:
    c, h = api_client, admin_headers
    model = await create_model(c, h, await create_provider(c, h), remotes=2)
    path = f"/api/v1/models/{model['id']}/remotes"

    statuses = await behind_the_runtime_lock(
        clean_database,
        [
            c.patch(f"{path}/{item['id']}", headers=h, json={"active": False})
            for item in model["remotes"]
        ],
    )

    assert statuses == [200, 422]
    stored = (await c.get(f"/api/v1/models/{model['id']}", headers=h)).json()
    assert [item["active"] for item in stored["remotes"]].count(True) == 1
    assert (await c.get("/internal/v1/runtime-snapshot", headers=SYNC_HEADERS)).status_code == 200


@pytest.mark.asyncio
async def test_concurrent_provider_config_patches_keep_both_changes(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str], clean_database: Database
) -> None:
    c, h = api_client, admin_headers
    provider_id = await create_provider(c, h)
    path = f"/api/v1/providers/{provider_id}"

    statuses = await behind_the_runtime_lock(
        clean_database,
        [
            c.patch(path, headers=h, json={"config": {"api_key": "sk-rotated"}}),
            c.patch(path, headers=h, json={"config": {"base_url": f"{BASE_URL}/v2"}}),
        ],
    )

    assert statuses == [200, 200]
    snapshot = (await c.get("/internal/v1/runtime-snapshot", headers=SYNC_HEADERS)).json()
    assert snapshot["providers"][0]["config"] == {
        "api_key": "sk-rotated",
        "base_url": f"{BASE_URL}/v2",
    }


@pytest.mark.asyncio
async def test_concurrent_remote_creations_respect_the_remote_cap(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str], clean_database: Database
) -> None:
    c, h = api_client, admin_headers
    provider_id = await create_provider(c, h)
    model = await create_model(c, h, provider_id, remotes=15)
    path = f"/api/v1/models/{model['id']}/remotes"

    statuses = await behind_the_runtime_lock(
        clean_database,
        [c.post(path, headers=h, json=remote(provider_id, position)) for position in (15, 16)],
    )

    assert statuses == [201, 422]
    stored = (await c.get(f"/api/v1/models/{model['id']}", headers=h)).json()
    assert len(stored["remotes"]) == 16
