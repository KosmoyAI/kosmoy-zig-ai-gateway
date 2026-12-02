from uuid import UUID

from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.db.base import Base


async def get_by_id[Entity: Base](
    session: AsyncSession, model: type[Entity], entity_id: UUID
) -> Entity | None:
    return await session.get(model, entity_id)
