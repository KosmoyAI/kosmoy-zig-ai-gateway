from datetime import UTC, datetime
from uuid import UUID, uuid4

import httpx
import pytest
from sqlalchemy import insert

from kosmoy_control_plane.db.models.configuration import GatewayCredential
from kosmoy_control_plane.db.session import Database


@pytest.mark.asyncio
async def test_gateway_reads_list_only_active_credentials(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str], clean_database: Database
) -> None:
    c, h = api_client, admin_headers
    gateway = await c.post("/api/v1/virtual-gateways", headers=h, json={"name": "g"})
    assert gateway.status_code == 201
    gateway_id = gateway.json()["id"]
    async with clean_database.sessions.begin() as session:
        await session.execute(
            insert(GatewayCredential),
            [
                {
                    "id": uuid4(),
                    "virtual_gateway_id": UUID(gateway_id),
                    "token_subject": str(uuid4()),
                    "label": f"revoked-{index}",
                    "active": False,
                    "revoked_at": datetime.now(UTC),
                }
                for index in range(300)
            ],
        )
    key = await c.post(
        f"/api/v1/virtual-gateways/{gateway_id}/credentials", headers=h, json={"label": "live"}
    )
    assert key.status_code == 201
    revoked = await c.post(
        f"/api/v1/virtual-gateways/{gateway_id}/credentials", headers=h, json={"label": "gone"}
    )
    path = f"/api/v1/virtual-gateways/{gateway_id}/credentials/{revoked.json()['id']}"
    assert (await c.delete(path, headers=h)).status_code == 204

    single = await c.get(f"/api/v1/virtual-gateways/{gateway_id}", headers=h)
    listed = await c.get("/api/v1/virtual-gateways", headers=h)

    assert single.status_code == 200 and listed.status_code == 200
    expected = [{"id": key.json()["id"], "label": "live", "active": True}]
    for credentials in (single.json()["credentials"], listed.json()["data"][0]["credentials"]):
        assert [
            {name: value for name, value in item.items() if name != "created_at"}
            for item in credentials
        ] == expected
