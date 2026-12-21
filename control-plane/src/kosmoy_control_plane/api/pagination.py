from typing import Any

from pydantic import BaseModel
from sqlalchemy import Select, func, select
from sqlalchemy.ext.asyncio import AsyncSession

DEFAULT_PER_PAGE = 10
MAX_PER_PAGE = 100


class Page[T](BaseModel):
    """Offset-paginated envelope shared by every entity list endpoint.

    `items` is the total row count across all pages; `pages` the derived
    page count; `data` the current page's rows.
    """

    page: int
    pages: int
    items: int
    data: list[T]


async def fetch_page[Entity](
    session: AsyncSession,
    stmt: Select[tuple[Entity]],
    page: int,
    per_page: int,
    distinct_id: Any | None = None,
) -> tuple[list[Entity], int, int]:
    """Execute `stmt` against one offset page and return (rows, total, pages).

    The total count runs over the same filtered statement (wrapped as a
    subquery) so joins and WHERE clauses are counted exactly as they are
    paginated. When `distinct_id` is given (a statement joined to other tables
    may duplicate entity rows) the count is `SELECT DISTINCT <id>` instead —
    this also avoids Postgres DISTINCT over JSON/bytea columns.
    """
    if distinct_id is not None:
        count_stmt = stmt.with_only_columns(distinct_id).distinct()
        total = await session.scalar(select(func.count()).select_from(count_stmt.subquery())) or 0
    else:
        total = (
            await session.scalar(select(func.count()).select_from(stmt.order_by(None).subquery()))
            or 0
        )
    rows = list(await session.scalars(stmt.offset((page - 1) * per_page).limit(per_page)))
    pages = (total + per_page - 1) // per_page
    return rows, total, pages
