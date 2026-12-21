"""Holding users.manage or roles.manage must not be a path to more access."""

from typing import Any

import httpx
import pytest
import pytest_asyncio

ADMIN_PASSWORD = "test-administrator-password"


def fill(value: Any, ids: dict[str, str]) -> Any:
    """Replace ``{name}`` placeholders in every string of a request body."""
    if isinstance(value, str):
        return value.format(**ids)
    if isinstance(value, list):
        return [fill(item, ids) for item in value]
    if isinstance(value, dict):
        return {key: fill(item, ids) for key, item in value.items()}
    return value


class Actors:
    def __init__(self, client: httpx.AsyncClient, admin: dict[str, str]) -> None:
        self.client = client
        self.ids: dict[str, str] = {}
        self.headers: dict[str, dict[str, str]] = {"administrator": admin}

    async def ok(
        self, method: str, path: str, status: int, body: Any = None, actor: str = "administrator"
    ) -> Any:
        response = await self.client.request(
            method, fill(path, self.ids), headers=self.headers[actor], json=fill(body, self.ids)
        )
        assert response.status_code == status, (actor, method, path, response.text)
        return response.json() if response.content else None

    async def role(self, name: str, permissions: list[str], actor: str = "administrator") -> str:
        body = {"name": name, "permissions": permissions}
        self.ids[name] = str((await self.ok("POST", "/api/v1/roles", 201, body, actor))["id"])
        return self.ids[name]

    async def group(self, name: str, actor: str = "administrator") -> str:
        body = {"name": name}
        self.ids[name] = str((await self.ok("POST", "/api/v1/groups", 201, body, actor))["id"])
        return self.ids[name]

    async def user(self, name: str, role_ids: list[str], actor: str = "administrator") -> str:
        password = f"{name}-password-1"
        body = {"username": name, "password": password, "role_ids": role_ids}
        self.ids[name] = str((await self.ok("POST", "/api/v1/users", 201, body, actor))["id"])
        login = await self.ok(
            "POST", "/api/v1/auth/login", 200, {"username": name, "password": password}
        )
        self.headers[name] = {"Authorization": f"Bearer {login['access_token']}"}
        return self.ids[name]


@pytest_asyncio.fixture
async def actors(api_client: httpx.AsyncClient, admin_headers: dict[str, str]) -> Actors:
    world = Actors(api_client, admin_headers)
    roles = (await world.ok("GET", "/api/v1/roles", 200))["data"]
    world.ids["admin_role"] = next(str(r["id"]) for r in roles if r["name"] == "Administrator")
    users = (await world.ok("GET", "/api/v1/users", 200))["data"]
    world.ids["admin"] = next(str(u["id"]) for u in users if u["username"] == "administrator")
    await world.user("helpdesk", [await world.role("user_admins", ["users.manage"])])
    await world.user("roles_admin", [await world.role("role_admins", ["roles.manage"])])
    await world.user("member", [])
    await world.group("plain_group")
    await world.group("admin_group")
    assignment = {"subject_type": "group", "subject_id": "{admin_group}"}
    await world.ok("PUT", "/api/v1/roles/{admin_role}/assignments", 204, assignment)
    await world.ok("PUT", "/api/v1/groups/{admin_group}/users/{member}", 204)
    return world


ESCALATIONS = [
    # users.manage: grant itself or others roles beyond its own, or act on
    # users who hold more than it does.
    ("helpdesk", "PATCH", "/api/v1/users/{helpdesk}", {"role_ids": ["{admin_role}"]}),
    (
        "helpdesk",
        "POST",
        "/api/v1/users",
        {"username": "shadow", "password": "shadow-password-1", "role_ids": ["{admin_role}"]},
    ),
    ("helpdesk", "PUT", "/api/v1/users/{admin}/password", {"password": "taken-over-1"}),
    ("helpdesk", "PATCH", "/api/v1/users/{admin}", {"display_name": "x"}),
    ("helpdesk", "PATCH", "/api/v1/users/{admin}", {"active": False}),
    ("helpdesk", "PATCH", "/api/v1/users/{member}", {"role_ids": []}),
    ("helpdesk", "DELETE", "/api/v1/users/{admin}", None),
    # roles.manage: grant permissions beyond its own, or take away access it
    # does not hold.
    (
        "roles_admin",
        "PUT",
        "/api/v1/roles/{role_admins}/permissions",
        ["roles.manage", "providers.manage"],
    ),
    ("roles_admin", "POST", "/api/v1/roles", {"name": "wide", "permissions": ["users.manage"]}),
    ("roles_admin", "PUT", "/api/v1/groups/{admin_group}/users/{roles_admin}", None),
    (
        "roles_admin",
        "PUT",
        "/api/v1/roles/{admin_role}/assignments",
        {"subject_type": "user", "subject_id": "{roles_admin}"},
    ),
    (
        "roles_admin",
        "PUT",
        "/api/v1/roles/{admin_role}/assignments",
        {"subject_type": "group", "subject_id": "{plain_group}"},
    ),
    ("roles_admin", "PUT", "/api/v1/roles/{admin_role}/permissions", ["roles.manage"]),
    ("roles_admin", "DELETE", "/api/v1/roles/{admin_role}", None),
    (
        "roles_admin",
        "DELETE",
        "/api/v1/roles/{admin_role}/assignments",
        {"subject_type": "user", "subject_id": "{admin}"},
    ),
    ("roles_admin", "DELETE", "/api/v1/groups/{admin_group}/users/{member}", None),
    ("roles_admin", "DELETE", "/api/v1/groups/{admin_group}", None),
]


@pytest.mark.asyncio
@pytest.mark.parametrize(("actor", "method", "path", "body"), ESCALATIONS)
async def test_managers_cannot_reach_permissions_they_do_not_hold(
    actors: Actors, actor: str, method: str, path: str, body: Any
) -> None:
    await actors.ok(method, path, 403, body, actor)

    await actors.ok("GET", "/api/v1/providers", 403, actor=actor)
    await actors.ok("GET", "/api/v1/providers", 200, actor="member")
    credentials = {"username": "administrator", "password": ADMIN_PASSWORD}
    await actors.ok("POST", "/api/v1/auth/login", 200, credentials)
    await actors.ok("GET", "/api/v1/providers", 200)


@pytest.mark.asyncio
async def test_managers_act_freely_within_their_own_permissions(actors: Actors) -> None:
    peers = await actors.role("peers", ["users.manage", "roles.manage"])
    await actors.user("manager", [peers])
    colleague = await actors.user("colleague", [peers], actor="manager")
    path = f"/api/v1/users/{colleague}"

    await actors.ok("PUT", f"{path}/password", 204, {"password": "reset-password"}, "manager")
    await actors.ok("PATCH", path, 200, {"role_ids": ["{peers}"], "display_name": "c"}, "manager")
    limited = await actors.role("limited", ["roles.manage"], actor="manager")
    await actors.ok("PUT", f"/api/v1/roles/{limited}/permissions", 200, ["users.manage"], "manager")
    team = await actors.group("team", actor="manager")
    assignment = {"subject_type": "group", "subject_id": team}
    await actors.ok("PUT", f"/api/v1/roles/{limited}/assignments", 204, assignment, "manager")
    await actors.ok("PUT", f"/api/v1/groups/{team}/users/{colleague}", 204, actor="manager")
    await actors.ok("DELETE", f"/api/v1/groups/{team}/users/{colleague}", 204, actor="manager")
    await actors.ok("DELETE", path, 204, actor="manager")
    await actors.ok("DELETE", f"/api/v1/groups/{team}", 204, actor="manager")
    await actors.ok("DELETE", f"/api/v1/roles/{limited}", 204, actor="manager")


@pytest.mark.asyncio
async def test_administrator_keeps_full_control(actors: Actors) -> None:
    promoted = await actors.user("promoted", [])

    await actors.ok("PATCH", f"/api/v1/users/{promoted}", 200, {"role_ids": ["{admin_role}"]})
    await actors.ok("GET", "/api/v1/providers", 200, actor="promoted")
    await actors.ok("PUT", "/api/v1/users/{helpdesk}/password", 204, {"password": "new-password-1"})
    await actors.ok("PUT", "/api/v1/groups/{admin_group}/users/{helpdesk}", 204)
    await actors.ok("GET", "/api/v1/providers", 200, actor="helpdesk")
    await actors.ok("PUT", "/api/v1/roles/{role_admins}/permissions", 200, ["usage.read"])
    await actors.ok("DELETE", "/api/v1/users/{roles_admin}", 204)


@pytest.mark.asyncio
async def test_the_last_user_with_every_permission_keeps_it(actors: Actors) -> None:
    everything = sorted(await actors.ok("GET", "/api/v1/permissions", 200))
    # The member holds every permission too, through admin_group: take that away
    # so the administrator is the last full holder.
    await actors.ok("DELETE", "/api/v1/groups/{admin_group}/users/{member}", 204)
    unassign = {"subject_type": "user", "subject_id": "{admin}"}

    for method, path, body in (
        ("DELETE", "/api/v1/users/{admin}", None),
        ("PATCH", "/api/v1/users/{admin}", {"active": False}),
        ("PATCH", "/api/v1/users/{admin}", {"role_ids": []}),
        ("PUT", "/api/v1/roles/{admin_role}/permissions", everything[1:]),
        ("DELETE", "/api/v1/roles/{admin_role}", None),
        ("DELETE", "/api/v1/roles/{admin_role}/assignments", unassign),
    ):
        await actors.ok(method, path, 409, body)

    await actors.ok("PUT", "/api/v1/groups/{admin_group}/users/{member}", 204)
    await actors.ok("DELETE", "/api/v1/users/{admin}", 204)
    await actors.ok("GET", "/api/v1/providers", 200, actor="member")
