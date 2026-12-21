from datetime import UTC, datetime
from decimal import Decimal
from uuid import uuid4

import pytest
from pydantic import ValidationError
from sqlalchemy import select

from kosmoy_control_plane.db.models.usage import UsageEvent
from kosmoy_control_plane.db.session import Database
from kosmoy_control_plane.main import app
from kosmoy_control_plane.usage_pricing import (
    AnthropicMessagesPricing,
    DeepSeekChatPricing,
    OpenAIChatPricing,
    OpenRouterChatPricing,
    UsageDialect,
    calculate,
    extract_dimensions,
)
from kosmoy_control_plane.workers.usage import MAX_RAW_USAGE_BYTES, UsageMessage, persist_messages


def amounts(config: object, dialect: UsageDialect, raw: dict[str, object]) -> dict[str, Decimal]:
    lines = calculate(config, extract_dimensions(dialect, raw))  # type: ignore[arg-type]
    return {line.dimension.metric: line.amount for line in lines}


def test_openai_and_deepseek_charge_non_overlapping_input() -> None:
    raw = {
        "prompt_tokens": 1_000_000,
        "completion_tokens": 500_000,
        "total_tokens": 1_500_000,
        "prompt_tokens_details": {"cached_tokens": 250_000},
        "completion_tokens_details": {"reasoning_tokens": 100_000},
    }
    openai = OpenAIChatPricing(
        calculator="openai_chat.v1",
        input_per_million=Decimal("1"),
        cached_input_per_million=Decimal("0.5"),
        output_per_million=Decimal("2"),
    )
    assert amounts(openai, UsageDialect.OPENAI_CHAT_V1, raw) == {
        "input": Decimal("0.7500000000"),
        "cached_input": Decimal("0.1250000000"),
        "output": Decimal("1.0000000000"),
    }
    deepseek = DeepSeekChatPricing(
        calculator="deepseek_chat.v1",
        cache_miss_input_per_million=Decimal("1"),
        cache_hit_input_per_million=Decimal("0.1"),
        output_per_million=Decimal("2"),
    )
    assert amounts(deepseek, UsageDialect.DEEPSEEK_CHAT_V1, raw)["input"] == Decimal("0.7500000000")
    lines = calculate(openai, extract_dimensions(UsageDialect.OPENAI_CHAT_V1, raw))
    assert {line.unit for line in lines} == {"token"}


def test_deepseek_uses_native_cache_hit_and_miss_dimensions() -> None:
    raw: dict[str, object] = {
        "prompt_tokens": 10,
        "completion_tokens": 2,
        "prompt_cache_hit_tokens": 4,
        "prompt_cache_miss_tokens": 6,
    }
    config = DeepSeekChatPricing(
        calculator="deepseek_chat.v1",
        cache_miss_input_per_million=Decimal("1"),
        cache_hit_input_per_million=Decimal("0.1"),
        output_per_million=Decimal("2"),
    )
    assert set(amounts(config, UsageDialect.DEEPSEEK_CHAT_V1, raw)) == {
        "cache_miss_input",
        "cache_hit_input",
        "output",
    }
    dimensions = extract_dimensions(UsageDialect.DEEPSEEK_CHAT_V1, raw)
    assert {dimension.source_path for dimension in dimensions} >= {
        "/prompt_cache_hit_tokens",
        "/prompt_cache_miss_tokens",
    }


def test_anthropic_prefers_ttl_split_over_creation_aggregate() -> None:
    raw = {
        "input_tokens": 1_000_000,
        "output_tokens": 100_000,
        "cache_read_input_tokens": 200_000,
        "cache_creation_input_tokens": 300_000,
        "cache_creation": {
            "ephemeral_5m_input_tokens": 100_000,
            "ephemeral_1h_input_tokens": 200_000,
        },
    }
    config = AnthropicMessagesPricing(
        calculator="anthropic_messages.v1",
        input_per_million=Decimal("1"),
        cache_read_input_per_million=Decimal("0.1"),
        cache_creation_input_per_million=Decimal("1.5"),
        cache_creation_5m_input_per_million=Decimal("1.25"),
        cache_creation_1h_input_per_million=Decimal("2"),
        output_per_million=Decimal("5"),
    )
    result = amounts(config, UsageDialect.ANTHROPIC_MESSAGES_V1, raw)
    assert "cache_creation_input" not in result
    assert result == {
        "input": Decimal("0.5000000000"),
        "cache_read_input": Decimal("0.0200000000"),
        "cache_creation_5m_input": Decimal("0.1250000000"),
        "cache_creation_1h_input": Decimal("0.4000000000"),
        "output": Decimal("0.5000000000"),
    }


def test_anthropic_prices_aggregate_creation_when_ttl_split_is_absent() -> None:
    config = AnthropicMessagesPricing(
        calculator="anthropic_messages.v1",
        input_per_million=Decimal("1"),
        cache_read_input_per_million=Decimal("0.1"),
        cache_creation_input_per_million=Decimal("1.5"),
        cache_creation_5m_input_per_million=Decimal("1.25"),
        cache_creation_1h_input_per_million=Decimal("2"),
        output_per_million=Decimal("5"),
    )
    result = amounts(
        config,
        UsageDialect.ANTHROPIC_MESSAGES_V1,
        {"input_tokens": 100, "cache_creation_input_tokens": 30},
    )
    assert set(result) == {"input", "cache_creation_input"}


def test_anthropic_unique_key_merged_objects_extract_all_dimensions() -> None:
    raw: dict[str, object] = {
        "input_tokens": 60,
        "cache_creation_input_tokens": 30,
        "cache_read_input_tokens": 20,
        "output_tokens": 24,
    }
    dimensions = extract_dimensions(UsageDialect.ANTHROPIC_MESSAGES_V1, raw)
    assert [(item.metric, item.quantity) for item in dimensions] == [
        ("input", Decimal(60)),
        ("output", Decimal(24)),
        ("cache_read_input", Decimal(20)),
        ("cache_creation_input", Decimal(30)),
    ]


def test_openrouter_rates_are_optional_for_provider_reported_cost() -> None:
    config = OpenRouterChatPricing(calculator="openrouter_chat.v1", byok=True)
    assert calculate(config, extract_dimensions(UsageDialect.OPENROUTER_CHAT_V1, {})) == []


@pytest.mark.parametrize("value", [1.5, float("inf"), float("nan")])
def test_token_dimensions_reject_fractional_and_nonfinite_quantities(value: float) -> None:
    assert extract_dimensions(UsageDialect.OPENAI_CHAT_V1, {"prompt_tokens": value}) == []


def test_usage_charge_line_openapi_requires_unit() -> None:
    schema = app.openapi()["components"]["schemas"]["UsageChargeLineRead"]
    assert schema["properties"]["unit"]["type"] == "string"
    assert "unit" in schema["required"]


def message(**changes: object) -> dict[str, object]:
    return {
        "schema_version": 2,
        "event_id": uuid4(),
        "process_instance_id": uuid4(),
        "request_sequence": 1,
        "requested_at": datetime.now(UTC),
        "gateway_id": "gateway",
        "credential_id": "credential",
        "outcome": "ok",
        "streaming": False,
        "request_bytes": 1,
        "response_bytes": 1,
    } | changes


def test_usage_v2_enforces_capture_and_identity_invariants() -> None:
    with pytest.raises(ValidationError, match="captured usage requires non-null raw_usage"):
        UsageMessage.model_validate(message(usage_status="complete"))
    with pytest.raises(ValidationError, match="captured usage requires non-null raw_usage"):
        UsageMessage.model_validate(message(usage_status="partial", raw_usage=None))
    with pytest.raises(ValidationError, match="supplied together"):
        UsageMessage.model_validate(message(model_remote_id=str(uuid4())))
    with pytest.raises(ValidationError, match="exceeds 16384 bytes"):
        UsageMessage.model_validate(
            message(usage_status="complete", raw_usage={"value": "x" * 16_384})
        )
    with pytest.raises(ValidationError, match="cannot include raw_usage"):
        UsageMessage.model_validate(message(raw_usage=None))

    exact_limit = UsageMessage.model_validate(
        message(
            usage_status="complete",
            raw_usage="x" * (MAX_RAW_USAGE_BYTES - 2),
        )
    )
    assert exact_limit.raw_usage is not None
    with pytest.raises(ValidationError, match="exceeds 16384 bytes"):
        UsageMessage.model_validate(
            message(
                usage_status="complete",
                raw_usage="x" * (MAX_RAW_USAGE_BYTES - 1),
            )
        )

    # The bound applies after compact JSON escaping, exactly as transmitted.
    escaped = UsageMessage.model_validate(message(usage_status="complete", raw_usage="\n" * 8191))
    assert escaped.raw_usage is not None
    with pytest.raises(ValidationError, match="exceeds 16384 bytes"):
        UsageMessage.model_validate(message(usage_status="complete", raw_usage="\n" * 8192))

    parsed = UsageMessage.model_validate(
        message(
            model_remote_id=str(uuid4()),
            provider_kind="openai_compatible",
            api_surface="openai_chat",
            usage_dialect="openrouter_chat.v1",
            pricing_calculator="openrouter_chat.v1",
            usage_status="complete",
            raw_usage={"cost": 0},
            provider_reported_cost="0",
            provider_reported_currency="USD",
        )
    )
    assert parsed.raw_usage == {"cost": 0}


@pytest.mark.asyncio
async def test_policy_mismatch_does_not_abort_usage_batch(clean_database: Database) -> None:
    first = UsageMessage.model_validate(message(request_sequence=1))
    second = UsageMessage.model_validate(message(request_sequence=2))
    async with clean_database.sessions.begin() as session:
        assert await persist_messages(session, [first, second]) == 2
    async with clean_database.sessions() as session:
        assert await session.scalar(
            select(UsageEvent).where(UsageEvent.event_id == second.event_id)
        )


@pytest.mark.asyncio
async def test_database_has_remote_pricing_exclusion_constraint(
    clean_database: Database,
) -> None:
    async with clean_database.engine.connect() as connection:
        names = await connection.run_sync(
            lambda sync: {
                row[0]
                for row in sync.exec_driver_sql(
                    "SELECT conname FROM pg_constraint "
                    "WHERE conrelid = 'remote_pricing_policies'::regclass AND contype = 'x'"
                )
            }
        )
    assert "ex_remote_pricing_policies_no_overlap" in names
