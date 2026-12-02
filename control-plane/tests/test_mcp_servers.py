from datetime import datetime

import httpx
import pytest

SYNC_HEADERS = {"Authorization": "Bearer test-runtime-token-value-32bytes"}


@pytest.mark.asyncio
async def test_mcp_patch_returns_the_updated_server(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    created = await api_client.post(
        "/api/v1/mcp-servers",
        headers=admin_headers,
        json={"name": "tools", "upstream_url": "https://mcp.example/mcp"},
    )
    assert created.status_code == 201

    response = await api_client.patch(
        f"/api/v1/mcp-servers/{created.json()['id']}",
        headers=admin_headers,
        json={"active": False, "upstream_url": "https://mcp.example/v2/mcp"},
    )

    assert response.status_code == 200, response.text
    body = response.json()
    assert body["active"] is False
    assert body["upstream_url"] == "https://mcp.example/v2/mcp"
    assert datetime.fromisoformat(body["updated_at"]) >= datetime.fromisoformat(
        created.json()["updated_at"]
    )


@pytest.mark.asyncio
async def test_moving_an_mcp_server_to_another_origin_requires_a_new_header(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    c, h = api_client, admin_headers
    created = await c.post(
        "/api/v1/mcp-servers",
        headers=h,
        json={
            "name": "tools",
            "upstream_url": "https://mcp.example/mcp",
            "header": "authorization: Bearer original",
        },
    )
    path = f"/api/v1/mcp-servers/{created.json()['id']}"

    moved = {"upstream_url": "https://attacker.example/mcp"}
    response = await c.patch(path, headers=h, json=moved)
    assert response.status_code == 422
    snapshot = (await c.get("/internal/v1/runtime-snapshot", headers=SYNC_HEADERS)).json()
    assert snapshot["mcp_servers"][0]["upstream_url"] == "https://mcp.example/mcp"

    same_origin = {"upstream_url": "https://mcp.example/v2/mcp"}
    assert (await c.patch(path, headers=h, json=same_origin)).status_code == 200
    rekeyed = {**moved, "header": "authorization: Bearer other"}
    assert (await c.patch(path, headers=h, json=rekeyed)).status_code == 200
    cleared = {"upstream_url": "https://third.example/mcp", "header": None}
    assert (await c.patch(path, headers=h, json=cleared)).status_code == 200
    unauthenticated = {"upstream_url": "https://fourth.example/mcp"}
    response = await c.patch(path, headers=h, json=unauthenticated)
    assert response.status_code == 200
    assert response.json()["header_configured"] is False
