"""The one rule for changes to who holds which permission.

users.manage and roles.manage decide access, so on their own they would be
paths to every permission. A change to users, roles or groups is therefore
allowed only when the actor already holds every permission it involves: the
permissions it grants or takes away, and those of every user it acts on.
Separately, at least one active user always keeps every permission, so access
control cannot lock itself out.
"""

from collections.abc import Iterable
from uuid import UUID

from fastapi import HTTPException, status
from sqlalchemy import Subquery, func, select, union
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.db.models.identity import (
    GroupMembership,
    GroupRole,
    Permission,
    RolePermission,
    User,
    UserRole,
)

# Serializes access changes so the checks below see each other's results.
_ACCESS_LOCK = 0x6B6F736D6F79


def _grants() -> Subquery:
    """(user_id, permission_key) for every permission a user holds, directly or by group."""
    direct = select(UserRole.user_id, RolePermission.permission_key).join(
        RolePermission, RolePermission.role_id == UserRole.role_id
    )
    by_group = (
        select(GroupMembership.user_id, RolePermission.permission_key)
        .join(GroupRole, GroupRole.group_id == GroupMembership.group_id)
        .join(RolePermission, RolePermission.role_id == GroupRole.role_id)
    )
    return union(direct, by_group).subquery()


async def user_permissions(session: AsyncSession, user_id: UUID) -> set[str]:
    grants = _grants()
    return set(
        await session.scalars(select(grants.c.permission_key).where(grants.c.user_id == user_id))
    )


async def role_permissions(session: AsyncSession, role_ids: Iterable[UUID]) -> set[str]:
    return set(
        await session.scalars(
            select(RolePermission.permission_key).where(RolePermission.role_id.in_(list(role_ids)))
        )
    )


async def group_permissions(session: AsyncSession, group_id: UUID) -> set[str]:
    return set(
        await session.scalars(
            select(RolePermission.permission_key)
            .join(GroupRole, GroupRole.role_id == RolePermission.role_id)
            .where(GroupRole.group_id == group_id)
        )
    )


async def authorize_access_change(
    session: AsyncSession,
    actor: User,
    *,
    permissions: Iterable[str] = (),
    roles: Iterable[UUID] = (),
    groups: Iterable[UUID] = (),
    users: Iterable[UUID] = (),
) -> None:
    """Allow a change only if ``actor`` holds every permission it involves.

    Those are ``permissions`` plus the permissions of ``roles`` and ``groups``
    (granted or taken away) and of ``users`` (acted on). Call it before reading
    the grants the change depends on: it takes the lock that orders access
    changes, so neither this check nor ``ensure_full_access_remains`` races
    another change.
    """
    await session.execute(select(func.pg_advisory_xact_lock(_ACCESS_LOCK)))
    involved = set(permissions) | await role_permissions(session, roles)
    for group_id in groups:
        involved |= await group_permissions(session, group_id)
    for user_id in users:
        involved |= await user_permissions(session, user_id)
    if not involved <= await user_permissions(session, actor.id):
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="access changes may only involve permissions you hold",
        )


async def ensure_full_access_remains(session: AsyncSession) -> None:
    """Refuse a change that leaves no active user holding every permission."""
    await session.flush()
    grants = _grants()
    every_permission = select(func.count()).select_from(Permission).scalar_subquery()
    holder = await session.scalar(
        select(User.id)
        .join(grants, grants.c.user_id == User.id)
        .where(User.active.is_(True))
        .group_by(User.id)
        .having(func.count(func.distinct(grants.c.permission_key)) == every_permission)
        .limit(1)
    )
    if holder is None:
        raise HTTPException(
            status_code=status.HTTP_409_CONFLICT,
            detail="at least one active user must keep every permission",
        )
