import httpx
import pytest


@pytest.mark.asyncio
async def test_role_assignments_grant_and_revoke_through_groups(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    c, h = api_client, admin_headers
    role = await c.post(
        "/api/v1/roles", headers=h, json={"name": "providers", "permissions": ["providers.manage"]}
    )
    user = await c.post(
        "/api/v1/users", headers=h, json={"username": "operator", "password": "operator-password"}
    )
    group = await c.post("/api/v1/groups", headers=h, json={"name": "operators"})
    member = f"/api/v1/groups/{group.json()['id']}/users/{user.json()['id']}"
    assert (await c.put(member, headers=h)).status_code == 204
    login = await c.post(
        "/api/v1/auth/login", json={"username": "operator", "password": "operator-password"}
    )
    operator = {"Authorization": f"Bearer {login.json()['access_token']}"}
    path = f"/api/v1/roles/{role.json()['id']}/assignments"
    subject = {"subject_type": "group", "subject_id": group.json()["id"]}

    assert (await c.get("/api/v1/providers", headers=operator)).status_code == 403
    scoped = {**subject, "scope_type": "virtual_gateway"}
    assert (await c.put(path, headers=h, json=scoped)).status_code == 422
    assert (await c.put(path, headers=h, json=subject)).status_code == 204
    assert (await c.get("/api/v1/providers", headers=operator)).status_code == 200
    response = await c.request("DELETE", path, headers=h, json=subject)
    assert response.status_code == 204
    assert (await c.get("/api/v1/providers", headers=operator)).status_code == 403
