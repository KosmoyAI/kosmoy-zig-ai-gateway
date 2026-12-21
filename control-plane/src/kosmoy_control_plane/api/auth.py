from datetime import UTC, datetime, timedelta
from typing import Annotated
from uuid import uuid4

from fastapi import APIRouter, Depends, HTTPException, status
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import select, update
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.api.dependencies import get_current_user, get_session, get_settings
from kosmoy_control_plane.config import Settings
from kosmoy_control_plane.db.models.identity import RefreshToken, User
from kosmoy_control_plane.security.passwords import hash_password, verify_password
from kosmoy_control_plane.security.tokens import (
    create_access_token,
    create_refresh_token,
    digest_refresh_token,
)

router = APIRouter(prefix="/api/v1/auth", tags=["authentication"])


class LoginRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    username: str = Field(min_length=1, max_length=64, pattern=r"^[a-z0-9._-]+$")
    password: str = Field(min_length=1, max_length=1024)


class RefreshRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    refresh_token: str = Field(min_length=32, max_length=128)


class ChangePasswordRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    current_password: str = Field(min_length=1, max_length=1024)
    new_password: str = Field(min_length=12, max_length=1024)


class TokenResponse(BaseModel):
    model_config = ConfigDict(extra="forbid")

    access_token: str
    refresh_token: str
    token_type: str = "Bearer"
    expires_in: int


def issue_token_pair(user: User, settings: Settings) -> tuple[TokenResponse, RefreshToken]:
    access_token, expires_in = create_access_token(user.id, settings)
    refresh_token, digest = create_refresh_token()
    row = RefreshToken(
        id=uuid4(),
        user_id=user.id,
        token_digest=digest,
        expires_at=datetime.now(UTC) + timedelta(days=30),
    )
    return (
        TokenResponse(
            access_token=access_token,
            refresh_token=refresh_token,
            expires_in=expires_in,
        ),
        row,
    )


@router.post("/login", response_model=TokenResponse)
async def login(
    body: LoginRequest,
    session: Annotated[AsyncSession, Depends(get_session)],
    settings: Annotated[Settings, Depends(get_settings)],
) -> TokenResponse:
    user = await session.scalar(select(User).where(User.username == body.username.lower()))
    # End the read first: the pooled connection must not be held while the
    # request waits for, and runs, the password hash.
    await session.commit()
    if not await verify_password(user.password_hash if user else None, body.password):
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED)
    if user is None or not user.active:
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED)
    response, refresh = issue_token_pair(user, settings)
    session.add(refresh)
    await session.commit()
    return response


@router.post("/refresh", response_model=TokenResponse)
async def refresh(
    body: RefreshRequest,
    session: Annotated[AsyncSession, Depends(get_session)],
    settings: Annotated[Settings, Depends(get_settings)],
) -> TokenResponse:
    now = datetime.now(UTC)
    async with session.begin():
        current = await session.scalar(
            select(RefreshToken)
            .where(RefreshToken.token_digest == digest_refresh_token(body.refresh_token))
            .with_for_update()
        )
        if current is None or current.revoked_at is not None or current.expires_at <= now:
            raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED)
        user = await session.scalar(
            select(User).where(User.id == current.user_id).with_for_update()
        )
        if user is None or not user.active:
            raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED)
        current.revoked_at = now
        response, successor = issue_token_pair(user, settings)
        session.add(successor)
    return response


@router.post("/logout", status_code=status.HTTP_204_NO_CONTENT)
async def logout(
    body: RefreshRequest,
    user: Annotated[User, Depends(get_current_user)],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> None:
    await session.execute(
        update(RefreshToken)
        .where(
            RefreshToken.user_id == user.id,
            RefreshToken.token_digest == digest_refresh_token(body.refresh_token),
            RefreshToken.revoked_at.is_(None),
        )
        .values(revoked_at=datetime.now(UTC))
    )
    await session.commit()


@router.post("/change-password", status_code=status.HTTP_204_NO_CONTENT)
async def change_password(
    body: ChangePasswordRequest,
    user: Annotated[User, Depends(get_current_user)],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> None:
    if not await verify_password(user.password_hash, body.current_password):
        raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST)
    password_hash = await hash_password(body.new_password)
    locked_user = await session.scalar(select(User).where(User.id == user.id).with_for_update())
    if locked_user is None:
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED)
    locked_user.password_hash = password_hash
    await session.execute(
        update(RefreshToken)
        .where(RefreshToken.user_id == user.id, RefreshToken.revoked_at.is_(None))
        .values(revoked_at=datetime.now(UTC))
    )
    await session.commit()
