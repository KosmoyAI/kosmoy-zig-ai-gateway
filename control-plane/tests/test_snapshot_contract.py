"""The control plane never publishes a runtime snapshot the gateway rejects.

``gateway_rejection`` mirrors ``decodeAndBuild`` in
``gateway/src/runtime_remote/root.zig`` (strict parse, ``validateSnapshot``,
``buildCatalog``, ``buildGateways``) on top of the per-entry rules in
``kosmoy_control_plane.runtime.gateway_rules``.
"""

from typing import Any
from uuid import UUID, uuid4

import httpx
import pytest
from sqlalchemy import insert

from kosmoy_control_plane.db.models.configuration import (
    McpServer,
    Model,
    ModelRemote,
    ProviderAccount,
    ProviderKind,
    VirtualGateway,
    VirtualGatewayMcp,
    VirtualGatewayModel,
)
from kosmoy_control_plane.db.session import Database
from kosmoy_control_plane.runtime import gateway_rules as rules
from kosmoy_control_plane.security.encryption import SecretBox

SYNC_HEADERS = {"Authorization": "Bearer test-runtime-token-value-32bytes"}
BOX = SecretBox("test-encryption-value-32-bytes!!")
BASE_URL = "https://provider.example/v1"
AZURE = {"resource_name": "resource", "deployment": "deployment", "api_version": "2024-10-21"}
PROTOCOLS = {
    "openai": "openai_chat",
    "openai_compatible": "openai_chat",
    "azure_openai": "openai_chat",
    "anthropic_compatible": "anthropic_messages",
}
OPENAI_DIALECTS = {"openai_chat.v1", "deepseek_chat.v1", "openrouter_chat.v1"}


def _shape(value: object, required: set[str], optional: frozenset[str] = frozenset()) -> None:
    if not isinstance(value, dict):
        raise ValueError("expected an object")
    missing = required - value.keys()
    unknown = value.keys() - required - optional
    if missing or unknown:
        raise ValueError(f"missing {sorted(missing)} unknown {sorted(unknown)}")


def _strings(value: dict[str, Any], *keys: str) -> None:
    if any(not isinstance(value[key], str) for key in keys):
        raise ValueError(f"expected strings for {keys}")


def _telemetry_ok(kind: str, remote: dict[str, Any]) -> bool:
    surface = remote["api_surface"]
    dialect = remote["usage_dialect"]
    calculator = remote["pricing_calculator"]
    if PROTOCOLS[kind] == "openai_chat":
        return (
            kind != "anthropic_compatible"
            and surface == "openai_chat"
            and dialect == calculator
            and dialect in OPENAI_DIALECTS
        )
    return (
        kind == "anthropic_compatible"
        and surface == "anthropic_messages"
        and dialect == calculator == "anthropic_messages.v1"
    )


def _check(snapshot: dict[str, Any]) -> None:  # noqa: C901 - one mirror of one Zig function
    _shape(
        snapshot, {"schema_version", "revision", "providers", "models", "mcp_servers", "gateways"}
    )
    if snapshot["schema_version"] != 3 or not 0 < snapshot["revision"] < 2**63:
        raise ValueError("unsupported schema version or revision")
    for key in ("providers", "models", "mcp_servers", "gateways"):
        if len(snapshot[key]) > rules.MAX_RUNTIME_RESOURCES:
            raise ValueError(f"too many {key}")

    providers: dict[str, str] = {}
    for provider in snapshot["providers"]:
        _shape(provider, {"id", "name", "kind", "config"})
        _strings(provider, "id", "name", "kind")
        if provider["kind"] not in PROTOCOLS or not isinstance(provider["config"], dict):
            raise ValueError("unsupported provider")
        rules.check_provider_config(provider["kind"], provider["config"])
        if provider["id"] in providers:
            raise ValueError("duplicate provider")
        providers[provider["id"]] = provider["kind"]

    model_names: dict[str, str] = {}
    total_remotes = 0
    for model in snapshot["models"]:
        _shape(model, {"id", "name", "remotes"}, frozenset({"evaluator"}))
        _strings(model, "id", "name")
        remotes = model["remotes"]
        if not 1 <= len(remotes) <= rules.MAX_MODEL_REMOTES:
            raise ValueError("model remote count")
        total_remotes += len(remotes)
        if total_remotes > rules.MAX_RUNTIME_RESOURCES * rules.MAX_MODEL_REMOTES:
            raise ValueError("too many remotes")
        evaluator = model.get("evaluator")
        if evaluator is not None:
            _shape(evaluator, {"kind"}, frozenset({"probe_after_seconds"}))
            probe = evaluator.get("probe_after_seconds")
            if evaluator["kind"] == "quota_fallback":
                if not isinstance(probe, int) or not 0 <= probe < 2**32:
                    raise ValueError("quota_fallback requires probe_after_seconds")
            elif evaluator["kind"] not in ("priority", "latency") or probe is not None:
                raise ValueError("invalid evaluator")
        rules.check_model_name(model["name"])
        protocols = set()
        remote_ids = set()
        for remote in remotes:
            _shape(
                remote,
                {
                    "id",
                    "provider_account_id",
                    "upstream_model",
                    "position",
                    "api_surface",
                    "usage_dialect",
                    "pricing_calculator",
                },
            )
            position = remote["position"]
            if (
                not isinstance(position, int)
                or not 0 <= position <= rules.MAX_MODEL_REMOTE_POSITION
            ):
                raise ValueError("invalid remote position")
            if not remote["id"]:
                raise ValueError("empty remote id")
            rules.check_model_name(remote["upstream_model"])
            kind = providers.get(remote["provider_account_id"])
            if kind is None:
                raise ValueError("unknown provider account")
            protocols.add(PROTOCOLS[kind])
            if len(protocols) > 1:
                raise ValueError("mixed model protocols")
            if not _telemetry_ok(kind, remote):
                raise ValueError("invalid telemetry combination")
            if remote["id"] in remote_ids:
                raise ValueError("duplicate remote")
            remote_ids.add(remote["id"])
        if model["name"] in model_names.values() or model["id"] in model_names:
            raise ValueError("duplicate model")
        model_names[model["id"]] = model["name"]

    mcp_names: dict[str, str] = {}
    for mcp in snapshot["mcp_servers"]:
        _shape(mcp, {"id", "name", "upstream_url"}, frozenset({"header"}))
        _strings(mcp, "id", "name", "upstream_url")
        rules.check_mcp_name(mcp["name"])
        rules.check_http_url(mcp["upstream_url"])
        if mcp.get("header"):
            rules.check_header_line(mcp["header"])
        if mcp["name"] in mcp_names.values() or mcp["id"] in mcp_names:
            raise ValueError("duplicate MCP server")
        mcp_names[mcp["id"]] = mcp["name"]

    gateway_ids = set()
    for gateway in snapshot["gateways"]:
        _shape(gateway, {"id", "name", "model_ids", "mcp_server_ids", "credentials"})
        if len(gateway["model_ids"]) > rules.MAX_RUNTIME_RESOURCES:
            raise ValueError("too many gateway models")
        if len(gateway["mcp_server_ids"]) > rules.MAX_RUNTIME_RESOURCES:
            raise ValueError("too many gateway MCP servers")
        if len(gateway["credentials"]) > rules.MAX_GATEWAY_CREDENTIALS:
            raise ValueError("too many gateway credentials")
        rules.check_text(gateway["id"], rules.MAX_GATEWAY_ID_BYTES)
        rules.check_text(gateway["name"], rules.MAX_GATEWAY_NAME_BYTES)
        if any(model_id not in model_names for model_id in gateway["model_ids"]):
            raise ValueError("UnknownGatewayModel")
        if any(mcp_id not in mcp_names for mcp_id in gateway["mcp_server_ids"]):
            raise ValueError("UnknownGatewayMcp")
        if len(set(gateway["model_ids"])) != len(gateway["model_ids"]):
            raise ValueError("duplicate gateway model")
        if len(set(gateway["mcp_server_ids"])) != len(gateway["mcp_server_ids"]):
            raise ValueError("duplicate gateway MCP server")
        subjects = set()
        for credential in gateway["credentials"]:
            _shape(credential, {"id", "token_subject"})
            rules.check_text(credential["token_subject"], rules.MAX_GATEWAY_ID_BYTES)
            rules.check_text(credential["id"], rules.MAX_GATEWAY_NAME_BYTES)
            if credential["token_subject"] in subjects:
                raise ValueError("duplicate gateway credential")
            subjects.add(credential["token_subject"])
        if gateway["id"] in gateway_ids:
            raise ValueError("duplicate virtual gateway")
        gateway_ids.add(gateway["id"])


def gateway_rejection(snapshot: dict[str, Any]) -> str | None:
    """Why the gateway would reject ``snapshot`` as a whole, or None if it compiles."""
    try:
        _check(snapshot)
    except (ValueError, KeyError, TypeError) as error:
        return f"{type(error).__name__}: {error}"
    return None


async def fetch_snapshot(client: httpx.AsyncClient) -> dict[str, Any]:
    response = await client.get("/internal/v1/runtime-snapshot", headers=SYNC_HEADERS)
    assert response.status_code == 200, response.text
    payload: dict[str, Any] = response.json()
    return payload


async def post(
    client: httpx.AsyncClient, headers: dict[str, str], path: str, body: dict[str, Any]
) -> dict[str, Any]:
    response = await client.post(path, headers=headers, json=body)
    assert response.status_code == 201, response.text
    created: dict[str, Any] = response.json()
    return created


def provider_body(name: str, kind: str, active: bool = True) -> dict[str, Any]:
    endpoint = AZURE if kind == "azure_openai" else {"base_url": BASE_URL}
    return {"name": name, "kind": kind, "active": active, "config": {"api_key": "k", **endpoint}}


def remote_body(provider_id: str, position: int = 0, anthropic: bool = False) -> dict[str, Any]:
    dialect = "anthropic_messages.v1" if anthropic else "openai_chat.v1"
    return {
        "provider_account_id": provider_id,
        "upstream_model": f"upstream-{position}",
        "position": position,
        "api_surface": "anthropic_messages" if anthropic else "openai_chat",
        "usage_dialect": dialect,
        "pricing_calculator": dialect,
    }


@pytest.mark.asyncio
async def test_api_built_snapshot_passes_the_gateway_contract(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    c, h = api_client, admin_headers
    openai = await post(c, h, "/api/v1/providers", provider_body("openai", "openai"))
    azure = await post(c, h, "/api/v1/providers", provider_body("azure", "azure_openai"))
    anthropic = await post(
        c, h, "/api/v1/providers", provider_body("anthropic", "anthropic_compatible")
    )
    await post(c, h, "/api/v1/providers", provider_body("compatible", "openai_compatible"))
    await post(c, h, "/api/v1/providers", provider_body("idle", "openai", active=False))
    routed = await post(
        c,
        h,
        "/api/v1/models",
        {
            "name": "routed",
            "evaluator": {"kind": "quota_fallback"},
            "remotes": [remote_body(openai["id"], 0), remote_body(azure["id"], 1)],
        },
    )
    messages_model = await post(
        c,
        h,
        "/api/v1/models",
        {"name": "messages", "remotes": [remote_body(anthropic["id"], anthropic=True)]},
    )
    retired = await post(
        c, h, "/api/v1/models", {"name": "retired", "remotes": [remote_body(openai["id"])]}
    )
    tools = await post(
        c,
        h,
        "/api/v1/mcp-servers",
        {
            "name": "tools",
            "upstream_url": "https://mcp.example/mcp",
            "header": "authorization: Bearer k",
        },
    )
    idle_tools = await post(
        c,
        h,
        "/api/v1/mcp-servers",
        {"name": "idle-tools", "upstream_url": "http://127.0.0.1:9000/mcp", "active": False},
    )
    gateway = await post(
        c,
        h,
        "/api/v1/virtual-gateways",
        {
            "name": "primary",
            "model_ids": [routed["id"], messages_model["id"], retired["id"]],
            "mcp_server_ids": [tools["id"], idle_tools["id"]],
        },
    )
    await post(c, h, f"/api/v1/virtual-gateways/{gateway['id']}/credentials", {"label": "key"})
    assert (await c.delete(f"/api/v1/models/{retired['id']}", headers=h)).status_code == 204

    snapshot = await fetch_snapshot(c)

    assert gateway_rejection(snapshot) is None
    assert [len(snapshot[key]) for key in ("providers", "models", "mcp_servers")] == [4, 2, 1]
    [runtime_gateway] = snapshot["gateways"]
    assert set(runtime_gateway["model_ids"]) == {routed["id"], messages_model["id"]}
    assert runtime_gateway["mcp_server_ids"] == [tools["id"]]
    assert len(runtime_gateway["credentials"]) == 1


@pytest.mark.asyncio
async def test_snapshot_omits_links_to_inactive_models_and_mcp_servers(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    c, h = api_client, admin_headers
    provider = await post(c, h, "/api/v1/providers", provider_body("p", "openai"))
    model = await post(
        c, h, "/api/v1/models", {"name": "m", "remotes": [remote_body(provider["id"])]}
    )
    mcp = await post(
        c,
        h,
        "/api/v1/mcp-servers",
        {"name": "mcp", "upstream_url": "https://mcp.example/mcp", "active": False},
    )
    await post(
        c,
        h,
        "/api/v1/virtual-gateways",
        {"name": "g", "model_ids": [model["id"]], "mcp_server_ids": [mcp["id"]]},
    )
    assert (await c.delete(f"/api/v1/models/{model['id']}", headers=h)).status_code == 204

    snapshot = await fetch_snapshot(c)

    assert snapshot["models"] == [] and snapshot["mcp_servers"] == []
    assert snapshot["gateways"][0]["model_ids"] == []
    assert snapshot["gateways"][0]["mcp_server_ids"] == []
    assert gateway_rejection(snapshot) is None


@pytest.mark.asyncio
async def test_snapshot_omits_stored_rows_the_gateway_would_reject(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str], clean_database: Database
) -> None:
    c, h = api_client, admin_headers
    good_provider = await post(c, h, "/api/v1/providers", provider_body("good", "openai"))
    good_model = await post(
        c, h, "/api/v1/models", {"name": "good", "remotes": [remote_body(good_provider["id"])]}
    )
    bad_provider_id, bad_model_id, idle_model_id, bad_mcp_id, bad_gateway_id, gateway_id = (
        uuid4() for _ in range(6)
    )
    async with clean_database.sessions.begin() as session:
        # Rows as an older control plane or a race between writers left them: no
        # base_url, an active model without an active remote, a header value
        # without a name, a gateway name with a control character.
        session.add(
            ProviderAccount(
                id=bad_provider_id,
                name="no-base-url",
                kind=ProviderKind.OPENAI,
                encrypted_config=BOX.encrypt_json({"api_key": "k"}),
            )
        )
        session.add(Model(id=bad_model_id, name="on-bad-provider"))
        session.add(Model(id=idle_model_id, name="no-active-remote"))
        session.add(
            McpServer(
                id=bad_mcp_id,
                name="bad-header",
                upstream_url="https://m.example/",
                encrypted_header=BOX.encrypt_json({"header": "Bearer k"}),
            )
        )
        session.add(VirtualGateway(id=bad_gateway_id, name="bad\x01name"))
        session.add(VirtualGateway(id=gateway_id, name="linked"))
        await session.flush()
        session.add(
            ModelRemote(
                model_id=bad_model_id,
                provider_account_id=bad_provider_id,
                upstream_model="upstream",
                position=0,
                api_surface="openai_chat",
                usage_dialect="openai_chat.v1",
                pricing_calculator="openai_chat.v1",
            )
        )
        session.add(
            ModelRemote(
                model_id=idle_model_id,
                provider_account_id=UUID(good_provider["id"]),
                upstream_model="upstream",
                position=0,
                active=False,
                api_surface="openai_chat",
                usage_dialect="openai_chat.v1",
                pricing_calculator="openai_chat.v1",
            )
        )
        session.add_all(
            [
                VirtualGatewayModel(virtual_gateway_id=gateway_id, model_id=bad_model_id),
                VirtualGatewayModel(virtual_gateway_id=gateway_id, model_id=idle_model_id),
                VirtualGatewayModel(virtual_gateway_id=gateway_id, model_id=UUID(good_model["id"])),
                VirtualGatewayMcp(virtual_gateway_id=gateway_id, mcp_server_id=bad_mcp_id),
            ]
        )

    snapshot = await fetch_snapshot(c)

    assert gateway_rejection(snapshot) is None
    assert [provider["id"] for provider in snapshot["providers"]] == [good_provider["id"]]
    assert [model["id"] for model in snapshot["models"]] == [good_model["id"]]
    assert snapshot["mcp_servers"] == []
    [gateway] = snapshot["gateways"]
    assert gateway["id"] == str(gateway_id)
    assert gateway["model_ids"] == [good_model["id"]] and gateway["mcp_server_ids"] == []


async def fill(database: Database, entity: type[Any], rows: list[dict[str, Any]]) -> None:
    async with database.sessions.begin() as session:
        await session.execute(insert(entity), rows)


@pytest.mark.asyncio
async def test_snapshot_keeps_the_first_4096_active_rows(
    api_client: httpx.AsyncClient, clean_database: Database
) -> None:
    await fill(
        clean_database,
        McpServer,
        [
            {"id": uuid4(), "name": f"mcp-{index}", "upstream_url": "https://m.example/mcp"}
            for index in range(rules.MAX_RUNTIME_RESOURCES + 1)
        ],
    )

    snapshot = await fetch_snapshot(api_client)

    assert len(snapshot["mcp_servers"]) == rules.MAX_RUNTIME_RESOURCES
    assert gateway_rejection(snapshot) is None


@pytest.mark.asyncio
async def test_writes_refuse_active_resources_beyond_the_snapshot_bound(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str], clean_database: Database
) -> None:
    c, h = api_client, admin_headers
    bound = rules.MAX_RUNTIME_RESOURCES
    config = BOX.encrypt_json({"api_key": "k", "base_url": BASE_URL})
    provider_ids = [uuid4() for _ in range(bound)]
    await fill(
        clean_database,
        ProviderAccount,
        [
            {"id": pid, "name": f"p-{pid}", "kind": ProviderKind.OPENAI, "encrypted_config": config}
            for pid in provider_ids
        ],
    )
    await fill(clean_database, Model, [{"id": uuid4(), "name": f"m-{i}"} for i in range(bound)])
    await fill(
        clean_database,
        McpServer,
        [{"id": uuid4(), "name": f"s-{i}", "upstream_url": BASE_URL} for i in range(bound)],
    )
    await fill(
        clean_database, VirtualGateway, [{"id": uuid4(), "name": f"g-{i}"} for i in range(bound)]
    )
    remote = remote_body(str(provider_ids[0]))
    creates = {
        "/api/v1/providers": provider_body("extra", "openai"),
        "/api/v1/models": {"name": "extra", "remotes": [remote]},
        "/api/v1/mcp-servers": {"name": "extra", "upstream_url": BASE_URL},
        "/api/v1/virtual-gateways": {"name": "extra"},
    }

    for path, body in creates.items():
        response = await c.post(path, headers=h, json=body)
        assert response.status_code == 409, (path, response.text)
        assert f"at most {bound} active" in response.json()["detail"]

    for path, body in creates.items():
        created = await post(c, h, path, {**body, "active": False})
        response = await c.patch(f"{path}/{created['id']}", headers=h, json={"active": True})
        assert response.status_code == 409, (path, response.text)


SECRET = "sk-DO-NOT-ECHO"
REJECTED_WRITES: list[tuple[str, dict[str, Any]]] = (
    [
        ("/api/v1/providers", {"name": "p", "kind": kind, "config": {"api_key": SECRET}})
        for kind in ("openai", "openai_compatible", "anthropic_compatible")
    ]
    + [
        ("/api/v1/providers", {"name": "p", "kind": "openai", "config": config})
        for config in (
            {"api_key": SECRET, "base_url": BASE_URL, "deployment": "d"},
            {"api_key": f"{SECRET}\n", "base_url": BASE_URL},
            {"api_key": f"{SECRET}\x00", "base_url": BASE_URL},
            {"api_key": f"{SECRET}\x7f", "base_url": BASE_URL},
            {"api_key": SECRET, "base_url": "https://user:pass@provider.example/v1"},
            {"api_key": SECRET, "base_url": "https://provider.example/v1?version=1"},
            {"api_key": SECRET, "base_url": "https://provider.example/v1?"},
            {"api_key": SECRET, "base_url": "https://provider.example/v1#fragment"},
            {"api_key": SECRET, "base_url": "https://provider.example/%01"},
            {"api_key": SECRET, "base_url": "https://provider.example/%zz"},
        )
    ]
    + [
        ("/api/v1/providers", {"name": "p", "kind": "azure_openai", "config": config})
        for config in (
            *({"api_key": SECRET, **{k: v for k, v in AZURE.items() if k != key}} for key in AZURE),
            {"api_key": SECRET, **AZURE, "base_url": BASE_URL},
            {"api_key": SECRET, **AZURE, "resource_name": "-resource"},
            {"api_key": SECRET, **AZURE, "resource_name": "re_source"},
            {"api_key": SECRET, **AZURE, "deployment": ".."},
            {"api_key": SECRET, **AZURE, "deployment": "a%2Fb"},
            {"api_key": SECRET, **AZURE, "api_version": "2024-10-21&x=1"},
        )
    ]
    + [
        ("/api/v1/mcp-servers", {"name": name, "upstream_url": BASE_URL})
        for name in ("a/b", "a?b", "a#b", "a\x01b", "é" * 129)
    ]
    + [
        ("/api/v1/mcp-servers", {"name": "mcp", "upstream_url": url})
        for url in (
            "https://mcp.example/mcp?x=1",
            "https://user@mcp.example/mcp",
            "https://mcp.example/mcp#f",
        )
    ]
    + [
        ("/api/v1/mcp-servers", {"name": "mcp", "upstream_url": BASE_URL, "header": header})
        for header in (
            SECRET,
            f"authorization: {SECRET}\r\nx-injected: 1",
            f": {SECRET}",
            f"author ization: {SECRET}",
        )
    ]
    + [("/api/v1/virtual-gateways", {"name": name}) for name in ("bad\x01name", "é" * 129)]
    + [
        ("/api/v1/models", {"name": name, "remotes": [remote_body(str(uuid4()))]})
        for name in ("é" * 513, "a\x00b")
    ]
    + [
        (
            "/api/v1/models",
            {"name": "m", "remotes": [{**remote_body(str(uuid4())), "upstream_model": "é" * 513}]},
        )
    ]
)


@pytest.mark.asyncio
@pytest.mark.parametrize(("path", "body"), REJECTED_WRITES)
async def test_writes_reject_values_the_gateway_rejects(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str], path: str, body: dict[str, Any]
) -> None:
    response = await api_client.post(path, headers=admin_headers, json=body)

    assert response.status_code == 422, response.text
    assert SECRET not in response.text
    assert (await fetch_snapshot(api_client))["revision"] == 1


@pytest.mark.asyncio
async def test_provider_patch_checks_the_merged_config(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    c, h = api_client, admin_headers
    provider = await post(c, h, "/api/v1/providers", provider_body("p", "openai"))
    path = f"/api/v1/providers/{provider['id']}"

    for patch in (
        {"config": {"api_key": None}},
        {"config": {"base_url": None}},
        {"config": {"base_url": "https://provider.example/v1?x=1"}},
        {"config": {"deployment": "d"}},
        {"kind": "azure_openai"},
        {"kind": "azure_openai", "config": {"resource_name": "r"}},
        # A complete Azure config still moves the key to another origin.
        {"kind": "azure_openai", "config": AZURE},
    ):
        response = await c.patch(path, headers=h, json=patch)
        assert response.status_code == 422, (patch, response.text)

    response = await c.patch(
        path, headers=h, json={"kind": "azure_openai", "config": {"api_key": "k-azure", **AZURE}}
    )
    assert response.status_code == 200, response.text
    [runtime_provider] = (await fetch_snapshot(c))["providers"]
    assert runtime_provider["config"] == {"api_key": "k-azure", **AZURE}

    response = await c.patch(
        path,
        headers=h,
        json={"kind": "openai", "config": {"api_key": "k-openai", "base_url": BASE_URL}},
    )
    assert response.status_code == 200, response.text
    snapshot = await fetch_snapshot(c)
    assert snapshot["providers"][0]["config"] == {"api_key": "k-openai", "base_url": BASE_URL}
    assert gateway_rejection(snapshot) is None


@pytest.mark.asyncio
async def test_provider_kind_change_keeps_every_remote_supported(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    c, h = api_client, admin_headers
    provider = await post(c, h, "/api/v1/providers", provider_body("p", "openai"))
    await post(
        c,
        h,
        "/api/v1/models",
        {"name": "idle", "active": False, "remotes": [remote_body(provider["id"])]},
    )

    response = await c.patch(
        f"/api/v1/providers/{provider['id']}",
        headers=h,
        json={"kind": "anthropic_compatible"},
    )

    assert response.status_code == 422
    assert "does not support the API surface" in response.json()["detail"]


@pytest.mark.asyncio
async def test_mirror_reports_what_the_gateway_rejects(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    c, h = api_client, admin_headers
    provider = await post(c, h, "/api/v1/providers", provider_body("p", "openai"))
    model = await post(
        c, h, "/api/v1/models", {"name": "m", "remotes": [remote_body(provider["id"])]}
    )
    await post(c, h, "/api/v1/virtual-gateways", {"name": "g", "model_ids": [model["id"]]})
    snapshot = await fetch_snapshot(c)
    assert gateway_rejection(snapshot) is None

    dangling = {**snapshot, "models": []}
    no_base_url = {
        **snapshot,
        "providers": [{**snapshot["providers"][0], "config": {"api_key": "k"}}],
    }
    unknown_field = {**snapshot, "unknown": True}
    bad_header = {
        **snapshot,
        "mcp_servers": [{"id": "s", "name": "s", "upstream_url": BASE_URL, "header": "k"}],
    }

    assert "UnknownGatewayModel" in (gateway_rejection(dangling) or "")
    assert "require base_url" in (gateway_rejection(no_base_url) or "")
    assert gateway_rejection(unknown_field) is not None
    assert gateway_rejection(bad_header) is not None


@pytest.mark.parametrize(
    ("value", "accepted"),
    [
        ("https://api.openai.com/v1", True),
        ("http://127.0.0.1:18080/mcp", True),
        ("https://[::1]:8443/v1", True),
        ("https://h/a%20b", True),
        ("ftp://127.0.0.1/mcp", False),
        ("http:///mcp", False),
        ("http://user@127.0.0.1/mcp", False),
        ("http://:secret@127.0.0.1/mcp", False),
        ("http://127.0.0.1/mcp?x=1", False),
        ("http://127.0.0.1/mcp?", False),
        ("http://127.0.0.1/mcp#frag", False),
        ("http://127.0.0.1/mcp\x01", False),
        ("http://127.0.0.1/mc%01p", False),
        ("http://127.0.0.1/%7f", False),
        ("http://127.0.0.1/%", False),
        ("http://127.0.0.1:65536/", False),
        ("http://127.0.0.1:/", False),
        ("HTTP://127.0.0.1/", False),
        ("https://h/é", False),
    ],
)
def test_http_url_rule_matches_the_gateway(value: str, accepted: bool) -> None:
    try:
        rules.check_http_url(value)
    except ValueError:
        assert not accepted
    else:
        assert accepted


@pytest.mark.parametrize(
    ("value", "accepted"),
    [
        ("authorization: Bearer benchmark-only", True),
        ("x-api-key:k", True),
        ("x-y_z.~!#$%&'*+^`|: v", True),
        ("authorization: Bearer a\r\nx: y", False),
        ("Bearer abc", False),
        (": value", False),
        ("a b: c", False),
        ("x: é", False),
        ("x:" + "v" * 1023, False),
    ],
)
def test_header_line_rule_matches_the_gateway(value: str, accepted: bool) -> None:
    try:
        rules.check_header_line(value)
    except ValueError:
        assert not accepted
    else:
        assert accepted
