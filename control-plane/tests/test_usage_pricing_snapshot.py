from datetime import UTC, datetime, timedelta
from decimal import Decimal
from uuid import UUID, uuid4

import pytest
from sqlalchemy import func, inspect, select

from kosmoy_control_plane.api.usage import usage_metrics
from kosmoy_control_plane.db.models.configuration import (
    Model,
    ModelRemote,
    ProviderAccount,
    ProviderKind,
    RemotePricingPolicy,
)
from kosmoy_control_plane.db.models.usage import UsageChargeLine, UsageDimension, UsageEvent
from kosmoy_control_plane.db.session import Database
from kosmoy_control_plane.security.encryption import SecretBox
from kosmoy_control_plane.usage_pricing import ApiSurface, PricingCalculator, UsageDialect
from kosmoy_control_plane.workers.usage import UsageMessage, persist_message


def usage_message(
    model_remote_id: UUID, event_id: UUID | None = None, sequence: int = 1
) -> UsageMessage:
    return UsageMessage(
        schema_version=2,
        event_id=event_id or uuid4(),
        process_instance_id=uuid4(),
        request_sequence=sequence,
        requested_at=datetime(2026, 1, 2, tzinfo=UTC),
        gateway_id="gateway",
        credential_id="credential",
        model_name="priced-model",
        provider_account_id="provider",
        model_remote_id=str(model_remote_id),
        provider_kind="openai_compatible",
        api_surface="openai_chat",
        usage_dialect="openai_chat.v1",
        pricing_calculator="openai_chat.v1",
        usage_status="absent",
        outcome="ok",
        streaming=False,
        downstream_status=200,
        upstream_status=200,
        request_bytes=10,
        response_bytes=20,
        prompt_tokens=1_000_000,
        cached_prompt_tokens=250_000,
        completion_tokens=1_000_000,
    )


async def seed_model(database: Database) -> ModelRemote:
    box = SecretBox("test-encryption-value-32-bytes!!")
    async with database.sessions.begin() as session:
        provider = ProviderAccount(
            name="pricing-provider",
            kind=ProviderKind.OPENAI_COMPATIBLE,
            encrypted_config=box.encrypt_json(
                {"api_key": "secret", "base_url": "http://example.test"}
            ),
        )
        session.add(provider)
        await session.flush()
        model = Model(
            name="priced-model",
            remotes=[
                ModelRemote(
                    provider_account_id=provider.id,
                    upstream_model="upstream",
                    position=0,
                    api_surface="openai_chat",
                    usage_dialect="openai_chat.v1",
                    pricing_calculator="openai_chat.v1",
                )
            ],
        )
        session.add(model)
        await session.flush()
        remote = model.remotes[0]
    return remote


@pytest.mark.asyncio
async def test_usage_duplicate_is_persisted_exactly_once(
    clean_database: Database,
) -> None:
    remote = await seed_model(clean_database)
    message = usage_message(remote.id)
    async with clean_database.sessions.begin() as session:
        assert await persist_message(session, message)
        assert not await persist_message(session, message)
    async with clean_database.sessions() as session:
        event = await session.get(UsageEvent, message.event_id)
        assert event is not None and event.cost_usd is None
        assert await session.scalar(select(func.count()).select_from(UsageEvent)) == 1


@pytest.mark.asyncio
async def test_usage_charge_lines_persist_units(clean_database: Database) -> None:
    await seed_model(clean_database)
    message = UsageMessage(
        schema_version=2,
        event_id=uuid4(),
        process_instance_id=uuid4(),
        request_sequence=1,
        requested_at=datetime(2026, 1, 2, tzinfo=UTC),
        gateway_id="gateway",
        credential_id="credential",
        model_name="priced-model",
        provider_account_id="provider",
        model_remote_id=None,
        outcome="ok",
        streaming=False,
        request_bytes=10,
        response_bytes=20,
    )
    remote_id: UUID
    async with clean_database.sessions.begin() as session:
        remote_id = await session.scalar(select(ModelRemote.id))  # type: ignore[assignment]
        remote = await session.get(ModelRemote, remote_id)
        assert remote is not None
        remote.api_surface = "openai_chat"
        remote.usage_dialect = "openai_chat.v1"
        remote.pricing_calculator = "openai_chat.v1"
        session.add(
            RemotePricingPolicy(
                model_remote_id=remote_id,
                valid_from=datetime(2026, 1, 1, tzinfo=UTC),
                calculator="openai_chat.v1",
                config={
                    "calculator": "openai_chat.v1",
                    "currency": "USD",
                    "input_per_million": "1",
                    "cached_input_per_million": "0.5",
                    "output_per_million": "2",
                },
            )
        )
    message.model_remote_id = str(remote_id)
    message.provider_kind = "openai_compatible"
    message.api_surface = ApiSurface.OPENAI_CHAT
    message.usage_dialect = UsageDialect.OPENAI_CHAT_V1
    message.pricing_calculator = PricingCalculator.OPENAI_CHAT_V1
    message.usage_status = "complete"
    message.raw_usage = {"prompt_tokens": 100, "completion_tokens": 50}
    async with clean_database.sessions.begin() as session:
        assert await persist_message(session, message)
    async with clean_database.sessions() as session:
        lines = list(await session.scalars(select(UsageChargeLine)))
    assert lines and {line.unit for line in lines} == {"token"}


@pytest.mark.asyncio
async def test_openrouter_provider_cost_is_a_usd_charge_line(clean_database: Database) -> None:
    remote = await seed_model(clean_database)
    message = UsageMessage(
        schema_version=2,
        event_id=uuid4(),
        process_instance_id=uuid4(),
        request_sequence=1,
        requested_at=datetime(2026, 1, 2, tzinfo=UTC),
        gateway_id="gateway",
        credential_id="credential",
        model_name="priced-model",
        provider_account_id="provider",
        model_remote_id=str(remote.id),
        provider_kind="openai_compatible",
        api_surface="openai_chat",
        usage_dialect="openrouter_chat.v1",
        pricing_calculator="openrouter_chat.v1",
        usage_status="complete",
        raw_usage={"cost": 0.0125},
        provider_reported_cost=Decimal("0.0125"),
        provider_reported_currency="USD",
        outcome="ok",
        streaming=False,
        request_bytes=10,
        response_bytes=20,
    )
    async with clean_database.sessions.begin() as session:
        assert await persist_message(session, message)
    async with clean_database.sessions() as session:
        line = await session.scalar(select(UsageChargeLine))
        dimension = await session.scalar(select(UsageDimension))
    assert line is not None
    assert (line.metric, line.unit, line.quantity, line.rate, line.amount) == (
        "provider_reported_cost",
        "usd",
        Decimal("0.012500"),
        Decimal("1.00000000"),
        Decimal("0.0125000000"),
    )
    assert dimension is not None and dimension.source_path == "/cost"


@pytest.mark.asyncio
async def test_metrics_distinguish_success_from_forwarded_http_error(
    clean_database: Database,
) -> None:
    remote = await seed_model(clean_database)
    message = usage_message(remote.id)
    forwarded_error = usage_message(remote.id, sequence=2)
    forwarded_error.downstream_status = 400
    forwarded_error.upstream_status = 400
    async with clean_database.sessions.begin() as session:
        await persist_message(session, message)
        await persist_message(session, forwarded_error)
    async with clean_database.sessions() as session:
        metrics = await usage_metrics(
            None,  # type: ignore[arg-type]
            session,
            message.requested_at - timedelta(seconds=1),
            message.requested_at + timedelta(seconds=1),
        )
    assert metrics.summary.requests == 2
    assert metrics.summary.error_rate == 0.5


@pytest.mark.asyncio
async def test_alembic_head_has_no_usage_rollups_table(clean_database: Database) -> None:
    async with clean_database.engine.connect() as connection:
        has_table = await connection.run_sync(
            lambda sync_connection: inspect(sync_connection).has_table("usage_rollups_1m")
        )
    assert not has_table


@pytest.mark.asyncio
async def test_alembic_head_has_no_legacy_model_remote_columns(
    clean_database: Database,
) -> None:
    async with clean_database.engine.connect() as connection:
        columns = await connection.run_sync(
            lambda sync_connection: {
                column["name"] for column in inspect(sync_connection).get_columns("models")
            }
        )
    assert "provider_account_id" not in columns
    assert "upstream_model" not in columns
