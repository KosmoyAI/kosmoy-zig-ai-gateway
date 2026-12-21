from datetime import UTC, datetime
from uuid import UUID, uuid4

import httpx
import pytest

from kosmoy_control_plane.db.models.configuration import ProviderAccount, ProviderKind
from kosmoy_control_plane.db.session import Database
from kosmoy_control_plane.security.encryption import SecretBox
from kosmoy_control_plane.workers.usage import UsageMessage, persist_message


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
    assert response.status_code == 201, response.text
    return UUID(response.json()["id"])


async def create_model(
    client: httpx.AsyncClient,
    headers: dict[str, str],
    name: str,
    provider_id: UUID,
    active: bool = True,
) -> UUID:
    response = await client.post(
        "/api/v1/models",
        headers=headers,
        json={
            "name": name,
            "active": active,
            "remotes": [
                {
                    "provider_account_id": str(provider_id),
                    "upstream_model": f"upstream-{name}",
                    "position": 0,
                    "active": True,
                    "api_surface": "openai_chat",
                    "usage_dialect": "openai_chat.v1",
                    "pricing_calculator": "openai_chat.v1",
                }
            ],
        },
    )
    assert response.status_code == 201, response.text
    return UUID(response.json()["id"])


async def create_gateway(
    client: httpx.AsyncClient,
    headers: dict[str, str],
    name: str,
    model_ids: list[UUID],
    mcp_ids: list[UUID] | None = None,
) -> UUID:
    response = await client.post(
        "/api/v1/virtual-gateways",
        headers=headers,
        json={
            "name": name,
            "active": True,
            "model_ids": [str(value) for value in model_ids],
            "mcp_server_ids": [str(value) for value in (mcp_ids or [])],
        },
    )
    assert response.status_code == 201, response.text
    return UUID(response.json()["id"])


async def create_mcp(
    client: httpx.AsyncClient,
    headers: dict[str, str],
    name: str,
) -> UUID:
    response = await client.post(
        "/api/v1/mcp-servers",
        headers=headers,
        json={"name": name, "upstream_url": "http://example.test/mcp", "active": True},
    )
    assert response.status_code == 201, response.text
    return UUID(response.json()["id"])


@pytest.mark.asyncio
async def test_providers_list_paginates_and_filters_by_kind(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    await create_provider(api_client, admin_headers, "openai-a", "openai")
    await create_provider(api_client, admin_headers, "openai-b", "openai")
    await create_provider(api_client, admin_headers, "anthropic-a", "anthropic_compatible")

    all_response = await api_client.get("/api/v1/providers", headers=admin_headers)
    assert all_response.status_code == 200
    body = all_response.json()
    assert body["items"] == 3
    assert body["pages"] == 1
    assert len(body["data"]) == 3

    page_response = await api_client.get(
        "/api/v1/providers?per_page=2&page=2", headers=admin_headers
    )
    assert page_response.status_code == 200
    paged = page_response.json()
    assert paged["items"] == 3
    assert paged["pages"] == 2
    assert len(paged["data"]) == 1

    kind_response = await api_client.get("/api/v1/providers?kind=openai", headers=admin_headers)
    assert kind_response.status_code == 200
    filtered = kind_response.json()
    assert filtered["items"] == 2
    assert {row["name"] for row in filtered["data"]} == {"openai-a", "openai-b"}


@pytest.mark.asyncio
async def test_models_list_filters_by_provider_type_and_gateway(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    openai_provider = await create_provider(api_client, admin_headers, "openai", "openai")
    azure_provider = await create_provider(api_client, admin_headers, "azure", "azure_openai")
    openai_model = await create_model(api_client, admin_headers, "openai-model", openai_provider)
    azure_model = await create_model(api_client, admin_headers, "azure-model", azure_provider)

    by_provider = await api_client.get(
        f"/api/v1/models?provider_id={openai_provider}", headers=admin_headers
    )
    assert by_provider.status_code == 200
    provider_body = by_provider.json()
    assert provider_body["items"] == 1
    assert provider_body["data"][0]["name"] == "openai-model"

    by_type = await api_client.get(
        "/api/v1/models?provider_type=azure_openai", headers=admin_headers
    )
    assert by_type.status_code == 200
    type_body = by_type.json()
    assert type_body["items"] == 1
    assert type_body["data"][0]["name"] == "azure-model"

    gateway = await create_gateway(api_client, admin_headers, "gw", [openai_model])
    by_gateway = await api_client.get(f"/api/v1/models?gateway_id={gateway}", headers=admin_headers)
    assert by_gateway.status_code == 200
    gateway_body = by_gateway.json()
    assert gateway_body["items"] == 1
    assert gateway_body["data"][0]["name"] == "openai-model"

    paginated = await api_client.get("/api/v1/models?per_page=1&page=1", headers=admin_headers)
    assert paginated.status_code == 200
    page_body = paginated.json()
    assert page_body["items"] == 2
    assert page_body["pages"] == 2
    assert len(page_body["data"]) == 1

    assert azure_model


@pytest.mark.asyncio
async def test_gateways_list_filters_by_provider_and_type(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    openai_provider = await create_provider(api_client, admin_headers, "openai", "openai")
    azure_provider = await create_provider(api_client, admin_headers, "azure", "azure_openai")
    openai_model = await create_model(api_client, admin_headers, "openai-model", openai_provider)
    azure_model = await create_model(api_client, admin_headers, "azure-model", azure_provider)
    openai_gateway = await create_gateway(api_client, admin_headers, "openai-gw", [openai_model])
    await create_gateway(api_client, admin_headers, "azure-gw", [azure_model])

    by_provider = await api_client.get(
        f"/api/v1/virtual-gateways?provider_id={openai_provider}", headers=admin_headers
    )
    assert by_provider.status_code == 200
    provider_body = by_provider.json()
    assert provider_body["items"] == 1
    assert provider_body["data"][0]["name"] == "openai-gw"

    by_type = await api_client.get(
        "/api/v1/virtual-gateways?provider_type=azure_openai", headers=admin_headers
    )
    assert by_type.status_code == 200
    type_body = by_type.json()
    assert type_body["items"] == 1
    assert type_body["data"][0]["name"] == "azure-gw"

    assert openai_gateway


@pytest.mark.asyncio
async def test_mcps_list_filters_by_gateway(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    bound_mcp = await create_mcp(api_client, admin_headers, "bound")
    unbound_mcp = await create_mcp(api_client, admin_headers, "unbound")
    gateway = await create_gateway(api_client, admin_headers, "gw", [], mcp_ids=[bound_mcp])

    response = await api_client.get(
        f"/api/v1/mcp-servers?gateway_id={gateway}", headers=admin_headers
    )
    assert response.status_code == 200
    body = response.json()
    assert body["items"] == 1
    assert body["data"][0]["name"] == "bound"

    all_response = await api_client.get("/api/v1/mcp-servers", headers=admin_headers)
    assert all_response.status_code == 200
    assert all_response.json()["items"] == 2

    assert unbound_mcp


@pytest.mark.asyncio
async def test_usage_metrics_filters_by_gateway_provider_and_type(
    clean_database: Database, api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    box = SecretBox("test-encryption-value-32-bytes!!")
    async with clean_database.sessions.begin() as session:
        openai_provider = ProviderAccount(
            name="metrics-openai",
            kind=ProviderKind.OPENAI,
            encrypted_config=box.encrypt_json({"api_key": "secret"}),
        )
        azure_provider = ProviderAccount(
            name="metrics-azure",
            kind=ProviderKind.AZURE_OPENAI,
            encrypted_config=box.encrypt_json({"api_key": "secret"}),
        )
        session.add_all([openai_provider, azure_provider])
        await session.flush()
        openai_id = openai_provider.id
        azure_id = azure_provider.id

        async def event(gateway: str, provider: UUID, sequence: int) -> None:
            await persist_message(
                session,
                UsageMessage(
                    schema_version=2,
                    event_id=uuid4(),
                    process_instance_id=uuid4(),
                    request_sequence=sequence,
                    requested_at=datetime(2026, 2, 1, tzinfo=UTC),
                    gateway_id=gateway,
                    credential_id="credential",
                    model_name="model",
                    provider_account_id=str(provider),
                    model_remote_id=str(uuid4()),
                    usage_status="complete",
                    raw_usage={"prompt_tokens": 10, "completion_tokens": 20},
                    provider_kind="openai_compatible",
                    api_surface="openai_chat",
                    usage_dialect="openai_chat.v1",
                    pricing_calculator="openai_chat.v1",
                    outcome="ok",
                    streaming=False,
                    downstream_status=200,
                    upstream_status=200,
                    request_bytes=10,
                    response_bytes=20,
                    prompt_tokens=10,
                    cached_prompt_tokens=0,
                    completion_tokens=20,
                ),
            )

        gateway_a = str(uuid4())
        gateway_b = str(uuid4())
        await event(gateway_a, openai_id, 1)
        await event(gateway_a, azure_id, 2)
        await event(gateway_b, openai_id, 3)

    from_ = "2026-02-01T00:00:00Z"
    to = "2026-02-02T00:00:00Z"

    all_response = await api_client.get(
        f"/api/v1/usage/metrics?from={from_}&to={to}", headers=admin_headers
    )
    assert all_response.status_code == 200
    assert all_response.json()["summary"]["requests"] == 3

    by_gateway = await api_client.get(
        f"/api/v1/usage/metrics?from={from_}&to={to}&gateway_id={gateway_a}",
        headers=admin_headers,
    )
    assert by_gateway.status_code == 200
    assert by_gateway.json()["summary"]["requests"] == 2

    by_provider = await api_client.get(
        f"/api/v1/usage/metrics?from={from_}&to={to}&provider_id={openai_id}",
        headers=admin_headers,
    )
    assert by_provider.status_code == 200
    assert by_provider.json()["summary"]["requests"] == 2

    by_type = await api_client.get(
        f"/api/v1/usage/metrics?from={from_}&to={to}&provider_type=azure_openai",
        headers=admin_headers,
    )
    assert by_type.status_code == 200
    assert by_type.json()["summary"]["requests"] == 1
