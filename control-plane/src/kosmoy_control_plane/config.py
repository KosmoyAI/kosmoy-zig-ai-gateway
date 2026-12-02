from functools import lru_cache

from pydantic import Field, SecretStr, model_validator
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_prefix="KOSMOY_CONTROL_PLANE_", extra="ignore")

    database_url: SecretStr
    # Signs administrator session tokens. Only the control plane holds it.
    jwt_secret: SecretStr = Field(min_length=32)
    # Signs gateway API keys; the gateway holds a copy to verify them. It must
    # differ from jwt_secret, or whoever reads the gateway's copy could mint
    # administrator sessions.
    gateway_key_secret: SecretStr = Field(min_length=32)
    encryption_key: SecretStr = Field(min_length=32)
    runtime_sync_token: SecretStr = Field(min_length=32)
    # Initial administrator password, applied only when the account is created.
    # Required, with the same bounds the API enforces on every other password.
    bootstrap_password: SecretStr = Field(min_length=12, max_length=1024)
    startup_migrations_enabled: bool = True

    database_pool_size: int = Field(default=10, ge=1, le=64)
    database_statement_timeout_ms: int = Field(default=5_000, ge=100, le=60_000)
    database_lock_timeout_ms: int = Field(default=2_000, ge=100, le=30_000)
    jwt_issuer: str = "kosmoy-control-plane"
    jwt_audience: str = "kosmoy-control"
    access_token_ttl_seconds: int = Field(default=900, ge=60, le=3600)

    @model_validator(mode="after")
    def separate_signing_secrets(self) -> "Settings":
        if self.gateway_key_secret.get_secret_value() == self.jwt_secret.get_secret_value():
            raise ValueError("gateway_key_secret must differ from jwt_secret")
        return self


@lru_cache
def get_settings() -> Settings:
    return Settings()
