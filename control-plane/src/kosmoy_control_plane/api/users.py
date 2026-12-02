from datetime import UTC, datetime
from typing import Annotated
from uuid import UUID

from fastapi import APIRouter, Depends, Query
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import delete, select, update
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.api.access import authorize_access_change, ensure_full_access_remains
from kosmoy_control_plane.api.dependencies import get_session, require_permission
from kosmoy_control_plane.api.helpers import conflict, not_found
from kosmoy_control_plane.api.pagination import DEFAULT_PER_PAGE, MAX_PER_PAGE, Page, fetch_page
from kosmoy_control_plane.db.models.identity import RefreshToken, Role, User, UserRole
from kosmoy_control_plane.repositories.control import get_by_id
from kosmoy_control_plane.security.passwords import hash_password

router = APIRouter(prefix="/api/v1")
Strict = ConfigDict(extra="forbid")


class UserWrite(BaseModel):
    model_config = Strict
    username: str = Field(min_length=1, max_length=64, pattern=r"^[a-z0-9._-]+$")
    display_name: str | None = Field(default=None, max_length=256)
    password: str = Field(min_length=12, max_length=1024)
    active: bool = True
    role_ids: list[UUID] = Field(default_factory=list, max_length=256)


class UserPatch(BaseModel):
    model_config = Strict
    display_name: str | None = Field(default=None, max_length=256)
    active: bool | None = None
    role_ids: list[UUID] | None = Field(default=None, max_length=256)


class UserRead(BaseModel):
    id: UUID
    username: str
    display_name: str | None
    active: bool
    role_ids: list[UUID]


class PasswordWrite(BaseModel):
    model_config = Strict
    password: str = Field(min_length=12, max_length=1024)


async def user_dto(session: AsyncSession, row: User) -> UserRead:
    roles = list(await session.scalars(select(UserRole.role_id).where(UserRole.user_id == row.id)))
    return UserRead(
        id=row.id,
        username=row.username,
        display_name=row.display_name,
        active=row.active,
        role_ids=roles,
    )


@router.get("/users", response_model=Page[UserRead], tags=["users"])
async def users_list(
    _: Annotated[User, Depends(require_permission("users.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
    page: Annotated[int, Query(ge=1)] = 1,
    per_page: Annotated[int, Query(ge=1, le=MAX_PER_PAGE)] = DEFAULT_PER_PAGE,
) -> Page[UserRead]:
    stmt = select(User).order_by(User.id)
    rows, total, pages = await fetch_page(session, stmt, page, per_page)
    return Page(
        page=page, pages=pages, items=total, data=[await user_dto(session, row) for row in rows]
    )


@router.post("/users", response_model=UserRead, status_code=201, tags=["users"])
async def users_create(
    body: UserWrite,
    actor: Annotated[User, Depends(require_permission("users.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> UserRead:
    password_hash = await hash_password(body.password)
    try:
        async with session.begin():
            await authorize_access_change(session, actor, roles=body.role_ids)
            if len(set(body.role_ids)) != len(body.role_ids) or len(
                list(await session.scalars(select(Role.id).where(Role.id.in_(body.role_ids))))
            ) != len(body.role_ids):
                raise not_found()
            row = User(
                username=body.username.lower(),
                display_name=body.display_name,
                password_hash=password_hash,
                active=body.active,
            )
            session.add(row)
            await session.flush()
            session.add_all([UserRole(user_id=row.id, role_id=value) for value in body.role_ids])
    except IntegrityError:
        raise conflict() from None
    return await user_dto(session, row)


@router.get("/users/{user_id}", response_model=UserRead, tags=["users"])
async def users_get(
    user_id: UUID,
    _: Annotated[User, Depends(require_permission("users.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> UserRead:
    row = await get_by_id(session, User, user_id)
    if row is None:
        raise not_found()
    return await user_dto(session, row)


@router.patch("/users/{user_id}", response_model=UserRead, tags=["users"])
async def users_patch(
    user_id: UUID,
    body: UserPatch,
    actor: Annotated[User, Depends(require_permission("users.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> UserRead:
    async with session.begin():
        await authorize_access_change(session, actor, roles=body.role_ids or (), users=[user_id])
        row = await session.scalar(select(User).where(User.id == user_id).with_for_update())
        if row is None:
            raise not_found()
        if "display_name" in body.model_fields_set:
            row.display_name = body.display_name
        if body.active is not None:
            row.active = body.active
        if body.role_ids is not None:
            if len(set(body.role_ids)) != len(body.role_ids) or len(
                list(await session.scalars(select(Role.id).where(Role.id.in_(body.role_ids))))
            ) != len(body.role_ids):
                raise not_found()
            await session.execute(delete(UserRole).where(UserRole.user_id == row.id))
            session.add_all([UserRole(user_id=row.id, role_id=value) for value in body.role_ids])
        if body.active is False or body.role_ids is not None:
            await ensure_full_access_remains(session)
    return await user_dto(session, row)


@router.delete("/users/{user_id}", status_code=204, tags=["users"])
async def users_delete(
    user_id: UUID,
    actor: Annotated[User, Depends(require_permission("users.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> None:
    async with session.begin():
        await authorize_access_change(session, actor, users=[user_id])
        row = await session.scalar(select(User).where(User.id == user_id).with_for_update())
        if row is None:
            raise not_found()
        row.active = False
        await ensure_full_access_remains(session)
        await session.execute(
            update(RefreshToken)
            .where(RefreshToken.user_id == user_id, RefreshToken.revoked_at.is_(None))
            .values(revoked_at=datetime.now(UTC))
        )


@router.put("/users/{user_id}/password", status_code=204, tags=["users"])
async def users_password(
    user_id: UUID,
    body: PasswordWrite,
    actor: Annotated[User, Depends(require_permission("users.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> None:
    password_hash = await hash_password(body.password)
    async with session.begin():
        await authorize_access_change(session, actor, users=[user_id])
        row = await session.scalar(select(User).where(User.id == user_id).with_for_update())
        if row is None:
            raise not_found()
        row.password_hash = password_hash
        await session.execute(
            update(RefreshToken)
            .where(RefreshToken.user_id == user_id, RefreshToken.revoked_at.is_(None))
            .values(revoked_at=datetime.now(UTC))
        )
