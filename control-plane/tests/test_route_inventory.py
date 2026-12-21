from collections.abc import Iterable
from typing import Any

from fastapi import FastAPI

from kosmoy_control_plane.main import create_app

EXPECTED_ROUTES = {
    ("GET", "/openapi.json"),
    ("GET", "/docs"),
    ("GET", "/docs/oauth2-redirect"),
    ("GET", "/redoc"),
    ("POST", "/api/v1/auth/login"),
    ("POST", "/api/v1/auth/refresh"),
    ("POST", "/api/v1/auth/logout"),
    ("POST", "/api/v1/auth/change-password"),
    ("GET", "/api/v1/users"),
    ("POST", "/api/v1/users"),
    ("GET", "/api/v1/users/{user_id}"),
    ("PATCH", "/api/v1/users/{user_id}"),
    ("DELETE", "/api/v1/users/{user_id}"),
    ("PUT", "/api/v1/users/{user_id}/password"),
    ("GET", "/api/v1/groups"),
    ("POST", "/api/v1/groups"),
    ("GET", "/api/v1/groups/{group_id}"),
    ("PATCH", "/api/v1/groups/{group_id}"),
    ("DELETE", "/api/v1/groups/{group_id}"),
    ("PUT", "/api/v1/groups/{group_id}/users/{user_id}"),
    ("DELETE", "/api/v1/groups/{group_id}/users/{user_id}"),
    ("GET", "/api/v1/permissions"),
    ("GET", "/api/v1/roles"),
    ("POST", "/api/v1/roles"),
    ("GET", "/api/v1/roles/{role_id}"),
    ("PATCH", "/api/v1/roles/{role_id}"),
    ("DELETE", "/api/v1/roles/{role_id}"),
    ("PUT", "/api/v1/roles/{role_id}/permissions"),
    ("PUT", "/api/v1/roles/{role_id}/assignments"),
    ("DELETE", "/api/v1/roles/{role_id}/assignments"),
    ("GET", "/api/v1/providers"),
    ("POST", "/api/v1/providers"),
    ("GET", "/api/v1/providers/{provider_id}"),
    ("PATCH", "/api/v1/providers/{provider_id}"),
    ("DELETE", "/api/v1/providers/{provider_id}"),
    ("GET", "/api/v1/models"),
    ("POST", "/api/v1/models"),
    ("GET", "/api/v1/models/{model_id}"),
    ("PATCH", "/api/v1/models/{model_id}"),
    ("DELETE", "/api/v1/models/{model_id}"),
    ("POST", "/api/v1/models/{model_id}/remotes"),
    ("PATCH", "/api/v1/models/{model_id}/remotes/{remote_id}"),
    ("DELETE", "/api/v1/models/{model_id}/remotes/{remote_id}"),
    ("GET", "/api/v1/model-remotes/{remote_id}/pricing-policies"),
    ("POST", "/api/v1/model-remotes/{remote_id}/pricing-policies"),
    ("GET", "/api/v1/mcp-servers"),
    ("POST", "/api/v1/mcp-servers"),
    ("GET", "/api/v1/mcp-servers/{mcp_id}"),
    ("PATCH", "/api/v1/mcp-servers/{mcp_id}"),
    ("DELETE", "/api/v1/mcp-servers/{mcp_id}"),
    ("GET", "/api/v1/virtual-gateways"),
    ("POST", "/api/v1/virtual-gateways"),
    ("GET", "/api/v1/virtual-gateways/{gateway_id}"),
    ("PATCH", "/api/v1/virtual-gateways/{gateway_id}"),
    ("DELETE", "/api/v1/virtual-gateways/{gateway_id}"),
    ("POST", "/api/v1/virtual-gateways/{gateway_id}/credentials"),
    ("DELETE", "/api/v1/virtual-gateways/{gateway_id}/credentials/{credential_id}"),
    ("GET", "/api/v1/runtime"),
    ("POST", "/api/v1/runtime/reload"),
    ("GET", "/api/v1/usage/events"),
    ("GET", "/api/v1/usage/events/{event_id}"),
    ("GET", "/api/v1/usage/metrics"),
    ("GET", "/health/live"),
    ("GET", "/health/ready"),
    ("GET", "/internal/v1/runtime-snapshot"),
    ("GET", "/internal/v1/runtime-events"),
    ("POST", "/internal/v1/usage-events"),
}


def iter_routes(routes: Iterable[Any]) -> Iterable[Any]:
    for route in routes:
        nested_router = getattr(route, "original_router", None)
        if nested_router is not None:
            yield from iter_routes(nested_router.routes)
        else:
            yield route


def route_inventory(app: FastAPI) -> set[tuple[str, str]]:
    inventory: set[tuple[str, str]] = set()
    for route in iter_routes(app.routes):
        path = getattr(route, "path", None)
        for method in getattr(route, "methods", set()):
            if path is not None and method not in {"HEAD", "OPTIONS"}:
                inventory.add((method, path))
    return inventory


def test_route_inventory_including_internal_routes() -> None:
    assert route_inventory(create_app()) == EXPECTED_ROUTES


def test_existing_operation_ids_remain_stable() -> None:
    schema = create_app().openapi()
    operations = {
        operation["operationId"]
        for path in schema["paths"].values()
        for method, operation in path.items()
        if method in {"get", "post", "put", "patch", "delete"}
    }
    assert {
        "users_list_api_v1_users_get",
        "roles_permissions_api_v1_roles__role_id__permissions_put",
        "providers_patch_api_v1_providers__provider_id__patch",
        "model_remotes_create",
        "model_remotes_patch",
        "model_remotes_delete",
        "mcps_patch_api_v1_mcp_servers__mcp_id__patch",
        "gateways_patch_api_v1_virtual_gateways__gateway_id__patch",
        "runtime_reload_api_v1_runtime_reload_post",
        "usage_metrics_api_v1_usage_metrics_get",
    } <= operations

    components = schema["components"]["schemas"]
    assert components["McpRead"]["properties"]["credential"] == {
        "$ref": "#/components/schemas/McpCredentialRead"
    }
    assert "required" not in components["GatewayPatch"]
