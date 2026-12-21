from datetime import datetime
from typing import Annotated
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
from kosmoy_control_plane.db.models.identity import Group, GroupMembership, User
from kosmoy_control_plane.repositories.control import get_by_id

router = APIRouter(prefix="/api/v1")
Strict = ConfigDict(extra="forbid")


class GroupWrite(BaseModel):
    model_config = Strict
    name: str = Field(min_length=1, max_length=256)


class GroupRead(BaseModel):
    id: UUID
    name: str
    created_at: datetime
    user_ids: list[UUID]


async def group_dto(session: AsyncSession, row: Group) -> GroupRead:
    user_ids = list(
        await session.scalars(
            select(GroupMembership.user_id)
            .where(GroupMembership.group_id == row.id)
            .order_by(GroupMembership.user_id)
        )
    )
    return GroupRead(id=row.id, name=row.name, created_at=row.created_at, user_ids=user_ids)


@router.get("/groups", response_model=Page[GroupRead], tags=["groups"])
async def groups_list(
    _: Annotated[User, Depends(require_permission("roles.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
    page: Annotated[int, Query(ge=1)] = 1,
    per_page: Annotated[int, Query(ge=1, le=MAX_PER_PAGE)] = DEFAULT_PER_PAGE,
) -> Page[GroupRead]:
    stmt = select(Group).order_by(Group.id)
    rows, total, pages = await fetch_page(session, stmt, page, per_page)
    return Page(
        page=page, pages=pages, items=total, data=[await group_dto(session, row) for row in rows]
    )


@router.post("/groups", response_model=GroupRead, status_code=201, tags=["groups"])
async def groups_create(
    body: GroupWrite,
    _: Annotated[User, Depends(require_permission("roles.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> GroupRead:
    row = Group(name=body.name)
    try:
        session.add(row)
        await session.commit()
    except IntegrityError:
        await session.rollback()
        raise conflict() from None
    return await group_dto(session, row)


@router.get("/groups/{group_id}", response_model=GroupRead, tags=["groups"])
async def groups_get(
    group_id: UUID,
    _: Annotated[User, Depends(require_permission("roles.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> GroupRead:
    row = await get_by_id(session, Group, group_id)
    if row is None:
        raise not_found()
    return await group_dto(session, row)


@router.patch("/groups/{group_id}", response_model=GroupRead, tags=["groups"])
async def groups_patch(
    group_id: UUID,
    body: GroupWrite,
    _: Annotated[User, Depends(require_permission("roles.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> GroupRead:
    row = await get_by_id(session, Group, group_id)
    if row is None:
        raise not_found()
    row.name = body.name
    try:
        await session.commit()
    except IntegrityError:
        await session.rollback()
        raise conflict() from None
    return await group_dto(session, row)


@router.delete("/groups/{group_id}", status_code=204, tags=["groups"])
async def groups_delete(
    group_id: UUID,
    actor: Annotated[User, Depends(require_permission("roles.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> None:
    await authorize_access_change(session, actor, groups=[group_id])
    result = await session.execute(delete(Group).where(Group.id == group_id))
    if result.rowcount == 0:  # type: ignore[attr-defined]
        raise not_found()
    await ensure_full_access_remains(session)
    await session.commit()


@router.put("/groups/{group_id}/users/{user_id}", status_code=204, tags=["groups"])
async def groups_membership_put(
    group_id: UUID,
    user_id: UUID,
    actor: Annotated[User, Depends(require_permission("roles.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> None:
    async with session.begin():
        await authorize_access_change(session, actor, groups=[group_id], users=[user_id])
        if (
            await get_by_id(session, Group, group_id) is None
            or await get_by_id(session, User, user_id) is None
        ):
            raise not_found()
        if await session.get(GroupMembership, (group_id, user_id)) is None:
            session.add(GroupMembership(group_id=group_id, user_id=user_id))


@router.delete("/groups/{group_id}/users/{user_id}", status_code=204, tags=["groups"])
async def groups_membership_delete(
    group_id: UUID,
    user_id: UUID,
    actor: Annotated[User, Depends(require_permission("roles.manage"))],
    session: Annotated[AsyncSession, Depends(get_session)],
) -> None:
    await authorize_access_change(session, actor, groups=[group_id], users=[user_id])
    if await get_by_id(session, Group, group_id) is None:
        raise not_found()
    result = await session.execute(
        delete(GroupMembership).where(
            GroupMembership.group_id == group_id, GroupMembership.user_id == user_id
        )
    )
    if result.rowcount == 0:  # type: ignore[attr-defined]
        raise not_found()
    await ensure_full_access_remains(session)
    await session.commit()
