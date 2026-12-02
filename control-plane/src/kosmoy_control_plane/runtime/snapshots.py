"""Build the complete runtime snapshot the gateway compiles into a generation.

The gateway rejects a whole snapshot when one entry fails its checks and keeps
serving the previous generation, so revocations and every other change stop
propagating. The builder therefore publishes only entries the gateway accepts:
links point only at models and MCP servers that are themselves in the snapshot,
and an active row that breaks a gateway rule (written before the rule was
enforced on writes, or by a race between writers) is omitted with a warning.
"""

import logging
from collections import defaultdict
from collections.abc import Sequence
from uuid import UUID

from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.db.models.configuration import (
    GatewayCredential,
    McpServer,
    Model,
    ModelRemote,
    ProviderAccount,
    ProviderKind,
    VirtualGateway,
    VirtualGatewayMcp,
    VirtualGatewayModel,
    provider_protocol_family,
)
from kosmoy_control_plane.db.models.runtime import RuntimeState
from kosmoy_control_plane.runtime import gateway_rules
from kosmoy_control_plane.runtime.contracts import (
    RuntimeCredential,
    RuntimeGateway,
    RuntimeMcpServer,
    RuntimeModel,
    RuntimeModelRemote,
    RuntimeProvider,
    RuntimeSnapshot,
)
from kosmoy_control_plane.security.encryption import SecretBox
from kosmoy_control_plane.usage_pricing import (
    ApiSurface,
    PricingCalculator,
    UsageDialect,
    validate_pair,
)

logger = logging.getLogger(__name__)


async def _active[Entity: ProviderAccount | Model | McpServer | VirtualGateway](
    session: AsyncSession, entity: type[Entity], label: str
) -> Sequence[Entity]:
    limit = gateway_rules.MAX_RUNTIME_RESOURCES
    rows = list(
        await session.scalars(
            select(entity).where(entity.active.is_(True)).order_by(entity.id).limit(limit + 1)
        )
    )
    if len(rows) > limit:
        logger.error("runtime snapshot keeps the first %d active %s by id", limit, label)
    return rows[:limit]


def _omitted(kind: str, identifier: UUID, reason: object) -> None:
    logger.warning("runtime snapshot omits %s %s: %s", kind, identifier, reason)


def _provider(provider: ProviderAccount, secret_box: SecretBox) -> RuntimeProvider:
    config = secret_box.decrypt_json(provider.encrypted_config)
    gateway_rules.check_provider_config(provider.kind.value, config)
    return RuntimeProvider(
        id=provider.id, name=provider.name, kind=provider.kind.value, config=config
    )


def _model(model: Model, provider_kinds: dict[UUID, ProviderKind]) -> RuntimeModel:
    remotes: list[ModelRemote] = sorted(
        (remote for remote in model.remotes if remote.active),
        key=lambda remote: (remote.position, remote.id),
    )
    if not remotes:
        raise ValueError("no active remotes")
    if len(remotes) > gateway_rules.MAX_MODEL_REMOTES:
        raise ValueError(f"more than {gateway_rules.MAX_MODEL_REMOTES} active remotes")
    if any(remote.provider_account_id not in provider_kinds for remote in remotes):
        raise ValueError("a remote references a provider outside the snapshot")
    if len(remotes) > 1 and model.evaluator is None:
        raise ValueError("multiple active remotes without an evaluator")
    families = {
        provider_protocol_family(provider_kinds[remote.provider_account_id]) for remote in remotes
    }
    if len(families) > 1:
        raise ValueError("remotes mix upstream protocol families")
    gateway_rules.check_model_name(model.name)
    for remote in remotes:
        gateway_rules.check_model_name(remote.upstream_model)
        if not validate_pair(
            provider_kinds[remote.provider_account_id].value,
            ApiSurface(remote.api_surface),
            UsageDialect(remote.usage_dialect),
            PricingCalculator(remote.pricing_calculator),
        ):
            raise ValueError("a remote's provider kind does not support its API surface")
    return RuntimeModel(
        id=model.id,
        name=model.name,
        remotes=[
            RuntimeModelRemote(
                id=remote.id,
                provider_account_id=remote.provider_account_id,
                upstream_model=remote.upstream_model,
                position=remote.position,
                api_surface=remote.api_surface,
                usage_dialect=remote.usage_dialect,
                pricing_calculator=remote.pricing_calculator,
            )
            for remote in remotes
        ],
        evaluator=model.evaluator,
    )


def _mcp(mcp: McpServer, secret_box: SecretBox) -> RuntimeMcpServer:
    gateway_rules.check_mcp_name(mcp.name)
    header = (
        str(secret_box.decrypt_json(mcp.encrypted_header)["header"])
        if mcp.encrypted_header
        else None
    )
    if header:
        gateway_rules.check_header_line(header)
    runtime = RuntimeMcpServer(
        id=mcp.id, name=mcp.name, upstream_url=mcp.upstream_url, header=header or None
    )
    gateway_rules.check_http_url(str(runtime.upstream_url))
    return runtime


async def build_snapshot(session: AsyncSession, secret_box: SecretBox) -> RuntimeSnapshot | None:
    """Return the snapshot at the current revision, or None before initialization."""
    state = await session.scalar(select(RuntimeState).where(RuntimeState.id == 1))
    if state is None:
        return None

    runtime_providers: list[RuntimeProvider] = []
    provider_kinds: dict[UUID, ProviderKind] = {}
    for provider in await _active(session, ProviderAccount, "providers"):
        try:
            runtime_providers.append(_provider(provider, secret_box))
        except ValueError as error:
            _omitted("provider", provider.id, error)
        else:
            provider_kinds[provider.id] = provider.kind

    runtime_models: dict[UUID, RuntimeModel] = {}
    for model in await _active(session, Model, "models"):
        try:
            runtime_models[model.id] = _model(model, provider_kinds)
        except ValueError as error:
            _omitted("model", model.id, error)

    runtime_mcps: dict[UUID, RuntimeMcpServer] = {}
    for mcp in await _active(session, McpServer, "MCP servers"):
        try:
            runtime_mcps[mcp.id] = _mcp(mcp, secret_box)
        except ValueError as error:
            _omitted("MCP server", mcp.id, error)

    model_links: defaultdict[UUID, list[UUID]] = defaultdict(list)
    for gateway_id, model_id in await session.execute(
        select(VirtualGatewayModel.virtual_gateway_id, VirtualGatewayModel.model_id).order_by(
            VirtualGatewayModel.virtual_gateway_id, VirtualGatewayModel.model_id
        )
    ):
        if model_id in runtime_models:
            model_links[gateway_id].append(model_id)

    mcp_links: defaultdict[UUID, list[UUID]] = defaultdict(list)
    for gateway_id, mcp_id in await session.execute(
        select(VirtualGatewayMcp.virtual_gateway_id, VirtualGatewayMcp.mcp_server_id).order_by(
            VirtualGatewayMcp.virtual_gateway_id, VirtualGatewayMcp.mcp_server_id
        )
    ):
        if mcp_id in runtime_mcps:
            mcp_links[gateway_id].append(mcp_id)

    credentials: defaultdict[UUID, list[RuntimeCredential]] = defaultdict(list)
    credential_rows = await session.scalars(
        select(GatewayCredential)
        .where(GatewayCredential.active.is_(True))
        .order_by(GatewayCredential.virtual_gateway_id, GatewayCredential.id)
    )
    for credential in credential_rows:
        credentials[credential.virtual_gateway_id].append(
            RuntimeCredential(id=credential.id, token_subject=credential.token_subject)
        )

    runtime_gateways: list[RuntimeGateway] = []
    for gateway in await _active(session, VirtualGateway, "virtual gateways"):
        try:
            gateway_rules.check_text(gateway.name, gateway_rules.MAX_GATEWAY_NAME_BYTES)
            runtime_gateways.append(
                RuntimeGateway(
                    id=gateway.id,
                    name=gateway.name,
                    model_ids=model_links[gateway.id],
                    mcp_server_ids=mcp_links[gateway.id],
                    credentials=credentials[gateway.id],
                )
            )
        except ValueError as error:
            _omitted("virtual gateway", gateway.id, error)

    return RuntimeSnapshot(
        revision=state.revision,
        providers=runtime_providers,
        models=list(runtime_models.values()),
        mcp_servers=list(runtime_mcps.values()),
        gateways=runtime_gateways,
    )
