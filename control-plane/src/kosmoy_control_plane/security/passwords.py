import asyncio
import os
from concurrent.futures import ThreadPoolExecutor

from argon2 import PasswordHasher
from argon2.exceptions import InvalidHashError, VerificationError, VerifyMismatchError

_hasher = PasswordHasher(time_cost=2, memory_cost=19_456, parallelism=1)
_dummy_hash = _hasher.hash("not-a-user-password")

# Argon2 is CPU bound and uses 19 MiB per hash. A dedicated pool keeps it off
# the event loop (argon2-cffi releases the GIL) and bounds concurrent hashes, so
# a burst of logins queues here instead of stalling every request or memory.
MAX_CONCURRENT_HASHES = min(4, os.cpu_count() or 1)
_pool = ThreadPoolExecutor(max_workers=MAX_CONCURRENT_HASHES, thread_name_prefix="argon2")


def _verify(password_hash: str | None, password: str) -> bool:
    candidate = password_hash or _dummy_hash
    try:
        valid = _hasher.verify(candidate, password)
    except (InvalidHashError, VerificationError, VerifyMismatchError):
        return False
    return bool(valid and password_hash is not None)


async def hash_password(password: str) -> str:
    return await asyncio.get_running_loop().run_in_executor(_pool, _hasher.hash, password)


async def verify_password(password_hash: str | None, password: str) -> bool:
    """Verify in constant work: an unknown user is checked against a dummy hash."""
    return await asyncio.get_running_loop().run_in_executor(_pool, _verify, password_hash, password)
