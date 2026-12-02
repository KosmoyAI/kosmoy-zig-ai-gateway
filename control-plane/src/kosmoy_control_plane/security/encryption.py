import json
import os
from base64 import urlsafe_b64decode, urlsafe_b64encode
from hashlib import sha256
from typing import Any

from cryptography.hazmat.primitives.ciphers.aead import AESGCM


class SecretBox:
    def __init__(self, secret: str) -> None:
        self._cipher = AESGCM(sha256(secret.encode()).digest())

    def encrypt_json(self, value: dict[str, Any]) -> bytes:
        nonce = os.urandom(12)
        plaintext = json.dumps(value, separators=(",", ":"), sort_keys=True).encode()
        ciphertext = self._cipher.encrypt(nonce, plaintext, b"kosmoy-control-plane:v1")
        envelope = {
            "version": 1,
            "nonce": urlsafe_b64encode(nonce).decode(),
            "ciphertext": urlsafe_b64encode(ciphertext).decode(),
        }
        return json.dumps(envelope, separators=(",", ":"), sort_keys=True).encode()

    def decrypt_json(self, envelope_bytes: bytes) -> dict[str, Any]:
        envelope = json.loads(envelope_bytes)
        if envelope.get("version") != 1:
            raise ValueError("unsupported encrypted value")
        plaintext = self._cipher.decrypt(
            urlsafe_b64decode(envelope["nonce"]),
            urlsafe_b64decode(envelope["ciphertext"]),
            b"kosmoy-control-plane:v1",
        )
        value = json.loads(plaintext)
        if not isinstance(value, dict):
            raise ValueError("encrypted value is not an object")
        return value
