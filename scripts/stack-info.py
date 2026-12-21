#!/usr/bin/env python3
"""Display selected fields, never the complete resolved Compose configuration."""
import json
import os
import shlex
import subprocess

config = json.loads(subprocess.check_output(
    shlex.split(os.environ.get("COMPOSE", "docker compose")) + ["config", "--format", "json"],
    text=True,
))
print("\nKosmoy Zig AI Gateway is up.\n")
for name in ("console", "gateway", "control-plane"):
    port = config["services"][name]["ports"][0]
    host = port.get("host_ip", "127.0.0.1")
    if host == "0.0.0.0":
        host = "127.0.0.1"
    print(f"  {name:<16} http://{host}:{port['published']}")
password = config["services"]["control-plane"]["environment"]["KOSMOY_CONTROL_PLANE_BOOTSTRAP_PASSWORD"]
print(f"\nInitial administrator login: administrator / {password}")
print("Existing database passwords are not overwritten; use the current password if changed.")
print("Benchmark: make bench-mock needs no provider credentials.\n")
