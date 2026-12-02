from typing import Annotated, Literal
from uuid import UUID

from fastapi import APIRouter, Depends, Query
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import delete, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.api.access import authorize_access_change, ensure_full_access_remains
from kosmoy_control_plane.api.dependencies import get_session, require_permission
from kosmoy_control_plane.api.helpers import conflict, not_found
from kosmoy_control_plane.api.pagination import DEFAULT_PER_PAGE, MAX_PER_PAGE, Page, fetch_page
from kosmoy_control_plane.db.models.identity import (
    Group,
    GroupRole,
    Permission,
    Role,
    RolePermission,
    User,
    UserRole,
)
from kosmoy_control_plane.repositories.control import get_by_id

router = APIRouter(prefix="/api/v1")
Strict = ConfigDict(extra="forbid")


class RoleWrite(BaseModel):
    model_config = Strict
    name: str = Field(min_length=1, max_length=128)
    description: str | None = Field(default=None, max_length=512)
    permissions: list[str] = Field(default_factory=list, max_length=256)


class RoleRead(RoleWrite):
    id: UUID


class RolePatch(BaseModel):
    model_config = Strict
    name: str | None = Field(default=None, min_length=1, max_length=128)
    description: str | None = Field(default=None, max_length=512)


class AssignmentWrite(BaseModel):
    model_config = Strict
    subject_type: Literal["user", "group"]
    subject_id: UUID


async def role_dto(session: AsyncSession, row: Role) -> RoleRead:
    keys = list(
        await session.scalars(
            select(RolePermission.permission_key)
            .where(RolePermission.role_id == row.id)
            .order_by(RolePermission.permission_key)
        )
    )
    return RoleRead(id=row.id, name=row.name, description=row.description, permissions=keys)


@router.get("/permissions", response_model=dict[str, str], tags=["roles"])
async def permissions(
    _: Annotated[User, Depends(require_permission("roles.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> dict[str, str]:
    rows = (
        await session.execute(
            select(Permission.key, Permission.description).order_by(Permission.key)
        )
    ).all()
    return {key: description for key, description in rows}


@router.get("/roles", response_model=Page[RoleRead], tags=["roles"])
async def roles_list(
    _: Annotated[User, Depends(require_permission("roles.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
    page: Annotated[int, Query(ge=1)] = 1,
    per_page: Annotated[int, Query(ge=1, le=MAX_PER_PAGE)] = DEFAULT_PER_PAGE,
) -> Page[RoleRead]:
    stmt = select(Role).order_by(Role.id)
    rows, total, pages = await fetch_page(session, stmt, page, per_page)
    return Page(
        page=page, pages=pages, items=total, data=[await role_dto(session, row) for row in rows]
    )


@router.post("/roles", response_model=RoleRead, status_code=201, tags=["roles"])
async def roles_create(
    body: RoleWrite,
    actor: Annotated[User, Depends(require_permission("roles.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> RoleRead:
    try:
        async with session.begin():
            known = set(
                await session.scalars(
                    select(Permission.key).where(Permission.key.in_(body.permissions))
                )
            )
            if known != set(body.permissions):
                raise not_found()
            await authorize_access_change(session, actor, permissions=known)
            row = Role(name=body.name, description=body.description)
            session.add(row)
            await session.flush()
            session.add_all([RolePermission(role_id=row.id, permission_key=key) for key in known])
    except IntegrityError:
        raise conflict() from None
    return await role_dto(session, row)


@router.get("/roles/{role_id}", response_model=RoleRead, tags=["roles"])
async def roles_get(
    role_id: UUID,
    _: Annotated[User, Depends(require_permission("roles.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> RoleRead:
    row = await get_by_id(session, Role, role_id)
    if row is None:
        raise not_found()
    return await role_dto(session, row)


@router.patch("/roles/{role_id}", response_model=RoleRead, tags=["roles"])
async def roles_patch(
    role_id: UUID,
    body: RolePatch,
    _: Annotated[User, Depends(require_permission("roles.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> RoleRead:
    row = await get_by_id(session, Role, role_id)
    if row is None:
        raise not_found()
    if body.name is not None:
        row.name = body.name
    if "description" in body.model_fields_set:
        row.description = body.description
    try:
        await session.commit()
    except IntegrityError:
        await session.rollback()
        raise conflict() from None
    return await role_dto(session, row)


@router.delete("/roles/{role_id}", status_code=204, tags=["roles"])
async def roles_delete(
    role_id: UUID,
    actor: Annotated[User, Depends(require_permission("roles.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> None:
    await authorize_access_change(session, actor, roles=[role_id])
    result = await session.execute(delete(Role).where(Role.id == role_id))
    if result.rowcount == 0:  # type: ignore[attr-defined]
        raise not_found()
    await ensure_full_access_remains(session)
    await session.commit()


@router.put("/roles/{role_id}/permissions", response_model=RoleRead, tags=["roles"])
async def roles_permissions(
    role_id: UUID,
    body: list[str],
    actor: Annotated[User, Depends(require_permission("roles.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> RoleRead:
    async with session.begin():
        # Order the role lookup after concurrent access mutations/deletions.
        await authorize_access_change(session, actor, roles=[role_id])
        row = await get_by_id(session, Role, role_id)
        if row is None:
            raise not_found()
        known = set(await session.scalars(select(Permission.key).where(Permission.key.in_(body))))
        if known != set(body):
            raise not_found()
        await authorize_access_change(session, actor, permissions=known, roles=[role_id])
        await session.execute(delete(RolePermission).where(RolePermission.role_id == role_id))
        session.add_all([RolePermission(role_id=role_id, permission_key=key) for key in known])
        await ensure_full_access_remains(session)
    return await role_dto(session, row)


def assigned_users(body: AssignmentWrite) -> list[UUID]:
    """A user subject is acted on; a group's members only gain or lose the role."""
    return [body.subject_id] if body.subject_type == "user" else []


@router.put("/roles/{role_id}/assignments", status_code=204, tags=["roles"])
async def roles_assignments_put(
    role_id: UUID,
    body: AssignmentWrite,
    actor: Annotated[User, Depends(require_permission("roles.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> None:
    async with session.begin():
        await authorize_access_change(session, actor, roles=[role_id], users=assigned_users(body))
        if await get_by_id(session, Role, role_id) is None:
            raise not_found()
        if body.subject_type == "user":
            if await get_by_id(session, User, body.subject_id) is None:
                raise not_found()
            if await session.get(UserRole, (body.subject_id, role_id)) is None:
                session.add(UserRole(user_id=body.subject_id, role_id=role_id))
        else:
            if await get_by_id(session, Group, body.subject_id) is None:
                raise not_found()
            if await session.get(GroupRole, (body.subject_id, role_id)) is None:
                session.add(GroupRole(group_id=body.subject_id, role_id=role_id))


@router.delete("/roles/{role_id}/assignments", status_code=204, tags=["roles"])
async def roles_assignments_delete(
    role_id: UUID,
    body: AssignmentWrite,
    actor: Annotated[User, Depends(require_permission("roles.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> None:
    await authorize_access_change(session, actor, roles=[role_id], users=assigned_users(body))
    if await get_by_id(session, Role, role_id) is None:
        raise not_found()
    association = UserRole if body.subject_type == "user" else GroupRole
    subject_column = UserRole.user_id if body.subject_type == "user" else GroupRole.group_id
    await session.execute(
        delete(association).where(subject_column == body.subject_id, association.role_id == role_id)
    )
    await ensure_full_access_remains(session)
    await session.commit()
