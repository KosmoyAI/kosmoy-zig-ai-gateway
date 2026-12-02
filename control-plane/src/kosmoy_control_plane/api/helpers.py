from collections.abc import Callable
from typing import Annotated, cast
from urllib.parse import urlsplit

from fastapi import HTTPException, Request
from pydantic import AfterValidator, Field, HttpUrl
from sqlalchemy import func, select
from sqlalchemy.exc import InvalidRequestError
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.db.base import Base
from kosmoy_control_plane.db.models.configuration import (
    McpServer,
    Model,
    ProviderAccount,
    VirtualGateway,
)
from kosmoy_control_plane.runtime import gateway_rules
from kosmoy_control_plane.security.encryption import SecretBox


def not_found() -> HTTPException:
    return HTTPException(status_code=404, detail="not found")


def conflict() -> HTTPException:
    return HTTPException(status_code=409, detail="conflict")


def secret_box(request: Request) -> SecretBox:
    return cast(SecretBox, request.app.state.secret_box)


async def reload_for_update(session: AsyncSession, row: Base) -> None:
    """Re-read ``row`` and lock it, inside a ``mutate_runtime`` operation.

    Handlers resolve their target before the runtime lock is held, so another
    writer may have changed or deleted it since; validating the stale copy lets
    concurrent writes break invariants or undo each other. Eagerly loaded
    relationships (a model's remotes) are re-read with it.
    """
    try:
        await session.refresh(row, with_for_update=True)
    except InvalidRequestError:
        raise not_found() from None


def url_origin(url: str | None) -> tuple[str, str, int] | None:
    """The (scheme, host, port) a URL sends requests to, or None if it has none."""
    if not url:
        return None
    parts = urlsplit(url)
    try:
        port = parts.port
    except ValueError:
        return None
    scheme = parts.scheme.lower()
    return scheme, (parts.hostname or "").lower(), port or {"http": 80, "https": 443}.get(scheme, 0)


def _rule(check: Callable[[str], None]) -> AfterValidator:
    def validate(value: str) -> str:
        check(value)
        return value

    return AfterValidator(validate)


def _check_url(value: HttpUrl) -> HttpUrl:
    # The normalized form is what is stored and published to the gateway.
    gateway_rules.check_http_url(str(value))
    return value


# Write-side text and URL types carrying the gateway's snapshot rules, so input
# the gateway would reject is refused with 422 instead of freezing every gateway.
GatewayName = Annotated[
    str,
    Field(min_length=1, max_length=256),
    _rule(lambda value: gateway_rules.check_text(value, gateway_rules.MAX_GATEWAY_NAME_BYTES)),
]
McpName = Annotated[str, Field(min_length=1, max_length=256), _rule(gateway_rules.check_mcp_name)]
# Model and upstream model names. The gateway bounds them only in bytes; control
# characters are refused here as well because they have no meaning in a name and
# PostgreSQL rejects NUL.
ModelName = Annotated[
    str,
    Field(min_length=1, max_length=1024),
    _rule(lambda value: gateway_rules.check_text(value, gateway_rules.MAX_MODEL_NAME_BYTES)),
]
UpstreamUrl = Annotated[HttpUrl, AfterValidator(_check_url)]


def unprocessable(message: str) -> HTTPException:
    """422 for a rule violation checked in a handler, e.g. one involving a secret.

    Pydantic validation errors echo the rejected input; secrets are therefore
    checked in handlers, where the response carries only the rule's message.
    """
    return HTTPException(status_code=422, detail=message)


async def ensure_runtime_capacity(
    session: AsyncSession,
    entity: type[ProviderAccount | Model | McpServer | VirtualGateway],
    label: str,
) -> None:
    """Refuse to create or activate a resource beyond the snapshot bound.

    Call inside ``mutate_runtime`` so the count is taken under the runtime lock.
    """
    active = await session.scalar(
        select(func.count()).select_from(entity).where(entity.active.is_(True))
    )
    if (active or 0) >= gateway_rules.MAX_RUNTIME_RESOURCES:
        raise HTTPException(
            status_code=409,
            detail=f"at most {gateway_rules.MAX_RUNTIME_RESOURCES} active {label} are supported",
        )
