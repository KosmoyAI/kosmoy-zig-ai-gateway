from datetime import UTC, datetime, timedelta
from typing import Any
from uuid import uuid4

import httpx
import jwt
import pytest
from pydantic import SecretStr, ValidationError

from kosmoy_control_plane.config import Settings
from kosmoy_control_plane.security.tokens import decode_access_token


def gateway_claims(token: str, secret: str) -> dict[str, object]:
    claims: dict[str, object] = jwt.decode(
        token, secret, algorithms=["HS256"], audience="kosmoy-gateway-chat", issuer="kosmoy-gateway"
    )
    return claims


@pytest.mark.asyncio
async def test_gateway_keys_and_sessions_are_signed_with_separate_secrets(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str], integration_settings: Settings
) -> None:
    jwt_secret = integration_settings.jwt_secret.get_secret_value()
    gateway_key_secret = integration_settings.gateway_key_secret.get_secret_value()
    gateway = await api_client.post(
        "/api/v1/virtual-gateways", headers=admin_headers, json={"name": "g"}
    )
    credential = await api_client.post(
        f"/api/v1/virtual-gateways/{gateway.json()['id']}/credentials",
        headers=admin_headers,
        json={"label": "key"},
    )
    gateway_token = credential.json()["token"]
    session_token = admin_headers["Authorization"].removeprefix("Bearer ")

    assert gateway_claims(gateway_token, gateway_key_secret)["vgw"] == gateway.json()["id"]
    with pytest.raises(jwt.InvalidSignatureError):
        gateway_claims(gateway_token, jwt_secret)
    assert decode_access_token(session_token, integration_settings)
    with pytest.raises(jwt.InvalidSignatureError):
        jwt.decode(
            session_token,
            gateway_key_secret,
            algorithms=["HS256"],
            audience=integration_settings.jwt_audience,
        )


@pytest.mark.asyncio
async def test_the_gateway_secret_cannot_mint_administrator_sessions(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str], integration_settings: Settings
) -> None:
    users = (await api_client.get("/api/v1/users", headers=admin_headers)).json()["data"]
    now = datetime.now(UTC)
    claims = {
        "sub": users[0]["id"],
        "iss": integration_settings.jwt_issuer,
        "aud": integration_settings.jwt_audience,
        "iat": now,
        "exp": now + timedelta(minutes=5),
        "jti": str(uuid4()),
    }

    def bearer(secret: SecretStr) -> dict[str, str]:
        token = jwt.encode(claims, secret.get_secret_value(), algorithm="HS256")
        return {"Authorization": f"Bearer {token}"}

    forged = await api_client.get(
        "/api/v1/users", headers=bearer(integration_settings.gateway_key_secret)
    )
    genuine = await api_client.get("/api/v1/users", headers=bearer(integration_settings.jwt_secret))

    assert forged.status_code == 401
    assert genuine.status_code == 200


def test_equal_signing_secrets_are_rejected(integration_settings: Settings) -> None:
    values: dict[str, Any] = integration_settings.model_dump() | {
        "gateway_key_secret": integration_settings.jwt_secret
    }

    with pytest.raises(ValidationError, match="gateway_key_secret must differ from jwt_secret"):
        Settings(**values)
