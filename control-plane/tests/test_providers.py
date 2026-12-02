from typing import Any

import httpx
import pytest

SYNC_HEADERS = {"Authorization": "Bearer test-runtime-token-value-32bytes"}
AZURE = {"resource_name": "resource", "deployment": "deployment", "api_version": "2024-10-21"}


async def create_provider(
    client: httpx.AsyncClient, headers: dict[str, str], kind: str, config: dict[str, str]
) -> str:
    response = await client.post(
        "/api/v1/providers",
        headers=headers,
        json={"name": kind, "kind": kind, "config": {"api_key": "sk-original", **config}},
    )
    assert response.status_code == 201, response.text
    provider_id: str = response.json()["id"]
    return provider_id


async def published_config(client: httpx.AsyncClient) -> dict[str, Any]:
    snapshot = (await client.get("/internal/v1/runtime-snapshot", headers=SYNC_HEADERS)).json()
    config: dict[str, Any] = snapshot["providers"][0]["config"]
    return config


@pytest.mark.asyncio
async def test_moving_a_provider_to_another_origin_requires_a_new_key(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    c, h = api_client, admin_headers
    provider_id = await create_provider(
        c, h, "openai_compatible", {"base_url": "https://provider.example/v1"}
    )
    path = f"/api/v1/providers/{provider_id}"

    for base_url in (
        "https://attacker.example/v1",
        "https://provider.example:8443/v1",
        "http://provider.example/v1",
    ):
        response = await c.patch(path, headers=h, json={"config": {"base_url": base_url}})
        assert response.status_code == 422, (base_url, response.text)
    response = await c.patch(path, headers=h, json={"kind": "azure_openai", "config": AZURE})
    assert response.status_code == 422
    assert await published_config(c) == {
        "api_key": "sk-original",
        "base_url": "https://provider.example/v1",
    }

    same_origin = {"config": {"base_url": "https://PROVIDER.example:443/v2"}}
    assert (await c.patch(path, headers=h, json=same_origin)).status_code == 200
    moved = {"config": {"base_url": "https://other.example/v1", "api_key": "sk-other"}}
    assert (await c.patch(path, headers=h, json=moved)).status_code == 200
    assert await published_config(c) == {
        "api_key": "sk-other",
        "base_url": "https://other.example/v1",
    }


@pytest.mark.asyncio
async def test_moving_an_azure_provider_to_another_resource_requires_a_new_key(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    c, h = api_client, admin_headers
    path = f"/api/v1/providers/{await create_provider(c, h, 'azure_openai', AZURE)}"

    response = await c.patch(path, headers=h, json={"config": {"resource_name": "elsewhere"}})
    assert response.status_code == 422
    response = await c.patch(path, headers=h, json={"config": {"deployment": "other"}})
    assert response.status_code == 200
    rotated = {"config": {"resource_name": "elsewhere", "api_key": "sk-elsewhere"}}
    assert (await c.patch(path, headers=h, json=rotated)).status_code == 200
    assert await published_config(c) == {
        **AZURE,
        "api_key": "sk-elsewhere",
        "resource_name": "elsewhere",
        "deployment": "other",
    }


@pytest.mark.asyncio
async def test_deleting_a_provider_that_remotes_reference_conflicts(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    c, h = api_client, admin_headers
    provider_id = await create_provider(c, h, "openai", {"base_url": "https://provider.example/v1"})
    dialect = "openai_chat.v1"
    model = await c.post(
        "/api/v1/models",
        headers=h,
        json={
            "name": "retired",
            "active": False,
            "remotes": [
                {
                    "provider_account_id": provider_id,
                    "upstream_model": "upstream",
                    "position": 0,
                    "active": False,
                    "api_surface": "openai_chat",
                    "usage_dialect": dialect,
                    "pricing_calculator": dialect,
                }
            ],
        },
    )
    assert model.status_code == 201, model.text
    path = f"/api/v1/providers/{provider_id}"
    assert (await c.patch(path, headers=h, json={"active": False})).status_code == 200

    response = await c.delete(path, headers=h)

    assert response.status_code == 409
    assert "referenced by model remotes" in response.json()["detail"]
    assert (await c.get(path, headers=h)).status_code == 200
