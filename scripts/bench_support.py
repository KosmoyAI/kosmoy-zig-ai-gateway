"""Bounded protocol checks and secret-free evidence for the closed-loop benchmark."""

from __future__ import annotations

import hashlib
import json
import os
import platform
import subprocess
import threading
import time
import urllib.request
from pathlib import Path

MAX_RESPONSE = 2 * 1024 * 1024
TUNING = (
    "KOSMOY_GATEWAY_REACTORS", "KOSMOY_GATEWAY_PREPARATION_WORKERS",
    "KOSMOY_GATEWAY_ISOLATION_ACTIVE_CAP", "KOSMOY_GATEWAY_INLINE_PREPARE_THRESHOLD",
    "TOKIO_WORKER_THREADS", "LITELLM_WORKERS", "GOMAXPROCS",
)


def request_body(model: str, tokens: int, stream: bool, prompt_bytes: int = 13) -> dict:
    body = {
        "model": model, "messages": [{"role": "user", "content": "x" * prompt_bytes}],
        "max_tokens": tokens, "stream": stream,
    }
    if stream:
        body["stream_options"] = {"include_usage": True}
    return body


def validate_response(data: bytes, content_type: str, stream: bool, models: set[str], *, allow_missing_object: bool = False) -> dict:
    """Normalize semantics; reject HTML 200s, errors, incomplete/invalid SSE and usage."""
    if len(data) > MAX_RESPONSE:
        raise ValueError("response exceeds the preflight's 2 MiB bound")
    text = data.decode("utf-8")
    content: list[str] = []
    usage = None
    finished = False
    if stream:
        if content_type.split(";", 1)[0].strip() != "text/event-stream":
            raise ValueError("stream is not text/event-stream")
        if not text.endswith(("\n\n", "\r\n\r\n")):
            raise ValueError("truncated SSE event")
        events = []
        done = False
        for event in text.replace("\r\n", "\n").split("\n\n"):
            payload = "\n".join(line[5:].lstrip(" ") for line in event.splitlines() if line.startswith("data:"))
            if not payload:
                continue
            if done:
                raise ValueError("data after [DONE]")
            if payload == "[DONE]":
                done = True
            else:
                events.append(json.loads(payload))
        if not done:
            raise ValueError("stream missing [DONE]")
    else:
        if content_type.split(";", 1)[0].strip() != "application/json":
            raise ValueError("completion is not application/json")
        events = [json.loads(text)]
    for event in events:
        if not isinstance(event, dict) or "error" in event:
            raise ValueError("invalid completion or error response")
        if event.get("model") not in models:
            raise ValueError("unexpected response model")
        missing_allowed = allow_missing_object and not stream and "object" not in event
        if not missing_allowed and event.get("object") != ("chat.completion.chunk" if stream else "chat.completion"):
            raise ValueError("unexpected completion object")
        choices = event.get("choices")
        if not isinstance(choices, list) or len(choices) > 1:
            raise ValueError("expected one choice (or a streaming usage-only event)")
        for choice in choices:
            if choice.get("index") != 0:
                raise ValueError("unexpected choice index")
            message = choice.get("delta" if stream else "message")
            if not isinstance(message, dict):
                raise ValueError("missing message/delta")
            part = message.get("content", "")
            if part is not None:
                if not isinstance(part, str):
                    raise ValueError("non-text completion")
                if finished and part:
                    raise ValueError("content after finish_reason")
                content.append(part)
            if choice.get("finish_reason") is not None:
                if choice["finish_reason"] not in ("stop", "length"):
                    raise ValueError("unexpected finish_reason")
                finished = True
        if event.get("usage") is not None:
            usage = event["usage"]
            keys = ("prompt_tokens", "completion_tokens", "total_tokens")
            if not isinstance(usage, dict) or any(type(usage.get(k)) is not int or usage[k] < 0 for k in keys):
                raise ValueError("invalid token usage")
            if usage["total_tokens"] != usage["prompt_tokens"] + usage["completion_tokens"]:
                raise ValueError("inconsistent token usage")
            usage = {k: usage[k] for k in keys}
    if not finished or not "".join(content):
        raise ValueError("empty or unfinished completion")
    return {"content": "".join(content), "usage": usage}


def probe(url: str, key: str, body: dict, models: set[str], *, allow_missing_object: bool = False) -> dict:
    request = urllib.request.Request(
        url, json.dumps(body).encode(),
        {"Authorization": f"Bearer {key}", "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(request, timeout=60) as response:
        if response.status != 200:
            raise ValueError(f"expected HTTP 200, received {response.status}")
        data = response.read(MAX_RESPONSE + 1)
        return validate_response(data, response.headers.get("Content-Type", ""), body["stream"], models,
                                 allow_missing_object=allow_missing_object)


def invalid_reasons(sample: dict) -> list[str]:
    reasons = []
    if sample["requests"] <= 0 or sample["requests_per_second"] <= 0:
        reasons.append("no completed load")
    if sample["non_2xx_responses"] or sample.get("http_errors", 0):
        reasons.append("HTTP errors/redirects")
    if any(sample["socket_errors"].values()):
        reasons.append("socket errors/timeouts")
    if sample.get("protocol_errors", 0):
        reasons.append("response framing/content errors")
    if sample.get("validated_responses", -1) != sample["requests"]:
        reasons.append("response validation count mismatch")
    if not all(k in sample["latency_ms"] for k in ("p50", "p99")):
        reasons.append("missing latency samples")
    return reasons


def command_output(command: list[str], cwd: Path) -> str:
    result = subprocess.run(command, cwd=cwd, capture_output=True, text=True, timeout=30)
    if result.returncode:
        raise ValueError(f"evidence command failed: {' '.join(command[:3])}")
    return result.stdout.strip()


def manifest(root: Path, compose: list[str], services: list[str]) -> dict:
    """Never export resolved Compose config or unrestricted container environments."""
    images = {}
    containers = {}
    versions = {}
    version_commands = {"console": ["node", "--version"],
                        "control-plane": ["python", "--version"],
                        "postgres": ["postgres", "--version"],
                        "gateway": ["curl", "--version"]}
    config = json.loads(command_output(compose + ["config", "--format", "json"], root))
    for name in services:
        spec = config["services"][name]
        image = spec["image"]
        details = json.loads(command_output(["docker", "image", "inspect", image], root))[0]
        images[name] = {"tag": image, "id": details["Id"], "digests": details.get("RepoDigests", []),
                        "architecture": details["Architecture"]}
        if name == "litellm-rust":
            images[name]["source_build"] = spec["build"]
        if name == "wrk":
            versions[name] = command_output(["docker", "run", "--rm", "--network", "none",
                "--entrypoint", "apk", image, "--no-network", "list", "--installed", "wrk"], root)
        ids = command_output(compose + ["ps", "-q", name], root)
        if ids:
            d = json.loads(command_output(["docker", "inspect", ids.splitlines()[0]], root))[0]
            env = dict(x.split("=", 1) for x in d["Config"].get("Env", []) if "=" in x)
            h = d["HostConfig"]
            containers[name] = {
                "image_id": d["Image"], "tuning": {k: env[k] for k in TUNING if k in env},
                "cpuset": h.get("CpusetCpus"), "nano_cpus": h.get("NanoCpus"),
                "memory_limit": h.get("Memory"), "ulimits": h.get("Ulimits"),
            }
            if name in version_commands:
                versions[name] = command_output(["docker", "exec", d["Id"], *version_commands[name]], root)
    cpu = Path("/proc/cpuinfo")
    model = next((line.partition(":")[2].strip() for line in cpu.read_text().splitlines()
                  if line.startswith("model name")), platform.processor()) if cpu.exists() else platform.processor()
    mem = Path("/proc/meminfo")
    return {
        "git_sha": command_output(["git", "rev-parse", "HEAD"], root),
        "dirty": bool(command_output(["git", "status", "--porcelain", "--untracked-files=normal"], root)),
        "cpu_model": model, "logical_cpus": os.cpu_count(), "kernel": platform.release(),
        "os": platform.system(), "architecture": platform.machine(),
        "memory": mem.read_text().splitlines()[0] if mem.exists() else "record manually",
        "docker": command_output(["docker", "version", "--format", "{{.Server.Version}}"], root),
        "compose": command_output(compose[:compose.index("--profile")] + ["version", "--short"], root),
        "images": images, "containers": containers,
        "runtime_tool_versions": versions,
        "workload_sha256": hashlib.sha256((root / "gateway/bench/wrk_chat.lua").read_bytes()).hexdigest(),
        "method": "closed-loop wrk; pre/post semantic probes; per-response framing checks",
    }


class ResourceSampler:
    """Sample only this experiment's containers; no credentials or unrelated host processes."""

    def __init__(self, root: Path, compose: list[str], services: list[str]):
        self.root, self.samples = root, []
        self.project = json.loads(command_output(compose + ["config", "--format", "json"], root))["name"]
        self.ids = command_output(compose + ["ps", "-q", *services], root).splitlines()
        if not self.ids:
            raise ValueError("no benchmark containers available to sample")
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self._run, daemon=True)

    def _run(self):
        while not self.stop.is_set():
            try:
                load_ids = command_output(["docker", "ps", "-q", "--filter",
                    f"label=com.docker.compose.project={self.project}", "--filter",
                    "label=com.docker.compose.service=wrk"], self.root).splitlines()
                result = subprocess.run(["docker", "stats", "--no-stream", "--format", "{{json .}}",
                    *self.ids, *load_ids], cwd=self.root, capture_output=True, text=True, timeout=30)
                # A one-off wrk container can disappear while the final sample
                # is collected; retain the other containers' samples.
                text = result.stdout.strip()
                if not text:
                    raise ValueError("container resource sample unavailable")
                self.samples.append({"monotonic_seconds": time.monotonic(),
                                     "containers": [json.loads(x) for x in text.splitlines()]})
            except (ValueError, subprocess.TimeoutExpired) as error:
                self.samples.append({"error": str(error)})
            self.stop.wait(1)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.stop.set()
        self.thread.join(timeout=35)
