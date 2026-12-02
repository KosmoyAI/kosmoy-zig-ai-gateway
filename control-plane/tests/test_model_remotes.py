from uuid import UUID

import httpx
import pytest


def provider_config(kind: str) -> dict[str, str]:
    if kind == "azure_openai":
        return {
            "api_key": "test-key",
            "resource_name": "resource",
            "deployment": "deployment",
            "api_version": "2024-10-21",
        }
    return {"api_key": "test-key", "base_url": "https://provider.example/v1"}


async def create_provider(
    client: httpx.AsyncClient,
    headers: dict[str, str],
    name: str,
    kind: str = "openai",
) -> UUID:
    response = await client.post(
        "/api/v1/providers",
        headers=headers,
        json={
            "name": name,
            "kind": kind,
            "config": provider_config(kind),
            "active": True,
        },
    )
    assert response.status_code == 201
    return UUID(response.json()["id"])


def remote(
    provider_id: UUID,
    upstream: str,
    position: int,
    dialect: str = "openai_chat.v1",
    surface: str = "openai_chat",
) -> dict[str, str | int | bool]:
    return {
        "provider_account_id": str(provider_id),
        "upstream_model": upstream,
        "position": position,
        "active": True,
        "api_surface": surface,
        "usage_dialect": dialect,
        "pricing_calculator": dialect,
    }


@pytest.mark.asyncio
async def test_provider_delete_removes_unreferenced_provider(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    provider_id = await create_provider(api_client, admin_headers, "delete-me")

    response = await api_client.delete(f"/api/v1/providers/{provider_id}", headers=admin_headers)
    assert response.status_code == 204

    response = await api_client.get(f"/api/v1/providers/{provider_id}", headers=admin_headers)
    assert response.status_code == 404


@pytest.mark.asyncio
async def test_model_remote_aggregate_and_runtime_snapshot(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    first_provider_id = await create_provider(api_client, admin_headers, "first")
    second_provider_id = await create_provider(api_client, admin_headers, "second")

    response = await api_client.post(
        "/api/v1/models",
        headers=admin_headers,
        json={
            "name": "logical-model",
            "active": True,
            "remotes": [
                remote(first_provider_id, "upstream-a", 10),
            ],
        },
    )
    assert response.status_code == 201
    model = response.json()
    model_id = model["id"]
    first_remote_id = model["remotes"][0]["id"]
    assert model["evaluator"] is None
    assert UUID(first_remote_id)

    rejected = await api_client.post(
        f"/api/v1/models/{model_id}/remotes",
        headers=admin_headers,
        json=remote(second_provider_id, "upstream-b", 5),
    )
    assert rejected.status_code == 422

    response = await api_client.patch(
        f"/api/v1/models/{model_id}",
        headers=admin_headers,
        json={"evaluator": {"kind": "quota_fallback"}},
    )
    assert response.status_code == 200
    assert response.json()["evaluator"] == {
        "kind": "quota_fallback",
        "probe_after_seconds": 60,
    }

    response = await api_client.post(
        f"/api/v1/models/{model_id}/remotes",
        headers=admin_headers,
        json=remote(second_provider_id, "upstream-b", 5),
    )
    assert response.status_code == 201
    second_remote_id = response.json()["id"]

    snapshot = await api_client.get(
        "/internal/v1/runtime-snapshot",
        headers={"Authorization": "Bearer test-runtime-token-value-32bytes"},
    )
    assert snapshot.status_code == 200
    payload = snapshot.json()
    assert payload["schema_version"] == 3
    assert payload["revision"] == 6
    runtime_model = payload["models"][0]
    assert runtime_model["id"] == model_id
    assert runtime_model["evaluator"] == {
        "kind": "quota_fallback",
        "probe_after_seconds": 60,
    }
    assert runtime_model["remotes"] == [
        {
            "id": second_remote_id,
            "provider_account_id": str(second_provider_id),
            "upstream_model": "upstream-b",
            "position": 5,
            "api_surface": "openai_chat",
            "usage_dialect": "openai_chat.v1",
            "pricing_calculator": "openai_chat.v1",
        },
        {
            "id": first_remote_id,
            "provider_account_id": str(first_provider_id),
            "upstream_model": "upstream-a",
            "position": 10,
            "api_surface": "openai_chat",
            "usage_dialect": "openai_chat.v1",
            "pricing_calculator": "openai_chat.v1",
        },
    ]
    assert "provider_account_id" not in runtime_model
    assert "upstream_model" not in runtime_model


@pytest.mark.asyncio
async def test_provider_with_active_remote_cannot_be_deactivated(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    provider_id = await create_provider(api_client, admin_headers, "in-use")
    response = await api_client.post(
        "/api/v1/models",
        headers=admin_headers,
        json={
            "name": "model",
            "active": False,
            "remotes": [
                remote(provider_id, "upstream", 0),
            ],
        },
    )
    assert response.status_code == 201

    response = await api_client.patch(
        f"/api/v1/providers/{provider_id}",
        headers=admin_headers,
        json={"active": False},
    )
    assert response.status_code == 422


@pytest.mark.asyncio
async def test_active_model_rejects_mixed_protocol_families(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    openai_provider_id = await create_provider(api_client, admin_headers, "openai")
    anthropic_provider_id = await create_provider(
        api_client, admin_headers, "anthropic", "anthropic_compatible"
    )

    response = await api_client.post(
        "/api/v1/models",
        headers=admin_headers,
        json={
            "name": "mixed-model",
            "active": True,
            "evaluator": {"kind": "priority"},
            "remotes": [
                remote(openai_provider_id, "openai-model", 0),
                remote(
                    anthropic_provider_id,
                    "anthropic-model",
                    1,
                    dialect="anthropic_messages.v1",
                    surface="anthropic_messages",
                ),
            ],
        },
    )
    assert response.status_code == 422
    assert "same upstream protocol family" in response.json()["detail"]


@pytest.mark.asyncio
async def test_provider_kind_change_rejects_mixed_protocol_families(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    first_provider_id = await create_provider(api_client, admin_headers, "first-kind")
    second_provider_id = await create_provider(api_client, admin_headers, "second-kind")
    response = await api_client.post(
        "/api/v1/models",
        headers=admin_headers,
        json={
            "name": "same-family-model",
            "active": True,
            "evaluator": {"kind": "priority"},
            "remotes": [
                remote(first_provider_id, "first-model", 0),
                remote(second_provider_id, "second-model", 1),
            ],
        },
    )
    assert response.status_code == 201

    response = await api_client.patch(
        f"/api/v1/providers/{second_provider_id}",
        headers=admin_headers,
        json={"kind": "anthropic_compatible"},
    )
    assert response.status_code == 422
    assert "would mix upstream protocol families" in response.json()["detail"]

    response = await api_client.get(
        f"/api/v1/providers/{second_provider_id}", headers=admin_headers
    )
    assert response.status_code == 200
    assert response.json()["kind"] == "openai"
