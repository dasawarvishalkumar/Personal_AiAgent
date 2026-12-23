"""In-memory rate limiting — adequate for a single-user personal backend.

Sliding-window counters per (client IP, route class). Redis can replace this
if the deployment ever becomes multi-device/multi-user.
"""

import time
from collections import deque

# route prefix -> (max requests, window seconds)
RULES: list[tuple[str, int, int]] = [
    ("/api/v1/auth/pair", 10, 60),
    ("/api/v1/auth/pairing-code", 10, 60),
    ("/api/v1/stt", 30, 60),
    ("/api/v1/conversations", 120, 60),
]
_DEFAULT = ("/", 240, 60)


class RateLimiter:
    def __init__(self) -> None:
        self._hits: dict[tuple[str, str], deque[float]] = {}

    def _rule(self, path: str) -> tuple[str, int, int]:
        for prefix, limit, window in RULES:
            if path.startswith(prefix):
                return prefix, limit, window
        return _DEFAULT

    def check(self, ip: str, path: str) -> int | None:
        """Returns retry-after seconds if limited, else None."""
        prefix, limit, window = self._rule(path)
        key = (ip, prefix)
        now = time.monotonic()
        q = self._hits.setdefault(key, deque())
        while q and now - q[0] > window:
            q.popleft()
        if len(q) >= limit:
            return int(window - (now - q[0])) + 1
        q.append(now)
        return None


rate_limiter = RateLimiter()


class PairLockout:
    """Brute-force guard for pairing codes: N failures -> exponential lock."""

    MAX_FAILS = 5

    def __init__(self) -> None:
        self._fails: dict[str, tuple[int, float]] = {}  # ip -> (count, lock_until)

    def locked_for(self, ip: str) -> int:
        _, until = self._fails.get(ip, (0, 0.0))
        remaining = until - time.monotonic()
        return max(0, int(remaining))

    def record_failure(self, ip: str) -> None:
        count, _ = self._fails.get(ip, (0, 0.0))
        count += 1
        if count >= self.MAX_FAILS:
            # lock doubles per extra failure beyond MAX_FAILS: 60s, 120s, 240s…
            lock = 60.0 * (2 ** (count - self.MAX_FAILS))
            self._fails[ip] = (count, time.monotonic() + lock)
        else:
            self._fails[ip] = (count, 0.0)

    def reset(self, ip: str) -> None:
        self._fails.pop(ip, None)


pair_lockout = PairLockout()
