#!/usr/bin/env python3
"""Issue an API key for a gateway that runs from a snapshot file (standalone mode).

    KOSMOY_GATEWAY_JWT_SECRET=<secret> scripts/gateway-key.py \\
        --snapshot gateway/examples/standalone/snapshot.json \\
        --gateway local --subject local-key-1

A gateway API key is an HS256 JWT signed with KOSMOY_GATEWAY_JWT_SECRET. Its
`vgw` claim names a gateway `id` in the snapshot and its `sub` claim names the
`token_subject` of one of that gateway's credentials. The gateway accepts the
key while that credential is in the active snapshot: remove the credential and
raise `revision` to revoke it.

With --snapshot, the script refuses to sign for a gateway or credential the file
does not contain. The secret is read from the environment, never from the
command line, so it does not land in shell history. Standard library only.

When the control plane runs, do not use this script: create keys from the
console or the API, which record them and return each key exactly once.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import hmac
import json
import os
import sys
from pathlib import Path

# The gateway verifies these values exactly (gateway/src/security/jwt.zig).
ISSUER = "kosmoy-gateway"
AUDIENCE = "kosmoy-gateway-chat"
MIN_SECRET_BYTES = 32
MAX_IDENTITY_BYTES = 64
SECRET_ENV = "KOSMOY_GATEWAY_JWT_SECRET"


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def compact_json(value: dict[str, str]) -> bytes:
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def issue(secret: bytes, gateway_id: str, subject: str) -> str:
    header = b64url(compact_json({"alg": "HS256", "typ": "JWT"}))
    claims = b64url(
        compact_json({"iss": ISSUER, "aud": AUDIENCE, "sub": subject, "vgw": gateway_id})
    )
    signing_input = f"{header}.{claims}".encode("ascii")
    signature = hmac.new(secret, signing_input, hashlib.sha256).digest()
    return f"{header}.{claims}.{b64url(signature)}"


def check_identity(name: str, value: str) -> None:
    size = len(value.encode("utf-8"))
    if size == 0 or size > MAX_IDENTITY_BYTES:
        sys.exit(f"--{name} must be 1 to {MAX_IDENTITY_BYTES} bytes of UTF-8")


def check_snapshot(path: Path, gateway_id: str, subject: str) -> None:
    try:
        snapshot = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        sys.exit(f"cannot read {path}: {error}")
    gateways = {item.get("id"): item for item in snapshot.get("gateways", [])}
    gateway = gateways.get(gateway_id)
    if gateway is None:
        known = ", ".join(sorted(str(key) for key in gateways)) or "none"
        sys.exit(f"{path} has no gateway with id {gateway_id!r} (gateways: {known})")
    subjects = {item.get("token_subject") for item in gateway.get("credentials", [])}
    if subject not in subjects:
        known = ", ".join(sorted(str(key) for key in subjects)) or "none"
        sys.exit(
            f"gateway {gateway_id!r} in {path} has no credential with token_subject "
            f"{subject!r} (token subjects: {known})"
        )


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Issue an API key for a standalone Kosmoy Zig AI Gateway.",
        epilog=f"The signing secret is read from {SECRET_ENV}.",
    )
    parser.add_argument("--gateway", required=True, help="gateway id in the snapshot")
    parser.add_argument("--subject", required=True, help="credential token_subject")
    parser.add_argument("--snapshot", type=Path, help="snapshot file to check the ids against")
    args = parser.parse_args()

    secret = os.environ.get(SECRET_ENV, "").encode("utf-8")
    if len(secret) < MIN_SECRET_BYTES:
        sys.exit(f"{SECRET_ENV} must be set to at least {MIN_SECRET_BYTES} bytes")
    check_identity("gateway", args.gateway)
    check_identity("subject", args.subject)
    if args.snapshot is not None:
        check_snapshot(args.snapshot, args.gateway, args.subject)
    print(issue(secret, args.gateway, args.subject))


if __name__ == "__main__":
    main()
