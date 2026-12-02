from typing import Annotated, Literal
from uuid import UUID

from pydantic import BaseModel, ConfigDict, Field, HttpUrl

StrictText64 = Annotated[str, Field(min_length=1, max_length=64)]
StrictText256 = Annotated[str, Field(min_length=1, max_length=256)]
ModelName = Annotated[str, Field(min_length=1, max_length=1024)]


class RuntimeProvider(BaseModel):
    model_config = ConfigDict(extra="forbid")

    id: UUID
    name: StrictText256
    kind: Literal["openai", "openai_compatible", "anthropic_compatible", "azure_openai"]
    config: dict[str, object]


class RuntimeModelRemote(BaseModel):
    model_config = ConfigDict(extra="forbid")

    id: UUID
    provider_account_id: UUID
    upstream_model: ModelName
    position: int = Field(ge=0, le=32767)
    api_surface: Literal["openai_chat", "anthropic_messages"]
    usage_dialect: Literal[
        "openai_chat.v1", "deepseek_chat.v1", "anthropic_messages.v1", "openrouter_chat.v1"
    ]
    pricing_calculator: Literal[
        "openai_chat.v1", "deepseek_chat.v1", "anthropic_messages.v1", "openrouter_chat.v1"
    ]


class RuntimePriorityEvaluator(BaseModel):
    model_config = ConfigDict(extra="forbid")
    kind: Literal["priority"]


class RuntimeQuotaFallbackEvaluator(BaseModel):
    model_config = ConfigDict(extra="forbid")
    kind: Literal["quota_fallback"]
    probe_after_seconds: int = Field(default=60, ge=1, le=3600)


class RuntimeLatencyEvaluator(BaseModel):
    model_config = ConfigDict(extra="forbid")
    kind: Literal["latency"]


RuntimeModelEvaluator = Annotated[
    RuntimePriorityEvaluator | RuntimeQuotaFallbackEvaluator | RuntimeLatencyEvaluator,
    Field(discriminator="kind"),
]


class RuntimeModel(BaseModel):
    model_config = ConfigDict(extra="forbid")

    id: UUID
    name: ModelName
    remotes: Annotated[list[RuntimeModelRemote], Field(min_length=1, max_length=16)]
    evaluator: RuntimeModelEvaluator | None


class RuntimeMcpServer(BaseModel):
    model_config = ConfigDict(extra="forbid")

    id: UUID
    name: StrictText256
    upstream_url: HttpUrl
    header: Annotated[str | None, Field(max_length=1024)] = None


class RuntimeCredential(BaseModel):
    model_config = ConfigDict(extra="forbid")

    id: UUID
    token_subject: StrictText64


class RuntimeGateway(BaseModel):
    model_config = ConfigDict(extra="forbid")

    id: UUID
    name: StrictText256
    model_ids: Annotated[list[UUID], Field(max_length=4096)]
    mcp_server_ids: Annotated[list[UUID], Field(max_length=4096)]
    credentials: Annotated[list[RuntimeCredential], Field(max_length=256)]


class RuntimeSnapshot(BaseModel):
    model_config = ConfigDict(extra="forbid")

    schema_version: Literal[3] = 3
    revision: int = Field(gt=0)
    providers: Annotated[list[RuntimeProvider], Field(max_length=4096)]
    models: Annotated[list[RuntimeModel], Field(max_length=4096)]
    mcp_servers: Annotated[list[RuntimeMcpServer], Field(max_length=4096)]
    gateways: Annotated[list[RuntimeGateway], Field(max_length=4096)]
