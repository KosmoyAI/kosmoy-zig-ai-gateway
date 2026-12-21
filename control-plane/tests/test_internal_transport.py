import asyncio
from datetime import UTC, datetime
from uuid import UUID, uuid4

import httpx
import pytest
from sqlalchemy import func, select

from kosmoy_control_plane.db.models.usage import UsageChargeLine, UsageDimension, UsageEvent
from kosmoy_control_plane.db.session import Database

SYNC_HEADERS = {"Authorization": "Bearer test-runtime-token-value-32bytes"}


@pytest.mark.asyncio
async def test_runtime_mutation_wakes_event_wait(
    api_client: httpx.AsyncClient, admin_headers: dict[str, str]
) -> None:
    wait = asyncio.create_task(
        api_client.get("/internal/v1/runtime-events?after=1", headers=SYNC_HEADERS)
    )
    await asyncio.sleep(0.05)

    mutation = await api_client.post(
        "/api/v1/providers",
        headers=admin_headers,
        json={
            "name": "notification-provider",
            "kind": "openai",
            "config": {"api_key": "test-key", "base_url": "https://provider.example/v1"},
            "active": True,
        },
    )
    assert mutation.status_code == 201

    event = await asyncio.wait_for(wait, 2.0)
    assert event.status_code == 200
    assert event.json() == {"revision": 2}


@pytest.mark.asyncio
async def test_usage_response_means_event_is_durable(
    api_client: httpx.AsyncClient, clean_database: Database
) -> None:
    event_id = uuid4()
    response = await api_client.post(
        "/internal/v1/usage-events",
        headers=SYNC_HEADERS,
        json={
            "events": [
                {
                    "schema_version": 2,
                    "event_id": str(event_id),
                    "process_instance_id": str(uuid4()),
                    "request_sequence": 1,
                    "requested_at": datetime.now(UTC).isoformat(),
                    "gateway_id": "gateway",
                    "credential_id": "credential",
                    "outcome": "ok",
                    "streaming": False,
                    "downstream_status": 200,
                    "upstream_status": 200,
                    "request_bytes": 10,
                    "response_bytes": 20,
                }
            ]
        },
    )

    assert response.status_code == 202
    assert response.json() == {"accepted": 1, "rejected": 0}
    async with clean_database.sessions() as session:
        assert await session.scalar(select(UsageEvent).where(UsageEvent.event_id == event_id))


@pytest.mark.asyncio
async def test_usage_response_accepts_duplicate_events(
    api_client: httpx.AsyncClient, clean_database: Database
) -> None:
    event_id = uuid4()
    event = {
        "schema_version": 2,
        "event_id": str(event_id),
        "process_instance_id": str(uuid4()),
        "request_sequence": 1,
        "requested_at": datetime.now(UTC).isoformat(),
        "gateway_id": "gateway",
        "credential_id": "credential",
        "outcome": "ok",
        "streaming": False,
        "request_bytes": 10,
        "response_bytes": 20,
    }
    response = await api_client.post(
        "/internal/v1/usage-events",
        headers=SYNC_HEADERS,
        json={"events": [event, event]},
    )

    assert response.status_code == 202
    assert response.json() == {"accepted": 2, "rejected": 0}
    async with clean_database.sessions() as session:
        assert await session.scalar(select(UsageEvent).where(UsageEvent.event_id == event_id))


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("method", "path"),
    [
        ("GET", "/internal/v1/runtime-snapshot"),
        ("GET", "/internal/v1/runtime-events?after=0"),
        ("POST", "/internal/v1/usage-events"),
    ],
)
async def test_non_ascii_runtime_authorization_is_unauthorized(
    api_client: httpx.AsyncClient, method: str, path: str
) -> None:
    for value in ("Bearer é", "Bearer test-runtime-token-value-32bytesé"):
        response = await api_client.request(
            method, path, headers={b"Authorization": value.encode("latin-1")}, json={}
        )
        assert response.status_code == 401


def usage_event(**fields: object) -> dict[str, object]:
    return {
        "schema_version": 2,
        "event_id": str(uuid4()),
        "process_instance_id": str(uuid4()),
        "request_sequence": 1,
        "requested_at": datetime.now(UTC).isoformat(),
        "gateway_id": "gateway",
        "outcome": "ok",
        "streaming": False,
        "request_bytes": 10,
        "response_bytes": 20,
    } | fields


@pytest.mark.asyncio
async def test_invalid_usage_records_do_not_fail_the_batch(
    api_client: httpx.AsyncClient, clean_database: Database
) -> None:
    good = usage_event()
    invalid = [
        usage_event(request_sequence=2**63),
        usage_event(prompt_tokens=2**63),
        usage_event(response_bytes=-1),
        usage_event(provider_reported_cost="10000000000"),
        usage_event(provider_reported_cost="9999999999.99999999999"),
        usage_event(provider_reported_total="100000000000000"),
        {key: value for key, value in usage_event().items() if key != "outcome"},
    ]

    response = await api_client.post(
        "/internal/v1/usage-events", headers=SYNC_HEADERS, json={"events": [good, *invalid]}
    )

    assert response.status_code == 202
    assert response.json() == {"accepted": 1, "rejected": len(invalid)}
    async with clean_database.sessions() as session:
        assert await session.scalar(select(UsageEvent.event_id)) == UUID(str(good["event_id"]))
        assert await session.scalar(select(func.count()).select_from(UsageEvent)) == 1


@pytest.mark.asyncio
@pytest.mark.parametrize(
    ("rate", "ordinary_cost", "costly_quantity"),
    [("1000", 2, 10**17), ("9999999999.99999999", 20000000, 10**18 - 1)],
)
async def test_unrepresentable_usage_is_stored_unpriced(
    api_client: httpx.AsyncClient,
    admin_headers: dict[str, str],
    clean_database: Database,
    rate: str,
    ordinary_cost: int,
    costly_quantity: int,
) -> None:
    provider = await api_client.post(
        "/api/v1/providers",
        headers=admin_headers,
        json={
            "name": "priced",
            "kind": "openai_compatible",
            "config": {"api_key": "test-key", "base_url": "https://provider.example/v1"},
        },
    )
    dialect = "openai_chat.v1"
    model = await api_client.post(
        "/api/v1/models",
        headers=admin_headers,
        json={
            "name": "priced",
            "remotes": [
                {
                    "provider_account_id": provider.json()["id"],
                    "upstream_model": "upstream",
                    "position": 0,
                    "api_surface": "openai_chat",
                    "usage_dialect": dialect,
                    "pricing_calculator": dialect,
                }
            ],
        },
    )
    remote_id = model.json()["remotes"][0]["id"]
    policy = await api_client.post(
        f"/api/v1/model-remotes/{remote_id}/pricing-policies",
        headers=admin_headers,
        json={
            "valid_from": "2020-01-01T00:00:00Z",
            "config": {
                "calculator": dialect,
                "input_per_million": rate,
                "cached_input_per_million": "0",
                "output_per_million": rate,
            },
        },
    )
    assert policy.status_code == 201, policy.text
    identity = {
        "model_remote_id": remote_id,
        "provider_kind": "openai_compatible",
        "api_surface": "openai_chat",
        "usage_dialect": dialect,
        "pricing_calculator": dialect,
        "usage_status": "complete",
    }
    # Beyond NUMERIC(24, 6); a charge beyond NUMERIC(20, 10); an ordinary one.
    too_many_tokens = usage_event(**identity, raw_usage={"prompt_tokens": 10**19})
    too_costly = usage_event(**identity, raw_usage={"prompt_tokens": costly_quantity})
    ordinary = usage_event(**identity, raw_usage={"prompt_tokens": 1000, "completion_tokens": 1000})

    response = await api_client.post(
        "/internal/v1/usage-events",
        headers=SYNC_HEADERS,
        json={"events": [too_many_tokens, too_costly, ordinary]},
    )

    assert response.status_code == 202
    assert response.json() == {"accepted": 3, "rejected": 0}
    async with clean_database.sessions() as session:

        async def stored(event: dict[str, object]) -> tuple[str, object, int, int]:
            event_id = UUID(str(event["event_id"]))
            row = await session.get(UsageEvent, event_id)
            assert row is not None
            dimensions = await session.scalar(
                select(func.count()).where(UsageDimension.event_id == event_id)
            )
            charges = await session.scalar(
                select(func.count()).where(UsageChargeLine.event_id == event_id)
            )
            return row.calculation_status, row.calculated_cost, dimensions or 0, charges or 0

        assert await stored(too_many_tokens) == ("not_priced", None, 0, 0)
        assert await stored(too_costly) == ("not_priced", None, 1, 0)
        assert await stored(ordinary) == ("calculated", ordinary_cost, 2, 2)
