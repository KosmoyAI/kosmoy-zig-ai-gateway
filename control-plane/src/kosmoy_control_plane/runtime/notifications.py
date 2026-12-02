import asyncio
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

import asyncpg  # type: ignore[import-untyped]

RUNTIME_CHANNEL = "kosmoy_runtime_changed"


class RuntimeNotifications:
    def __init__(self, database_url: str) -> None:
        parsed = urlsplit(database_url.replace("postgresql+asyncpg://", "postgresql://", 1))
        query = [
            ("sslmode" if key == "ssl" else key, value) for key, value in parse_qsl(parsed.query)
        ]
        self._database_url = urlunsplit(parsed._replace(query=urlencode(query)))
        self._condition = asyncio.Condition()
        self._connection: asyncpg.Connection | None = None

    async def start(self) -> None:
        connection = await asyncpg.connect(self._database_url)
        await connection.add_listener(RUNTIME_CHANNEL, self._on_notification)
        self._connection = connection

    async def close(self) -> None:
        if self._connection is not None:
            await self._connection.close()
            self._connection = None

    async def wait(self) -> None:
        async with self._condition:
            try:
                async with asyncio.timeout(30.0):
                    await self._condition.wait()
            except TimeoutError:
                pass

    def _on_notification(
        self,
        connection: asyncpg.Connection,
        process_id: int,
        channel: str,
        payload: str,
    ) -> None:
        del connection, process_id, channel, payload
        asyncio.create_task(self._notify_waiters())

    async def _notify_waiters(self) -> None:
        async with self._condition:
            self._condition.notify_all()


def notification_sql(revision: int) -> tuple[str, dict[str, str]]:
    return (
        f"SELECT pg_notify('{RUNTIME_CHANNEL}', :revision)",
        {"revision": str(revision)},
    )
