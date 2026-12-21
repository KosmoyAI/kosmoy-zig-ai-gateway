from collections.abc import Awaitable, Callable
from datetime import UTC, datetime
from uuid import UUID, uuid4

from sqlalchemy import select, text
from sqlalchemy.ext.asyncio import AsyncSession

from kosmoy_control_plane.db.models.runtime import RuntimeOutbox, RuntimeState
from kosmoy_control_plane.runtime.notifications import notification_sql


async def mutate_runtime(
    session: AsyncSession,
    kind: str,
    resource_id: UUID | None,
    operation: Callable[[], Awaitable[None]],
) -> int:
    """Run a configuration mutation and its revision notification atomically.

    The runtime state row lock serializes every runtime write. ``operation`` runs
    under it and must re-read the rows it changes or validates (see
    ``reload_for_update``): rows the caller resolved earlier may be stale.
    """
    # Callers may have resolved the target in a read-only autobegin transaction.
    # Close that read scope before opening the service-owned write transaction.
    if session.in_transaction():
        await session.commit()
    async with session.begin():
        state = await session.scalar(
            select(RuntimeState).where(RuntimeState.id == 1).with_for_update()
        )
        if state is None:
            raise RuntimeError("runtime state is not initialized")
        await operation()
        state.revision += 1
        now = datetime.now(UTC)
        session.add(
            RuntimeOutbox(
                event_id=uuid4(),
                revision=state.revision,
                resource_kind=kind,
                resource_id=resource_id,
                published_at=now,
                publish_attempts=1,
            )
        )
        sql, params = notification_sql(state.revision)
        await session.execute(text(sql), params)
    return state.revision
