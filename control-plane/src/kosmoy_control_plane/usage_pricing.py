from collections.abc import Mapping
from dataclasses import dataclass
from decimal import ROUND_HALF_UP, Decimal
from enum import StrEnum
from typing import Annotated, Literal

from pydantic import BaseModel, ConfigDict, Field, TypeAdapter


class ApiSurface(StrEnum):
    OPENAI_CHAT = "openai_chat"
    ANTHROPIC_MESSAGES = "anthropic_messages"


class UsageDialect(StrEnum):
    OPENAI_CHAT_V1 = "openai_chat.v1"
    DEEPSEEK_CHAT_V1 = "deepseek_chat.v1"
    ANTHROPIC_MESSAGES_V1 = "anthropic_messages.v1"
    OPENROUTER_CHAT_V1 = "openrouter_chat.v1"


class PricingCalculator(StrEnum):
    OPENAI_CHAT_V1 = "openai_chat.v1"
    DEEPSEEK_CHAT_V1 = "deepseek_chat.v1"
    ANTHROPIC_MESSAGES_V1 = "anthropic_messages.v1"
    OPENROUTER_CHAT_V1 = "openrouter_chat.v1"


Strict = ConfigDict(extra="forbid")
Rate = Annotated[Decimal, Field(ge=0, max_digits=18, decimal_places=8)]
Currency = Annotated[str, Field(pattern=r"^[A-Z]{3}$")]


class OpenAIChatPricing(BaseModel):
    model_config = Strict
    calculator: Literal["openai_chat.v1"]
    currency: Currency = "USD"
    input_per_million: Rate
    cached_input_per_million: Rate
    output_per_million: Rate


class DeepSeekChatPricing(BaseModel):
    model_config = Strict
    calculator: Literal["deepseek_chat.v1"]
    currency: Currency = "USD"
    cache_miss_input_per_million: Rate
    cache_hit_input_per_million: Rate
    output_per_million: Rate


class AnthropicMessagesPricing(BaseModel):
    model_config = Strict
    calculator: Literal["anthropic_messages.v1"]
    currency: Currency = "USD"
    input_per_million: Rate
    cache_read_input_per_million: Rate
    cache_creation_input_per_million: Rate
    cache_creation_5m_input_per_million: Rate
    cache_creation_1h_input_per_million: Rate
    output_per_million: Rate


class OpenRouterChatPricing(BaseModel):
    """OpenRouter cost policy; BYOK still uses provider-reported cost when supplied."""

    model_config = Strict
    calculator: Literal["openrouter_chat.v1"]
    currency: Currency = "USD"
    input_per_million: Rate | None = None
    cached_input_per_million: Rate | None = None
    output_per_million: Rate | None = None
    byok: bool = False


PricingConfig = Annotated[
    OpenAIChatPricing | DeepSeekChatPricing | AnthropicMessagesPricing | OpenRouterChatPricing,
    Field(discriminator="calculator"),
]
type PricingConfigModel = (
    OpenAIChatPricing | DeepSeekChatPricing | AnthropicMessagesPricing | OpenRouterChatPricing
)
pricing_config_adapter: TypeAdapter[PricingConfig] = TypeAdapter(PricingConfig)


@dataclass(frozen=True)
class Dimension:
    namespace: str
    metric: str
    unit: str
    quantity: Decimal
    source_path: str
    ordinal: int
    attributes: dict[str, object]


@dataclass(frozen=True)
class Charge:
    dimension: Dimension
    unit: str
    quantity: Decimal
    rate: Decimal
    amount: Decimal


def _number(value: object) -> Decimal | None:
    if isinstance(value, bool) or value is None:
        return None
    if isinstance(value, (int, float, Decimal)):
        result = Decimal(str(value))
        valid = result.is_finite() and result >= 0 and result == result.to_integral()
        return result if valid else None
    return None


def extract_dimensions(dialect: UsageDialect, raw: Mapping[str, object] | None) -> list[Dimension]:
    if raw is None:
        return []
    result: list[Dimension] = []

    def add(
        metric: str, path: str, value: object, attributes: dict[str, object] | None = None
    ) -> None:
        quantity = _number(value)
        if quantity is not None:
            result.append(
                Dimension(
                    dialect.value, metric, "token", quantity, path, len(result), attributes or {}
                )
            )

    if dialect in {
        UsageDialect.OPENAI_CHAT_V1,
        UsageDialect.DEEPSEEK_CHAT_V1,
        UsageDialect.OPENROUTER_CHAT_V1,
    }:
        add("input", "/prompt_tokens", raw.get("prompt_tokens"))
        add("output", "/completion_tokens", raw.get("completion_tokens"))
        add("provider_total", "/total_tokens", raw.get("total_tokens"))
        prompt_details = raw.get("prompt_tokens_details")
        if isinstance(prompt_details, dict):
            add(
                "cached_input",
                "/prompt_tokens_details/cached_tokens",
                prompt_details.get("cached_tokens"),
            )
            if dialect == UsageDialect.DEEPSEEK_CHAT_V1:
                add(
                    "cache_hit_input",
                    "/prompt_tokens_details/cached_tokens",
                    prompt_details.get("cached_tokens"),
                )
                add(
                    "cache_miss_input",
                    "/prompt_tokens_details/cache_miss_tokens",
                    prompt_details.get("cache_miss_tokens"),
                )
        if dialect == UsageDialect.DEEPSEEK_CHAT_V1:
            add(
                "cache_hit_input",
                "/prompt_cache_hit_tokens",
                raw.get("prompt_cache_hit_tokens"),
            )
            add(
                "cache_miss_input",
                "/prompt_cache_miss_tokens",
                raw.get("prompt_cache_miss_tokens"),
            )
        completion_details = raw.get("completion_tokens_details")
        if isinstance(completion_details, dict):
            add(
                "reasoning_output",
                "/completion_tokens_details/reasoning_tokens",
                completion_details.get("reasoning_tokens"),
                {"included_in": "output"},
            )
    else:
        add("input", "/input_tokens", raw.get("input_tokens"))
        add("output", "/output_tokens", raw.get("output_tokens"))
        add("cache_read_input", "/cache_read_input_tokens", raw.get("cache_read_input_tokens"))
        add(
            "cache_creation_input",
            "/cache_creation_input_tokens",
            raw.get("cache_creation_input_tokens"),
        )
        creation = raw.get("cache_creation")
        if isinstance(creation, dict):
            add(
                "cache_creation_5m_input",
                "/cache_creation/ephemeral_5m_input_tokens",
                creation.get("ephemeral_5m_input_tokens"),
            )
            add(
                "cache_creation_1h_input",
                "/cache_creation/ephemeral_1h_input_tokens",
                creation.get("ephemeral_1h_input_tokens"),
            )
    return result


def calculate(config: PricingConfig, dimensions: list[Dimension]) -> list[Charge]:
    by_metric = {item.metric: item for item in dimensions}
    rates: dict[str, Decimal | None]
    if isinstance(config, OpenAIChatPricing):
        rates = {
            "input": config.input_per_million,
            "cached_input": config.cached_input_per_million,
            "output": config.output_per_million,
        }
    elif isinstance(config, DeepSeekChatPricing):
        rates = {
            "cache_miss_input": config.cache_miss_input_per_million,
            "cache_hit_input": config.cache_hit_input_per_million,
            "output": config.output_per_million,
        }
        if "cache_miss_input" not in by_metric:
            rates["input"] = config.cache_miss_input_per_million
        if "cache_hit_input" not in by_metric:
            rates["cached_input"] = config.cache_hit_input_per_million
    elif isinstance(config, AnthropicMessagesPricing):
        rates = {
            "input": config.input_per_million,
            "cache_read_input": config.cache_read_input_per_million,
            "cache_creation_input": config.cache_creation_input_per_million,
            "cache_creation_5m_input": config.cache_creation_5m_input_per_million,
            "cache_creation_1h_input": config.cache_creation_1h_input_per_million,
            "output": config.output_per_million,
        }
    else:
        rates = {
            "input": config.input_per_million,
            "cached_input": config.cached_input_per_million,
            "output": config.output_per_million,
        }

    charges: list[Charge] = []
    for metric, rate in rates.items():
        dimension = by_metric.get(metric)
        if dimension is None or rate is None:
            continue
        quantity = dimension.quantity
        if metric == "input" and "cached_input" in by_metric:
            quantity = max(Decimal(0), quantity - by_metric["cached_input"].quantity)
        if metric == "input" and isinstance(config, AnthropicMessagesPricing):
            creation_metrics = (
                ("cache_creation_5m_input", "cache_creation_1h_input")
                if "cache_creation_5m_input" in by_metric or "cache_creation_1h_input" in by_metric
                else ("cache_creation_input",)
            )
            quantity = max(
                Decimal(0),
                quantity
                - sum(
                    (
                        by_metric[name].quantity
                        for name in ("cache_read_input", *creation_metrics)
                        if name in by_metric
                    ),
                    Decimal(0),
                ),
            )
        if metric == "cache_creation_input" and (
            "cache_creation_5m_input" in by_metric or "cache_creation_1h_input" in by_metric
        ):
            continue
        if quantity == 0:
            continue
        charges.append(
            Charge(
                dimension,
                dimension.unit,
                quantity,
                rate,
                (quantity * rate / Decimal(1_000_000)).quantize(
                    Decimal("0.0000000001"), rounding=ROUND_HALF_UP
                ),
            )
        )
    return charges


def validate_pricing_config(
    calculator: PricingCalculator | str, value: object
) -> PricingConfigModel:
    config = pricing_config_adapter.validate_python(value)
    if config.calculator != str(calculator):
        raise ValueError("pricing config calculator does not match model remote")
    return config


def validate_pair(
    provider_kind: str, surface: ApiSurface, dialect: UsageDialect, calculator: PricingCalculator
) -> bool:
    if dialect.value != calculator.value:
        return False
    if surface == ApiSurface.ANTHROPIC_MESSAGES:
        return (
            provider_kind == "anthropic_compatible"
            and dialect == UsageDialect.ANTHROPIC_MESSAGES_V1
        )
    return (
        provider_kind in {"openai", "openai_compatible", "azure_openai"}
        and dialect != UsageDialect.ANTHROPIC_MESSAGES_V1
    )
