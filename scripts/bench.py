#!/usr/bin/env python3
"""Benchmark POST /chat/completions through the running compose stack.

    make bench        against the provider set in .env
    make bench-mock   against the Go mock provider of the compose `bench` profile

Everything the run needs is in .env at the repository root; .env.example
documents each value under "Benchmark":

  KOSMOY_BENCH_UPSTREAM           provider (default) or mock
  KOSMOY_BENCH_PROVIDER_BASE_URL  OpenAI-compatible API the gateway forwards to
  KOSMOY_BENCH_PROVIDER_API_KEY   key for that API, sent upstream by the gateway
  KOSMOY_BENCH_UPSTREAM_MODEL     model id exactly as the provider names it
  KOSMOY_BENCH_MOCK_*             mock latency profile and key
  KOSMOY_BENCH_*                  optional load shape

The run signs in to the control plane as the administrator, creates or updates
the bench provider, model and virtual gateway so they match the chosen upstream,
issues a fresh API key, loads the upstream directly with wrk as the baseline,
waits until the gateway serves the model, runs the same load through the
gateway, reads the usage the control plane recorded for the run window and
prints one summary. With the mock upstream the three provider values are not
needed: the run starts the mock-provider service, seeds a base URL on the
compose network that carries the KOSMOY_BENCH_MOCK_* delays, and removes the
container when done. `make bench-vs-litellm` adds a LiteLLM proxy and
`make bench-vs-bifrost` a Bifrost gateway from the same compose profile, each
configured for the same upstream and loaded with the same shape as an extra
column; KOSMOY_BENCH_COMPARE takes a comma-separated list of PROXIES entries
(`make bench-vs-all` and `make bench-mock-vs-all` run both), so another proxy
is one registry entry, one config writer and one compose service. wrk runs as
the `wrk` service of the same profile, once per pass on the compose network, so
every column takes the same path; KOSMOY_BENCH_WRK names a host command to run
instead. The summary is also written as JSON under gateway/bench/results/
(KOSMOY_BENCH_RESULTS_DIR); the proxies' generated config in .bench/ is removed
with them. Values in the process environment override .env, so
`KOSMOY_BENCH_DURATION=60s make bench` works. Standard library only.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import secrets
import shlex
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

from bench_support import ResourceSampler, invalid_reasons, manifest, probe, request_body

REPO_ROOT = Path(__file__).resolve().parent.parent
ENV_FILE = REPO_ROOT / ".env"
ENV_EXAMPLE = REPO_ROOT / ".env.example"
WRK_SCRIPT = REPO_ROOT / "gateway" / "bench" / "wrk_chat.lua"
BENCH_DIR = REPO_ROOT / ".bench"  # generated proxy config, removed when the run ends

PROVIDER_NAME = "bench-provider"
MODEL_NAME = "bench-model"
GATEWAY_NAME = "bench-gateway"
ADMIN_USERNAME = "administrator"

REQUIRED = {
    "KOSMOY_BENCH_PROVIDER_BASE_URL": "base URL of the OpenAI-compatible API the gateway forwards to",
    "KOSMOY_BENCH_PROVIDER_API_KEY": "API key for that provider",
    "KOSMOY_BENCH_UPSTREAM_MODEL": "model id exactly as the provider names it",
}
DEFAULTS = {
    "KOSMOY_BENCH_THREADS": "2",
    "KOSMOY_BENCH_CONNECTIONS": "8",
    "KOSMOY_BENCH_DURATION": "20s",
    "KOSMOY_BENCH_TIMEOUT": "30s",
    "KOSMOY_BENCH_STREAM": "false",
    "KOSMOY_BENCH_MAX_TOKENS": "1",
    "KOSMOY_BENCH_PROMPT_BYTES": "13",
    "KOSMOY_BENCH_USAGE_DIALECT": "openai_chat.v1",
    "KOSMOY_BENCH_USAGE_WAIT": "60s",
    "KOSMOY_BENCH_DIRECT": "true",
    "KOSMOY_BENCH_COMPARE": "",
    "KOSMOY_BENCH_ROUNDS": "1",
    "KOSMOY_BENCH_WARMUP": "3s",
    "KOSMOY_BENCH_UPSTREAM": "provider",
    "KOSMOY_BENCH_MOCK_HEAD_MS": "0",
    "KOSMOY_BENCH_MOCK_CHUNK_MS": "0",
    "KOSMOY_BENCH_RESULTS_DIR": "gateway/bench/results",
}
# The load generator: the `wrk` service of the compose `bench` profile, built
# from gateway/bench/ and run once per pass on the compose network, where the
# gateway and every proxy are reached by service name and container port.
WRK_SERVICE = "wrk"
WRK_SCRIPT_IN_CONTAINER = "/bench/wrk_chat.lua"
GATEWAY_NETWORK_URL = "http://gateway:8080"
# The Go mock provider of `make bench-mock` (KOSMOY_BENCH_UPSTREAM=mock): the
# compose service and its host name on the compose network, the published-port
# setting and the model id it echoes. The delays travel in the base URL the run
# seeds, so one container serves every profile.
MOCK = {
    "service": "mock-provider",
    "host": "mock-provider",
    "container_port": "18080",
    "port_setting": "MOCK_PROVIDER_PORT",
    "default_port": "18080",
    "model": "mock-chat",
}
# The mock has no rate limit, so the load defaults are higher than a real provider's.
MOCK_LOAD_DEFAULTS = {"KOSMOY_BENCH_THREADS": "4", "KOSMOY_BENCH_CONNECTIONS": "64"}
# One entry per comparison proxy: the compose service, the column title, the
# request path and model name clients send, the published-port setting, whether
# a worker count applies, and whether the proxy checks the key clients present.
PROXIES = {
    "litellm": {
        "service": "litellm",
        "title": "litellm proxy",
        "path": "/chat/completions",
        "model": MODEL_NAME,
        "port_setting": "LITELLM_PORT",
        "default_port": "4000",
        "container_port": "4000",
        "workers": True,
        "auth": True,
    },
    "litellm-rust": {
        "service": "litellm-rust",
        "title": "LiteLLM Rust standalone",
        "path": "/v1/chat/completions",
        "model": MODEL_NAME,
        "port_setting": "LITELLM_RUST_PORT",
        "default_port": "4001",
        "container_port": "4000",
        "workers": False,
        "auth": True,
    },
    "bifrost": {
        "service": "bifrost",
        "title": "bifrost gateway",
        "path": "/v1/chat/completions",  # /chat/completions without /v1 is a 405
        "model": f"{PROVIDER_NAME}/{MODEL_NAME}",  # explicit provider prefix routes deterministically
        "port_setting": "BIFROST_PORT",
        "default_port": "8090",
        "container_port": "8080",
        "workers": False,
        "auth": False,  # file-only mode has no inbound auth; the bearer is ignored
    },
}
USAGE_DIALECTS = ("openai_chat.v1", "deepseek_chat.v1", "openrouter_chat.v1")
READY_TIMEOUT_SECONDS = 90
HTTP_TIMEOUT_SECONDS = 60

# The gateway's own OpenAI-shaped errors (code, message) until it has adopted
# the bench snapshot: the new credential (401) or model (404) is still unknown.
# The message is matched too because an OpenAI provider uses the same codes,
# and a provider's error must fail the bench at once.
GATEWAY_CONVERGING_ERRORS = {
    401: ("invalid_api_key", "missing or invalid gateway credential"),
    404: ("model_not_found", "model not found"),
}

ENV: dict[str, str] = {}
CONTROL_PLANE_URL = ""
GATEWAY_URL = ""
MOCK_URL = ""


def log(message: str) -> None:
    print(f"[bench] {message}", flush=True)


def fail(message: str) -> None:
    print(f"[bench] error: {message}", file=sys.stderr, flush=True)
    sys.exit(1)


def env_hint(*names: str) -> str:
    return (
        f"Fix {', '.join(names)} in {ENV_FILE}; "
        f'{ENV_EXAMPLE.name} documents every value under "Benchmark".'
    )


# --- configuration -----------------------------------------------------------


def load_env_file() -> dict[str, str]:
    if not ENV_FILE.is_file():
        fail(f"{ENV_FILE} does not exist. Run `make up` first: it creates .env from .env.example.")
    # Let the same dotenv parser as the stack handle quotes, inline comments
    # and interpolation. Capture this privately: it contains credentials.
    result = subprocess.run(compose_command() + ["config", "--environment"],
                            cwd=REPO_ROOT, capture_output=True, text=True)
    if result.returncode:
        fail("Compose could not resolve .env; run `docker compose config --quiet`")
    return dict(line.split("=", 1) for line in result.stdout.splitlines() if "=" in line)


def setting(name: str, default: str | None = None) -> str | None:
    return os.environ.get(name) or ENV.get(name) or default


def mock_upstream_values() -> dict[str, str]:
    """The three provider values for the mock: a base URL on the compose network
    that carries the delays, the key the mock requires (any key when it requires
    none) and the model id it echoes."""
    delays = {}
    for name in ("KOSMOY_BENCH_MOCK_HEAD_MS", "KOSMOY_BENCH_MOCK_CHUNK_MS"):
        value = setting(name, DEFAULTS[name]) or DEFAULTS[name]
        if not re.fullmatch(r"0|[1-9][0-9]*", value):
            fail(f"{name}={value!r} must be a whole number of milliseconds. {env_hint(name)}")
        delays[name] = value
    base_url = f"http://{MOCK['host']}:{MOCK['container_port']}"
    if any(value != "0" for value in delays.values()):
        base_url += f"/delay/{delays['KOSMOY_BENCH_MOCK_HEAD_MS']}/{delays['KOSMOY_BENCH_MOCK_CHUNK_MS']}"
    return {
        "KOSMOY_BENCH_PROVIDER_BASE_URL": base_url + "/v1",
        "KOSMOY_BENCH_PROVIDER_API_KEY": setting("KOSMOY_BENCH_MOCK_API_KEY") or "mock",
        "KOSMOY_BENCH_UPSTREAM_MODEL": MOCK["model"],
    }


def bench_settings() -> dict[str, str]:
    upstream = (setting("KOSMOY_BENCH_UPSTREAM", DEFAULTS["KOSMOY_BENCH_UPSTREAM"]) or "").lower()
    if upstream not in ("provider", "mock"):
        fail(
            f"KOSMOY_BENCH_UPSTREAM={upstream!r} must be provider or mock. "
            + env_hint("KOSMOY_BENCH_UPSTREAM")
        )
    if upstream == "mock":
        values = mock_upstream_values()
        defaults = {**DEFAULTS, **MOCK_LOAD_DEFAULTS}
    else:
        missing = [name for name in REQUIRED if not setting(name)]
        if missing:
            lines = [f"{ENV_FILE.name} does not set the benchmark provider:"]
            lines += [f"  {name:<32}{REQUIRED[name]}" for name in missing]
            lines.append(
                f"Add them to {ENV_FILE} and never commit them; "
                f'{ENV_EXAMPLE.name} documents every value under "Benchmark".'
            )
            lines.append(
                "Any OpenAI-compatible chat completions API works. "
                "The run sends real requests, so the key is billed. "
                "`make bench-mock` needs none of these: it loads the Go mock provider instead."
            )
            fail("\n".join(lines))
        values = {name: setting(name) or "" for name in REQUIRED}
        defaults = DEFAULTS
    for name, default in defaults.items():
        values[name] = setting(name, default) or default
    values["KOSMOY_BENCH_UPSTREAM"] = upstream

    if not re.match(r"https?://", values["KOSMOY_BENCH_PROVIDER_BASE_URL"]):
        fail(
            "KOSMOY_BENCH_PROVIDER_BASE_URL must start with http:// or https://. "
            + env_hint("KOSMOY_BENCH_PROVIDER_BASE_URL")
        )
    for name in ("KOSMOY_BENCH_THREADS", "KOSMOY_BENCH_CONNECTIONS", "KOSMOY_BENCH_MAX_TOKENS", "KOSMOY_BENCH_PROMPT_BYTES"):
        if not re.fullmatch(r"[1-9][0-9]*", values[name]):
            fail(f"{name}={values[name]!r} must be a positive integer. {env_hint(name)}")
    if int(values["KOSMOY_BENCH_PROMPT_BYTES"]) > 64 * 1024:
        fail("KOSMOY_BENCH_PROMPT_BYTES must be at most 65536")
    if upstream == "mock" and int(values["KOSMOY_BENCH_MAX_TOKENS"]) > 4096:
        fail("mock max_tokens must be at most 4096 (no silent clamping)")
    if int(values["KOSMOY_BENCH_CONNECTIONS"]) < int(values["KOSMOY_BENCH_THREADS"]):
        fail(
            "KOSMOY_BENCH_CONNECTIONS must be at least KOSMOY_BENCH_THREADS, wrk needs one "
            "connection per thread. " + env_hint("KOSMOY_BENCH_CONNECTIONS", "KOSMOY_BENCH_THREADS")
        )
    for name in ("KOSMOY_BENCH_DURATION", "KOSMOY_BENCH_TIMEOUT", "KOSMOY_BENCH_USAGE_WAIT"):
        if not re.fullmatch(r"[1-9][0-9]*[smh]?", values[name]):
            fail(f"{name}={values[name]!r} must be a duration such as 20s or 1m. {env_hint(name)}")
    if values["KOSMOY_BENCH_USAGE_DIALECT"] not in USAGE_DIALECTS:
        fail(
            f"KOSMOY_BENCH_USAGE_DIALECT={values['KOSMOY_BENCH_USAGE_DIALECT']!r} must be one of "
            f"{', '.join(USAGE_DIALECTS)}. {env_hint('KOSMOY_BENCH_USAGE_DIALECT')}"
        )
    for name in ("KOSMOY_BENCH_STREAM", "KOSMOY_BENCH_DIRECT"):
        values[name] = values[name].lower()
        if values[name] not in {"true", "false"}:
            fail(f"{name}={values[name]!r} must be true or false. {env_hint(name)}")
    if not re.fullmatch(r"[1-9][0-9]*", values["KOSMOY_BENCH_ROUNDS"]):
        fail(
            f"KOSMOY_BENCH_ROUNDS={values['KOSMOY_BENCH_ROUNDS']!r} must be a positive integer. "
            + env_hint("KOSMOY_BENCH_ROUNDS")
        )
    if not re.fullmatch(r"(0|[1-9][0-9]*)[smh]?", values["KOSMOY_BENCH_WARMUP"]):
        fail(
            f"KOSMOY_BENCH_WARMUP={values['KOSMOY_BENCH_WARMUP']!r} must be a duration such as 3s, or 0s. "
            + env_hint("KOSMOY_BENCH_WARMUP")
        )
    names = [name.strip().lower() for name in values["KOSMOY_BENCH_COMPARE"].split(",")]
    names = [name for name in names if name and name != "none"]
    unknown = [name for name in names if name not in PROXIES]
    if unknown or len(set(names)) != len(names):
        fail(
            f"KOSMOY_BENCH_COMPARE={values['KOSMOY_BENCH_COMPARE']!r} must list distinct names from "
            f"{', '.join(PROXIES)}. " + env_hint("KOSMOY_BENCH_COMPARE")
        )
    values["KOSMOY_BENCH_COMPARE"] = ",".join(names)
    if "bifrost" in names:
        # Bifrost's OpenAI adapter raises smaller limits to 16. Choose a common
        # default for ALL columns, and reject explicit incompatible workloads.
        if not setting("KOSMOY_BENCH_MAX_TOKENS"):
            values["KOSMOY_BENCH_MAX_TOKENS"] = "16"
        elif int(values["KOSMOY_BENCH_MAX_TOKENS"]) < 16:
            fail("Bifrost requires KOSMOY_BENCH_MAX_TOKENS >= 16 for equivalent responses")
    return values


# --- HTTP --------------------------------------------------------------------


def http(method: str, url: str, body: dict | None = None, token: str | None = None) -> tuple[int, str]:
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(url, data=data, method=method)
    request.add_header("Content-Type", "application/json")
    if token:
        request.add_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(request, timeout=HTTP_TIMEOUT_SECONDS) as response:
            return response.status, response.read().decode(errors="replace")
    except urllib.error.HTTPError as error:
        return error.code, error.read().decode(errors="replace")
    except (urllib.error.URLError, OSError) as error:
        return 0, str(error)


def api(method: str, path: str, body: dict | None = None, token: str | None = None):
    status, text = http(method, CONTROL_PLANE_URL + path, body, token)
    try:
        return status, (json.loads(text) if text else None)
    except ValueError:
        return status, text


def expect(status: int, wanted: int, action: str, payload) -> None:
    if status != wanted:
        detail = json.dumps(payload, indent=2) if isinstance(payload, (dict, list)) else str(payload)
        fail(f"could not {action} (HTTP {status}):\n{detail}")


def require_stack() -> None:
    status, _ = http("GET", CONTROL_PLANE_URL + "/health/ready")
    if status != 200:
        fail(
            f"the control plane is not ready at {CONTROL_PLANE_URL} (HTTP {status}). Run `make up`; "
            f"if the stack is up, another process holds the port: change CONTROL_PLANE_PORT in {ENV_FILE}."
        )
    status, _ = http("GET", GATEWAY_URL + "/status")
    if status != 200:
        fail(
            f"the gateway is not answering at {GATEWAY_URL} (HTTP {status}). Run `make up`; "
            f"if the stack is up, another process holds the port: change GATEWAY_PORT in {ENV_FILE}."
        )


def login() -> str:
    password = setting("KOSMOY_ADMIN_PASSWORD")
    if not password:
        fail(f"KOSMOY_ADMIN_PASSWORD is empty in {ENV_FILE}; it is the password `make up` printed.")
    status, body = api(
        "POST", "/api/v1/auth/login", {"username": ADMIN_USERNAME, "password": password}
    )
    if status in (400, 401, 403):
        fail(
            f"signing in as '{ADMIN_USERNAME}' failed (HTTP {status}). KOSMOY_ADMIN_PASSWORD in "
            f"{ENV_FILE} must be the current administrator password. It is applied only when the "
            "account is first created, so a regenerated .env does not change it: set the password "
            "from the console, or run `make clean && make up` to start from an empty database."
        )
    expect(status, 200, "sign in to the control plane", body)
    return body["access_token"]


def find_by_name(token: str, path: str, name: str) -> dict | None:
    page = 1
    while True:
        status, body = api("GET", f"{path}?page={page}&per_page=100", token=token)
        expect(status, 200, f"list {path}", body)
        for item in body["data"]:
            if item["name"] == name:
                return item
        if page >= body["pages"]:
            return None
        page += 1


# --- seeding -----------------------------------------------------------------


def ensure_provider(token: str, base_url: str, api_key: str) -> dict:
    config = {"api_key": api_key, "base_url": base_url}
    existing = find_by_name(token, "/api/v1/providers", PROVIDER_NAME)
    if existing is None:
        status, body = api(
            "POST",
            "/api/v1/providers",
            {"name": PROVIDER_NAME, "kind": "openai_compatible", "config": config, "active": True},
            token,
        )
        expect(status, 201, f"create provider '{PROVIDER_NAME}'", body)
        log(f"created provider '{PROVIDER_NAME}'")
        return body
    status, body = api(
        "PATCH",
        f"/api/v1/providers/{existing['id']}",
        {"kind": "openai_compatible", "config": config, "active": True},
        token,
    )
    expect(status, 200, f"update provider '{PROVIDER_NAME}'", body)
    log(f"updated provider '{PROVIDER_NAME}' from .env")
    return body


def ensure_model(token: str, provider_id: str, upstream_model: str, dialect: str) -> dict:
    remote = {
        "provider_account_id": provider_id,
        "upstream_model": upstream_model,
        "position": 0,
        "active": True,
        "api_surface": "openai_chat",
        "usage_dialect": dialect,
        "pricing_calculator": dialect,
    }
    existing = find_by_name(token, "/api/v1/models", MODEL_NAME)
    if existing is None:
        status, body = api(
            "POST", "/api/v1/models", {"name": MODEL_NAME, "active": True, "remotes": [remote]}, token
        )
        expect(status, 201, f"create model '{MODEL_NAME}'", body)
        log(f"created model '{MODEL_NAME}' -> upstream model from .env")
        return body

    model_id = existing["id"]
    first, *extra = existing["remotes"]
    if any(first.get(key) != value for key, value in remote.items()):
        status, body = api("PATCH", f"/api/v1/models/{model_id}/remotes/{first['id']}", remote, token)
        expect(status, 200, f"update the remote of model '{MODEL_NAME}'", body)
        log(f"updated model '{MODEL_NAME}' to the upstream model from .env")
    for stale in extra:
        status, body = api("DELETE", f"/api/v1/models/{model_id}/remotes/{stale['id']}", token=token)
        expect(status, 204, f"remove an extra remote from model '{MODEL_NAME}'", body)
    if not existing["active"]:
        status, body = api("PATCH", f"/api/v1/models/{model_id}", {"active": True}, token)
        expect(status, 200, f"activate model '{MODEL_NAME}'", body)
    status, body = api("GET", f"/api/v1/models/{model_id}", token=token)
    expect(status, 200, f"read model '{MODEL_NAME}'", body)
    return body


def ensure_gateway(token: str, model_id: str) -> dict:
    existing = find_by_name(token, "/api/v1/virtual-gateways", GATEWAY_NAME)
    if existing is None:
        status, body = api(
            "POST",
            "/api/v1/virtual-gateways",
            {"name": GATEWAY_NAME, "active": True, "model_ids": [model_id], "mcp_server_ids": []},
            token,
        )
        expect(status, 201, f"create virtual gateway '{GATEWAY_NAME}'", body)
        log(f"created virtual gateway '{GATEWAY_NAME}'")
        return body
    if existing["model_ids"] != [model_id] or not existing["active"]:
        status, body = api(
            "PATCH",
            f"/api/v1/virtual-gateways/{existing['id']}",
            {"active": True, "model_ids": [model_id]},
            token,
        )
        expect(status, 200, f"update virtual gateway '{GATEWAY_NAME}'", body)
        log(f"rebound virtual gateway '{GATEWAY_NAME}' to '{MODEL_NAME}'")
        return body
    return existing


def revoke_credential(token: str, gateway_id: str, credential: dict) -> None:
    status, body = api(
        "DELETE", f"/api/v1/virtual-gateways/{gateway_id}/credentials/{credential['id']}", token=token
    )
    expect(status, 204, f"revoke API key '{credential['label']}'", body)


def issue_credential(token: str, gateway: dict) -> dict:
    for credential in gateway.get("credentials", []):
        if credential["active"] and credential["label"].startswith("bench-"):
            revoke_credential(token, gateway["id"], credential)
    label = "bench-" + datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    status, body = api(
        "POST", f"/api/v1/virtual-gateways/{gateway['id']}/credentials", {"label": label}, token
    )
    expect(status, 201, "issue a bench API key", body)
    log(f"issued API key '{label}' (revoked again when the run ends)")
    return body


# --- readiness ---------------------------------------------------------------


def excerpt(text: str) -> str:
    text = text.strip()
    return text[:800] + "..." if len(text) > 800 else text


def uses_mock(base_url: str) -> bool:
    """Whether the benchmark upstream is the mock-provider service."""
    return urllib.parse.urlsplit(base_url).hostname == MOCK["host"]


def provider_hint(status: int, base_url: str) -> str:
    if uses_mock(base_url):
        hint = f"check `docker compose --profile bench logs {MOCK['service']}`."
        if status in (401, 403):
            hint = "the mock provider rejected the key. " + env_hint("KOSMOY_BENCH_MOCK_API_KEY")
        return hint
    if status in (401, 403):
        return "the provider rejected the key. " + env_hint("KOSMOY_BENCH_PROVIDER_API_KEY")
    if status == 402:
        return "the provider reports no credit on this key. " + env_hint("KOSMOY_BENCH_PROVIDER_API_KEY")
    if status in (400, 404, 422):
        return "the provider rejected the request, usually the model id. " + env_hint(
            "KOSMOY_BENCH_UPSTREAM_MODEL", "KOSMOY_BENCH_PROVIDER_BASE_URL"
        )
    if status == 429:
        return (
            "the provider rate-limited a single probe request; wait a moment, or lower "
            "KOSMOY_BENCH_CONNECTIONS and KOSMOY_BENCH_THREADS before retrying."
        )
    return env_hint(*REQUIRED)


def chat_body(model: str, max_tokens: int) -> dict:
    return {
        "model": model,
        "messages": [{"role": "user", "content": "Reply with OK."}],
        "max_tokens": max_tokens,
        "stream": False,
    }


def direct_chat_url(base_url: str) -> str:
    """Where this host reaches the provider. The mock-provider service's
    compose-internal host name maps to its published address."""
    parts = urllib.parse.urlsplit(base_url)
    if parts.hostname == MOCK["host"]:
        base_url = MOCK_URL + parts.path
    return base_url.rstrip("/") + "/chat/completions"


def probe_provider(url: str, base_url: str, api_key: str, upstream_model: str, max_tokens: int) -> None:
    status, text = http("POST", url, chat_body(upstream_model, max_tokens), api_key)
    if status == 200:
        log("the provider answered a direct request")
        return
    if status == 0 and uses_mock(base_url):
        fail(
            f"the mock provider is not reachable from this host at {url}: {text}\n"
            f"Check `docker compose --profile bench logs {MOCK['service']}` and MOCK_PROVIDER_PORT in {ENV_FILE}."
        )
    if status == 0:
        fail(
            f"the provider at {url} is not reachable from this host: {text}\n"
            f"Set KOSMOY_BENCH_DIRECT=false in {ENV_FILE} if only the gateway can reach it, "
            "or fix KOSMOY_BENCH_PROVIDER_BASE_URL there."
        )
    fail(
        f"a direct request to the provider failed with HTTP {status}: "
        f"{provider_hint(status, base_url)}\n{excerpt(text)}"
    )


def gateway_converging(status: int, text: str) -> bool:
    """True for the gateway's own 401/404 before it adopts the bench snapshot."""
    expected = GATEWAY_CONVERGING_ERRORS.get(status)
    if expected is None:
        return False
    try:
        error = json.loads(text).get("error")
    except (ValueError, AttributeError):
        return False
    return isinstance(error, dict) and (error.get("code"), error.get("message")) == expected


def wait_until_served(base_url: str, api_key: str, max_tokens: int) -> None:
    body = chat_body(MODEL_NAME, max_tokens)
    deadline = time.monotonic() + READY_TIMEOUT_SECONDS
    print(f"[bench] waiting for the gateway to serve '{MODEL_NAME}'", end="", flush=True)
    status, text = 0, ""
    while time.monotonic() < deadline:
        status, text = http("POST", GATEWAY_URL + "/chat/completions", body, api_key)
        if status == 200:
            print(flush=True)
            log("the gateway answered through the provider")
            return
        if not (status == 0 or gateway_converging(status, text)):
            print(flush=True)
            if status == 502 and not uses_mock(base_url):
                hint = "the gateway could not reach or parse the provider. " + env_hint(
                    "KOSMOY_BENCH_PROVIDER_BASE_URL"
                )
            else:
                hint = provider_hint(status, base_url)
            fail(f"the first request through the gateway failed with HTTP {status}: {hint}\n{excerpt(text)}")
        print(".", end="", flush=True)
        time.sleep(1)
    print(flush=True)
    fail(
        f"the gateway did not serve '{MODEL_NAME}' within {READY_TIMEOUT_SECONDS}s "
        f"(last HTTP {status}). It adopts runtime snapshots from the control plane; check `make logs`."
    )


# --- load --------------------------------------------------------------------


def wrk_command() -> list[str] | None:
    """The host command that runs wrk when KOSMOY_BENCH_WRK is set (the passes
    then use the published ports); None runs the `wrk` service of the compose
    `bench` profile on the compose network, built here when it is missing."""
    override = setting("KOSMOY_BENCH_WRK")
    if override:
        return shlex.split(override)
    command = compose_command() + ["build", "--quiet", WRK_SERVICE]
    result = subprocess.run(command, cwd=REPO_ROOT, capture_output=True, text=True)
    if result.returncode != 0:
        fail(f"could not build the {WRK_SERVICE} service:\n{result.stderr.strip()[-3000:]}")
    return None


def run_wrk(
    wrk: list[str] | None,
    settings: dict[str, str],
    url: str,
    model: str,
    api_key: str,
    label: str,
    duration: str | None = None,
    quiet: bool = False,
) -> tuple[list[str], str]:
    options = [
        "-t", settings["KOSMOY_BENCH_THREADS"],
        "-c", settings["KOSMOY_BENCH_CONNECTIONS"],
        "-d", duration or settings["KOSMOY_BENCH_DURATION"],
        "--latency",
        "--timeout", settings["KOSMOY_BENCH_TIMEOUT"],
    ]
    body = request_body(model, int(settings["KOSMOY_BENCH_MAX_TOKENS"]),
                        settings["KOSMOY_BENCH_STREAM"] == "true",
                        int(settings["KOSMOY_BENCH_PROMPT_BYTES"]))
    env = {
        "BENCH_BODY": json.dumps(body, separators=(",", ":")),
        "BENCH_API_KEY": api_key,
        "BENCH_STREAM": settings["KOSMOY_BENCH_STREAM"],
    }
    if wrk is None:
        # `-e NAME` without a value copies it from this process's environment,
        # so the key never appears on a command line.
        command = compose_command() + ["run", "--rm", "--no-deps", "-T"]
        for name in env:
            command += ["-e", name]
        command += [WRK_SERVICE, *options, "-s", WRK_SCRIPT_IN_CONTAINER, url]
    else:
        command = wrk + [*options, "-s", str(WRK_SCRIPT), url]
    log(f"{label}: " + " ".join(shlex.quote(part) for part in command))
    result = subprocess.run(
        command, cwd=REPO_ROOT, env=dict(os.environ, **env), capture_output=True, text=True
    )
    if not quiet:
        for line in result.stdout.splitlines():
            print(f"[wrk {label}] {line}")
    if result.returncode != 0:
        fail(f"wrk exited with status {result.returncode}\n{result.stderr.strip()}")
    return command, result.stdout


def duration_ms(token: str) -> float:
    match = re.fullmatch(r"([0-9.]+)(us|ms|s|m|h)", token)
    if match is None:
        raise ValueError(token)
    scale = {"us": 0.001, "ms": 1.0, "s": 1000.0, "m": 60_000.0, "h": 3_600_000.0}
    return float(match.group(1)) * scale[match.group(2)]


def duration_seconds(text: str) -> int:
    digits = text.rstrip("smh")
    return int(digits) * {"": 1, "s": 1, "m": 60, "h": 3600}[text[len(digits):]]


def parse_wrk(output: str) -> dict:
    requests = re.search(r"^\s*(\d+) requests in ", output, re.MULTILINE)
    rate = re.search(r"^Requests/sec:\s+([\d.]+)", output, re.MULTILINE)
    if requests is None or rate is None:
        fail("could not parse the wrk output above")
    latency: dict[str, float] = {}
    for percentile in ("50", "75", "90", "95", "99"):
        match = re.search(rf"^\s*{percentile}%\s+(\S+)", output, re.MULTILINE)
        if match is not None:
            try:
                latency[f"p{percentile}"] = round(duration_ms(match.group(1)), 3)
            except ValueError:
                pass
    non_2xx = re.search(r"Non-2xx or 3xx responses:\s+(\d+)", output)
    socket = re.search(r"Socket errors: connect (\d+), read (\d+), write (\d+), timeout (\d+)", output)
    names = ("connect", "read", "write", "timeout")
    validation = re.search(r"Bench validation: responses (\d+), http (\d+), protocol (\d+)", output)
    return {
        "requests": int(requests.group(1)),
        "requests_per_second": float(rate.group(1)),
        "latency_ms": latency,
        "non_2xx_responses": int(non_2xx.group(1)) if non_2xx else 0,
        "socket_errors": dict(zip(names, map(int, socket.groups()))) if socket else dict.fromkeys(names, 0),
        "validated_responses": int(validation[1]) if validation else -1,
        "http_errors": int(validation[2]) if validation else 0,
        "protocol_errors": int(validation[3]) if validation else 0,
    }


# --- recorded usage ----------------------------------------------------------


def iso(moment: datetime) -> str:
    return moment.strftime("%Y-%m-%dT%H:%M:%S.%f") + "Z"


def usage_summary(
    token: str, gateway_id: str, started: datetime, finished: datetime, expected: int, wait_seconds: int
) -> tuple[dict, bool]:
    query = urllib.parse.urlencode(
        {"from": iso(started), "to": iso(finished), "gateway_id": gateway_id, "page": 1, "per_page": 1}
    )
    deadline = time.monotonic() + wait_seconds
    while True:
        status, body = api("GET", f"/api/v1/usage/metrics?{query}", token=token)
        expect(status, 200, "read the recorded usage", body)
        summary = body["summary"]
        complete = summary["requests"] >= expected
        if complete or time.monotonic() > deadline:
            return summary, complete
        time.sleep(1)


# --- proxies to compare with ---------------------------------------------------

LITELLM_CONFIG = BENCH_DIR / "litellm.yaml"
LITELLM_RUST_CONFIG = BENCH_DIR / "litellm-rust.yaml"
BIFROST_CONFIG = BENCH_DIR / "bifrost.json"


def compose_command() -> list[str]:
    return shlex.split(os.environ.get("COMPOSE") or "docker compose") + ["--profile", "bench"]


def write_litellm_config(base_url: str, upstream_model: str) -> None:
    """One config for every LiteLLM flavour: the same upstream as the seeded bench
    provider, the key read from the environment."""
    LITELLM_CONFIG.parent.mkdir(parents=True, exist_ok=True)
    LITELLM_CONFIG.write_text(
        "# Generated by scripts/bench.py for the bench-vs-* targets. The provider key is\n"
        "# read from the environment; nothing secret is stored here.\n"
        "model_list:\n"
        f"  - model_name: {MODEL_NAME}\n"
        "    litellm_params:\n"
        f"      model: {json.dumps('openai/' + upstream_model)}\n"
        f"      api_base: {json.dumps(base_url)}\n"
        "      api_key: os.environ/KOSMOY_BENCH_PROVIDER_API_KEY\n"
        "litellm_settings:\n"
        "  telemetry: false\n"
        "  drop_params: true\n"
    )


def write_litellm_rust_config(base_url: str, upstream_model: str) -> None:
    """Standalone Rust server; explicit master-key authentication, no database."""
    LITELLM_RUST_CONFIG.parent.mkdir(parents=True, exist_ok=True)
    LITELLM_RUST_CONFIG.write_text(
        "model_list:\n"
        f"  - model_name: {MODEL_NAME}\n"
        "    litellm_params:\n"
        f"      model: {json.dumps('openai_like/' + upstream_model)}\n"
        f"      api_base: {json.dumps(base_url)}\n"
        "general_settings:\n"
        "  master_key: os.environ/LITELLM_MASTER_KEY\n"
    )


def write_bifrost_config(base_url: str, upstream_model: str) -> None:
    """File-only mode (no SQLite config or log store, nothing written by the
    container): one OpenAI-compatible custom provider on the same upstream as
    the seeded bench provider, the key read from the environment, `bench-model`
    aliased to the upstream model. Nothing secret is stored here."""
    BIFROST_CONFIG.parent.mkdir(parents=True, exist_ok=True)
    config = {
        "$schema": "https://www.getbifrost.ai/schema",
        "client": {"drop_excess_requests": False, "enable_logging": False},
        "providers": {
            PROVIDER_NAME: {
                "keys": [
                    {
                        "name": "bench",
                        "value": "env.KOSMOY_BENCH_PROVIDER_API_KEY",
                        "models": ["*"],
                        "weight": 1.0,
                        "aliases": {MODEL_NAME: upstream_model},
                    }
                ],
                # The base URL verbatim plus the same /chat/completions suffix the
                # gateway and LiteLLM request; Bifrost would otherwise append
                # /v1/chat/completions. Private upstreams (the mock provider on the
                # compose network) are refused unless allowed.
                "network_config": {"base_url": base_url.rstrip("/"), "allow_private_network": True},
                "custom_provider_config": {
                    "base_provider_type": "openai",
                    "request_path_overrides": {
                        "chat_completion": "/chat/completions",
                        "chat_completion_stream": "/chat/completions",
                    },
                },
            }
        },
        "config_store": {"enabled": False},
        "logs_store": {"enabled": False},
    }
    BIFROST_CONFIG.write_text(json.dumps(config, indent=2) + "\n")


PROXY_CONFIG_WRITERS = {"litellm": write_litellm_config, "litellm-rust": write_litellm_rust_config,
                       "bifrost": write_bifrost_config}
PROXY_CONFIG_FILES = (LITELLM_CONFIG, LITELLM_RUST_CONFIG, BIFROST_CONFIG)


def remove_proxy_configs() -> None:
    for remove in (*(path.unlink for path in PROXY_CONFIG_FILES), BENCH_DIR.rmdir):
        try:
            remove()
        except OSError:
            pass


def start_service(service: str, env: dict[str, str]) -> None:
    """Start one bench-profile service and wait for its health check; `env`
    holds the values compose substitutes into the service definition."""
    command = compose_command() + ["up", "-d", "--wait", service]
    log(f"starting {service}: " + " ".join(shlex.quote(part) for part in command))
    result = subprocess.run(
        command, cwd=REPO_ROOT, env=dict(os.environ, **env), capture_output=True, text=True
    )
    if result.returncode != 0:
        fail(f"could not start the {service} service:\n{result.stderr.strip()[-3000:]}")


def proxy_image(service: str) -> str | None:
    result = subprocess.run(
        compose_command() + ["ps", "--format", "json", service],
        cwd=REPO_ROOT, capture_output=True, text=True,
    )
    text = result.stdout.strip()
    if not text:
        return None
    try:
        parsed = json.loads(text)
    except ValueError:
        parsed = [json.loads(line) for line in text.splitlines() if line.strip()]
    if isinstance(parsed, dict):
        parsed = [parsed]
    return parsed[0].get("Image") if parsed else None


def stop_proxies(services: list[str]) -> None:
    subprocess.run(
        # --volumes drops the anonymous volume Bifrost's image declares for /app/data.
        compose_command() + ["rm", "--stop", "--force", "--volumes", *services],
        cwd=REPO_ROOT, capture_output=True, text=True,
    )


def wait_until_proxy_serves(
    name: str, url: str, base_url: str, master_key: str, max_tokens: int, model_name: str
) -> None:
    body = chat_body(model_name, max_tokens)
    deadline = time.monotonic() + READY_TIMEOUT_SECONDS
    print(f"[bench] waiting for {name} to serve", end="", flush=True)
    status, text = 0, ""
    while time.monotonic() < deadline:
        status, text = http("POST", url, body, master_key)
        if status == 200:
            print(flush=True)
            log(f"{name} answered through the provider")
            return
        if status not in (0, 502, 503):
            print(flush=True)
            fail(
                f"the first request through {name} failed with HTTP {status}: "
                f"{provider_hint(status, base_url)}\n{excerpt(text)}"
            )
        print(".", end="", flush=True)
        time.sleep(1)
    print(flush=True)
    fail(
        f"{name} did not answer within {READY_TIMEOUT_SECONDS}s (last HTTP {status}); "
        f"check `docker compose --profile bench logs {PROXIES[name]['service']}`.\n{excerpt(text)}"
    )


# --- summary ------------------------------------------------------------------

COLUMN_TITLES = {"direct": "provider direct", "gateway": "kosmoy gateway"}
COLUMN_TITLES.update({name: spec["title"] for name, spec in PROXIES.items()})


def git_commit() -> str | None:
    try:
        result = subprocess.run(
            ["git", "-C", str(REPO_ROOT), "describe", "--always", "--dirty", "--abbrev=7"],
            capture_output=True, text=True, check=True,
        )
    except (OSError, subprocess.CalledProcessError):
        return None
    return result.stdout.strip()


def median(values: list[float]) -> float | None:
    if not values:
        return None
    ordered = sorted(values)
    middle = len(ordered) // 2
    if len(ordered) % 2:
        return ordered[middle]
    return (ordered[middle - 1] + ordered[middle]) / 2


def aggregate(rounds: list[dict]) -> dict:
    latency: dict[str, float] = {}
    for key in ("p50", "p75", "p90", "p95", "p99"):
        value = median([r["latency_ms"][key] for r in rounds if key in r["latency_ms"]])
        if value is not None:
            latency[key] = round(value, 3)
    names = ("connect", "read", "write", "timeout")
    return {
        "rounds": len(rounds),
        "requests": sum(r["requests"] for r in rounds),
        "requests_per_second": round(median([r["requests_per_second"] for r in rounds]) or 0.0, 2),
        "latency_ms": latency,
        "non_2xx_responses": sum(r["non_2xx_responses"] for r in rounds),
        "socket_errors": {name: sum(r["socket_errors"][name] for r in rounds) for name in names},
    }


def fmt_ms(value: float | None) -> str:
    return f"{value:.1f} ms" if value is not None else "n/a"


def fmt_delta_ms(value: float | None, base: float | None) -> str | None:
    return f"{value - base:+.1f} ms" if value is not None and base is not None else None


def fmt_delta_pct(value: float, base: float) -> str | None:
    return f"{(value / base - 1) * 100:+.1f}%" if base else None


def overhead(proxy: dict, base: dict) -> dict:
    def delta(key: str) -> float | None:
        a, b = proxy["latency_ms"].get(key), base["latency_ms"].get(key)
        return round(a - b, 3) if a is not None and b is not None else None

    ratio = proxy["requests_per_second"] / base["requests_per_second"] if base["requests_per_second"] else None
    return {
        "requests_per_second_pct": round((ratio - 1) * 100, 2) if ratio is not None else None,
        "p50_ms": delta("p50"),
        "p99_ms": delta("p99"),
    }


def usage_line(gateway: dict, usage: dict, wait_seconds: int) -> str:
    completed = gateway["requests"]
    recorded = usage["requests"]
    if recorded >= completed:
        line = f"{recorded} requests"
        if recorded > completed:
            line += f" ({completed} completed by wrk; telemetry also includes in-flight/end-of-window requests)"
    else:
        line = (
            f"{recorded}/{completed} after {wait_seconds}s; telemetry may still be ingesting "
            "or permanently dropped (best-effort); these are different populations"
        )
    if recorded:
        cost = f"${usage['total_cost_usd']:.6f}" if usage["total_cost_usd"] else "not priced"
        line += (
            f"; error rate {usage['error_rate']:.2%}, "
            f"avg end-to-end {usage['avg_end_to_end_ms']:.1f} ms, cost {cost}"
        )
    return line


def write_results(payload: dict, started: datetime) -> Path | None:
    """Write the run as JSON under KOSMOY_BENCH_RESULTS_DIR (relative to the
    repository root), named by start time and commit; `none` disables it."""
    directory = setting("KOSMOY_BENCH_RESULTS_DIR", DEFAULTS["KOSMOY_BENCH_RESULTS_DIR"]) or ""
    if directory.lower() == "none":
        return None
    path = Path(directory)
    if not path.is_absolute():
        path = REPO_ROOT / path
    path.mkdir(parents=True, exist_ok=True)
    stamp = started.strftime("%Y%m%dT%H%M%SZ")
    target = path / f"{stamp}-{(payload['commit'] or 'unknown').replace('/', '_')}.json"
    target.write_text(json.dumps(payload, indent=2) + "\n")
    return target


def print_summary(
    summaries: dict[str, dict], usage: dict, wait_seconds: int, run_line: str, notes: list[str]
) -> None:
    labels = [label for label in ("direct", "gateway", *PROXIES) if label in summaries]
    baseline = "direct" if "direct" in summaries else "gateway"
    base = summaries[baseline]
    width = 24 if len(labels) > 3 else 28

    def row(name: str, value_of, delta_of) -> None:
        cells = []
        for label in labels:
            summary = summaries[label]
            delta = delta_of(summary) if label != baseline else None
            value = value_of(summary)
            cells.append(f"{value} ({delta})" if delta else value)
        print(f"  {name:<20}" + "".join(f"{cell:<{width}}" for cell in cells).rstrip())

    log("== POST /chat/completions ==")
    print(f"  {'':<20}" + "".join(f"{COLUMN_TITLES[label]:<{width}}" for label in labels).rstrip())
    row("requests", lambda s: str(s["requests"]), lambda s: None)
    row(
        "requests/sec",
        lambda s: f"{s['requests_per_second']:.2f}",
        lambda s: fmt_delta_pct(s["requests_per_second"], base["requests_per_second"]),
    )
    for percentile in ("p50", "p99"):
        row(
            f"latency {percentile}",
            lambda s, p=percentile: fmt_ms(s["latency_ms"].get(p)),
            lambda s, p=percentile: fmt_delta_ms(s["latency_ms"].get(p), base["latency_ms"].get(p)),
        )
    row("non-2xx responses", lambda s: str(s["non_2xx_responses"]), lambda s: None)
    row("socket errors", lambda s: str(sum(s["socket_errors"].values())), lambda s: None)
    for note in notes:
        print(f"  {'':<20}{note}")
    print(f"  {'usage recorded':<20}{usage_line(summaries['gateway'], usage, wait_seconds)}")
    print(f"  {'run':<20}{run_line}")


def main() -> None:
    global ENV, CONTROL_PLANE_URL, GATEWAY_URL, MOCK_URL
    ENV = load_env_file()
    settings = bench_settings()
    host = setting("BIND_ADDRESS", "127.0.0.1") or "127.0.0.1"
    if host == "0.0.0.0":
        host = "127.0.0.1"
    CONTROL_PLANE_URL = f"http://{host}:{setting('CONTROL_PLANE_PORT', '8081')}"
    GATEWAY_URL = f"http://{host}:{setting('GATEWAY_PORT', '8080')}"
    MOCK_URL = f"http://{host}:{setting(MOCK['port_setting'], MOCK['default_port'])}"
    wrk = wrk_command()
    mock = settings["KOSMOY_BENCH_UPSTREAM"] == "mock"
    base_url = settings["KOSMOY_BENCH_PROVIDER_BASE_URL"]
    provider_key = settings["KOSMOY_BENCH_PROVIDER_API_KEY"]
    upstream_model = settings["KOSMOY_BENCH_UPSTREAM_MODEL"]
    max_tokens = int(settings["KOSMOY_BENCH_MAX_TOKENS"])
    rounds = int(settings["KOSMOY_BENCH_ROUNDS"])
    warmup = settings["KOSMOY_BENCH_WARMUP"] if duration_seconds(settings["KOSMOY_BENCH_WARMUP"]) else None
    compare = [name for name in settings["KOSMOY_BENCH_COMPARE"].split(",") if name]
    if mock:
        COLUMN_TITLES["direct"] = "mock direct"

    def load_url(published: str, network: str) -> str:
        """Where wrk reaches a pass: the compose network from the `wrk`
        service, the published port from a host command."""
        return published if wrk else network

    require_stack()
    token = login()
    provider = ensure_provider(token, base_url, provider_key)
    model = ensure_model(token, provider["id"], upstream_model, settings["KOSMOY_BENCH_USAGE_DIALECT"])
    gateway = ensure_gateway(token, model["id"])
    credential = issue_credential(token, gateway)

    passes: list[tuple[str, str, str, str]] = []
    direct_url = None
    proxy_info: dict[str, dict] = {}
    started_services: list[str] = []
    results: dict[str, list[dict]] = {}
    windows: list[tuple[datetime, datetime]] = []
    run_started = datetime.now(timezone.utc)
    evidence, protocol_checks = {}, []
    execution_error = None
    try:
        if mock:
            # Before any request reaches it: the gateway marks an unreachable
            # upstream down for 30 s.
            started_services.append(MOCK["service"])
            start_service(MOCK["service"], {"KOSMOY_BENCH_MOCK_API_KEY": setting("KOSMOY_BENCH_MOCK_API_KEY") or ""})
        if settings["KOSMOY_BENCH_DIRECT"] == "true":
            direct_url = direct_chat_url(base_url)
            probe_provider(direct_url, base_url, provider_key, upstream_model, max_tokens)
            passes.append((
                "direct",
                load_url(direct_url, base_url.rstrip("/") + "/chat/completions"),
                upstream_model,
                provider_key,
            ))
        wait_until_served(base_url, credential["token"], max_tokens)
        passes.append((
            "gateway",
            load_url(GATEWAY_URL + "/chat/completions", GATEWAY_NETWORK_URL + "/chat/completions"),
            MODEL_NAME,
            credential["token"],
        ))
        if compare:
            for name in compare:
                PROXY_CONFIG_WRITERS[name](base_url, upstream_model)
            master_key = setting("KOSMOY_BENCH_LITELLM_MASTER_KEY") or "sk-bench-" + secrets.token_hex(16)
            workers = int(setting("LITELLM_WORKERS") or min(os.cpu_count() or 1, 4))
        for name in compare:
            spec = PROXIES[name]
            proxy_url = f"http://{host}:{setting(spec['port_setting'], spec['default_port'])}"
            started_services.append(spec["service"])
            start_service(
                spec["service"],
                {"KOSMOY_BENCH_LITELLM_MASTER_KEY": master_key, "LITELLM_WORKERS": str(workers),
                 "KOSMOY_BENCH_PROVIDER_API_KEY": provider_key},
            )
            wait_until_proxy_serves(
                name, proxy_url + spec["path"], base_url, master_key, max_tokens, spec["model"]
            )
            proxy_info[name] = {
                "image": proxy_image(spec["service"]),
                "workers": workers if spec["workers"] else None,
                "auth": spec["auth"],
                "url": proxy_url + spec["path"],
                "database": False,
            }
            passes.append((
                name,
                load_url(proxy_url + spec["path"], f"http://{spec['service']}:{spec['container_port']}{spec['path']}"),
                spec["model"],
                master_key,
            ))

        results = {label: [] for label, _, _, _ in passes}
        services = ["gateway", "control-plane", "console", "postgres", *started_services]
        evidence = manifest(REPO_ROOT, compose_command(), services + ([] if wrk else [WRK_SERVICE]))

        def validate_columns(phase: str) -> None:
            for stream in (False, True):
                expected = None
                if mock:
                    expected = probe(direct_chat_url(base_url), provider_key,
                                     request_body(upstream_model, max_tokens, stream,
                                                  int(settings["KOSMOY_BENCH_PROMPT_BYTES"])), {upstream_model})
                    if expected["usage"] is None or expected["usage"]["completion_tokens"] != max_tokens:
                        raise ValueError("mock preflight returned unexpected token usage")
                for label, _, model_name, api_key in passes:
                    if label == "litellm-rust" and stream:
                        if settings["KOSMOY_BENCH_STREAM"] == "true":
                            raise ValueError("official LiteLLM Rust streaming is unsupported at this pin")
                        continue
                    url = (direct_chat_url(base_url) if label == "direct" else
                           GATEWAY_URL + "/chat/completions" if label == "gateway" else proxy_info[label]["url"])
                    value = probe(url, api_key, request_body(model_name, max_tokens, stream,
                                   int(settings["KOSMOY_BENCH_PROMPT_BYTES"])), {upstream_model, model_name},
                                   allow_missing_object=label == "litellm-rust")
                    if expected is not None and value != expected:
                        raise ValueError(f"{label} changed mock content or token usage "
                                         f"(stream={stream}): expected {expected!r}, received {value!r}")
                    protocol_checks.append({"phase": phase, "column": label, "stream": stream,
                                            "semantic_sha256": hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()})
            log(f"{phase}: supported semantics passed; Rust buffered metadata exception applies when selected")

        validate_columns("before")
        for index in range(rounds):
            if rounds > 1:
                log(f"round {index + 1}/{rounds}")
            # Rotate the order every round so no pass always runs first (cold
            # provider caches) or last (after the others drained a rate limit).
            shift = index % len(passes)
            for label, url, model_name, api_key in passes[shift:] + passes[:shift]:
                if warmup:
                    _, warm = run_wrk(wrk, settings, url, model_name, api_key, f"{label} warm-up", duration=warmup, quiet=True)
                    if invalid_reasons(parse_wrk(warm)):
                        raise ValueError(f"{label} warm-up failed validation")
                started = datetime.now(timezone.utc)
                with ResourceSampler(REPO_ROOT, compose_command(), services) as resources:
                    _, output = run_wrk(wrk, settings, url, model_name, api_key, label)
                    finished = datetime.now(timezone.utc)
                if label == "gateway":
                    windows.append((started, finished + timedelta(seconds=1)))
                sample = parse_wrk(output)
                sample.update({"raw_wrk": output, "started_at": iso(started), "finished_at": iso(finished),
                               "resource_samples": resources.samples,
                               "request_bytes": len(json.dumps(request_body(model_name, max_tokens,
                                   settings["KOSMOY_BENCH_STREAM"] == "true",
                                   int(settings["KOSMOY_BENCH_PROMPT_BYTES"])), separators=(",", ":")).encode())})
                sample["invalid_reasons"] = invalid_reasons(sample)
                if not any("containers" in s for s in resources.samples):
                    sample["invalid_reasons"].append("resource evidence unavailable")
                results[label].append(sample)
        validate_columns("after")
    except (Exception, SystemExit) as error:
        execution_error = f"{type(error).__name__}: {error}"
    finally:
        try:
            # Long runs may outlive the initial administrator session.
            revoke_credential(login(), gateway["id"], credential)
        except (Exception, SystemExit):
            execution_error = "failed to revoke benchmark credential; revoke it in the console"
        finally:
            if started_services:
                stop_proxies(started_services)
            if compare:
                remove_proxy_configs()

    summaries = {label: aggregate(rounds_) for label, rounds_ in results.items() if rounds_}
    failures = [execution_error] if execution_error else []
    for label, samples in results.items():
        if len(samples) != rounds:
            failures.append(f"{label}: incomplete rounds")
        for index, sample in enumerate(samples):
            failures.extend(f"{label} round {index + 1}: {reason}" for reason in sample["invalid_reasons"])
    if "gateway" not in summaries:
        failures.append("no gateway samples")
    wait_seconds = duration_seconds(settings["KOSMOY_BENCH_USAGE_WAIT"])
    usage, complete = None, False
    if windows and "gateway" in summaries:
        try:
            usage, complete = usage_summary(login(), gateway["id"], windows[0][0], windows[-1][1],
                                             summaries["gateway"]["requests"], wait_seconds)
        except (Exception, SystemExit):
            log("usage evidence unavailable; telemetry is not the load measurement")

    if mock:
        upstream_line = (
            f"upstream {MOCK['service']}, head {settings['KOSMOY_BENCH_MOCK_HEAD_MS']} ms, "
            f"chunk {settings['KOSMOY_BENCH_MOCK_CHUNK_MS']} ms"
        )
    else:
        upstream_line = f"upstream {upstream_model}"
    commit = git_commit()
    run_line = (
        f"commit {commit or 'unknown'}, {os.cpu_count()} CPUs, "
        f"{settings['KOSMOY_BENCH_THREADS']} threads x {settings['KOSMOY_BENCH_CONNECTIONS']} connections, "
        f"{settings['KOSMOY_BENCH_DURATION']}, {rounds} round{'s' if rounds > 1 else ''}, "
        f"max_tokens {max_tokens}, stream {settings['KOSMOY_BENCH_STREAM']}, {upstream_line}"
    )

    notes = []
    if rounds > 1:
        notes.append(f"medians over {rounds} rounds, requests are totals")
    for name, info in proxy_info.items():
        workers_note = f", {info['workers']} uvicorn workers" if info["workers"] else ""
        auth_note = "" if info["auth"] else ", no inbound auth"
        notes.append(f"{name}: {info['image'] or 'image unknown'}{workers_note}, no database{auth_note}")
    notes.append("closed-loop completion latency; percentile differences are not overhead percentiles")
    if "gateway" in summaries and usage is not None:
        print_summary(summaries, usage, wait_seconds, run_line, notes)
    written = write_results(
        {
            "schema_version": 2,
            "valid": not failures,
            "invalid_reasons": failures,
            "manifest": evidence,
            "protocol_checks": protocol_checks,
            "compatibility_exceptions": ({"litellm-rust": "buffered: missing object/id metadata accepted; content/model/usage validated; streaming unsupported"}
                                         if "litellm-rust" in proxy_info else {}),
            "started_at": iso(run_started),
            "finished_at": iso(datetime.now(timezone.utc)),
            "commit": commit,
            "cpus": os.cpu_count(),
            "load_generator": " ".join(wrk) if wrk else f"compose service {WRK_SERVICE}",
            # Every setting but the provider key, which is a secret.
            "settings": {
                name: value for name, value in settings.items() if name not in
                {"KOSMOY_BENCH_PROVIDER_API_KEY", "KOSMOY_BENCH_PROVIDER_BASE_URL", "KOSMOY_BENCH_UPSTREAM_MODEL"}
            },
            "columns": {
                label: {"title": COLUMN_TITLES[label], "summary": summaries[label], "rounds": results[label]}
                for label in summaries
            },
            "proxies": proxy_info,
            "usage": {"summary": usage, "complete": complete, "wait_seconds": wait_seconds},
            "run": run_line,
            "notes": notes,
        },
        run_started,
    )
    if written is not None:
        log(f"results written to {written}")
    if failures:
        fail("INVALID RUN: " + "; ".join(failures))
    log("VALID closed-loop run; raw results retained (not fixed-rate tail-latency evidence)")


if __name__ == "__main__":
    main()
