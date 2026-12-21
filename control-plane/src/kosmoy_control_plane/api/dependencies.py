from collections.abc import AsyncIterator
from typing import Annotated, cast

import jwt
from fastapi import Depends, HTTPException, Request, status
from fastapi.security import OAuth2PasswordBearer
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.config import Settings
from kosmoy_control_plane.db.models.identity import (
    GroupMembership,
    GroupRole,
    Permission,
    RolePermission,
    User,
    UserRole,
)
from kosmoy_control_plane.db.session import Database
from kosmoy_control_plane.security.tokens import decode_access_token

oauth2_scheme = OAuth2PasswordBearer(tokenUrl="/api/v1/auth/login")


async def get_session(request: Request) -> AsyncIterator[AsyncSession]:
    database = cast(Database, request.app.state.database)
    async with database.sessions() as session:
        yield session


def get_settings(request: Request) -> Settings:
    return cast(Settings, request.app.state.settings)


async def get_current_user(
    token: Annotated[str, Depends(oauth2_scheme)],
    settings: Annotated[Settings, Depends(get_settings)],
    request: Request,
) -> User:
    try:
        user_id = decode_access_token(token, settings)
    except (jwt.InvalidTokenError, ValueError):
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED) from None
    database = cast(Database, request.app.state.database)
    async with database.sessions() as session:
        user = await session.scalar(select(User).where(User.id == user_id, User.active.is_(True)))
    if user is None:
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED)
    return user


def require_permission(permission: str):  # type: ignore[no-untyped-def]
    async def dependency(
        user: Annotated[User, Depends(get_current_user)],
        request: Request,
    ) -> User:
        database = cast(Database, request.app.state.database)
        async with database.sessions() as session:
            directly_granted = await session.scalar(
                select(Permission.key)
                .join(RolePermission, RolePermission.permission_key == Permission.key)
                .join(UserRole, UserRole.role_id == RolePermission.role_id)
                .where(UserRole.user_id == user.id, Permission.key == permission)
                .limit(1)
            )
            group_granted = await session.scalar(
                select(Permission.key)
                .join(RolePermission, RolePermission.permission_key == Permission.key)
                .join(GroupRole, GroupRole.role_id == RolePermission.role_id)
                .join(GroupMembership, GroupMembership.group_id == GroupRole.group_id)
                .where(
                    GroupMembership.user_id == user.id,
                    Permission.key == permission,
                )
                .limit(1)
            )
        if directly_granted is None and group_granted is None:
            raise HTTPException(status_code=status.HTTP_403_FORBIDDEN)
        return user

    return dependency
