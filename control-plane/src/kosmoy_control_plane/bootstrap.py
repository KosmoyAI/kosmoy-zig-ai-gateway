from sqlalchemy import select

from kosmoy_control_plane.config import Settings
from kosmoy_control_plane.db.models.identity import Permission, Role, RolePermission, User, UserRole
from kosmoy_control_plane.db.session import Database
from kosmoy_control_plane.security.passwords import hash_password
from kosmoy_control_plane.security.permissions import PERMISSIONS


async def initialize_application(database: Database, settings: Settings) -> None:
    async with database.sessions.begin() as session:
        existing_permissions = set(await session.scalars(select(Permission.key)))
        for key, description in PERMISSIONS.items():
            if key not in existing_permissions:
                session.add(Permission(key=key, description=description))

        role = await session.scalar(select(Role).where(Role.name == "Administrator"))
        if role is None:
            role = Role(name="Administrator", description="Full system access")
            session.add(role)
            await session.flush()
        existing_role_permissions = set(
            await session.scalars(
                select(RolePermission.permission_key).where(RolePermission.role_id == role.id)
            )
        )
        for key in PERMISSIONS:
            if key not in existing_role_permissions:
                session.add(RolePermission(role_id=role.id, permission_key=key))

        user = await session.scalar(select(User).where(User.username == "administrator"))
        if user is None:
            user = User(
                username="administrator",
                display_name="Administrator",
                password_hash=await hash_password(settings.bootstrap_password.get_secret_value()),
                active=True,
            )
            session.add(user)
            await session.flush()
            session.add(UserRole(user_id=user.id, role_id=role.id))
