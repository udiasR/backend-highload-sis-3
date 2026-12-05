"""Small resilience toolkit: timeout + retry (backoff, jitter) + circuit breaker."""
import asyncio
import random
import time


class CircuitOpenError(Exception):
    pass


class CircuitBreaker:
    """closed -> (N failures) -> open -> (after reset_timeout) -> half-open -> closed/open."""

    def __init__(self, name: str, fail_threshold: int = 5, reset_timeout: float = 10.0):
        self.name = name
        self.fail_threshold = fail_threshold
        self.reset_timeout = reset_timeout
        self.failures = 0
        self.state = "closed"
        self.opened_at = 0.0

    async def call(self, fn, *args, **kwargs):
        if self.state == "open":
            if time.monotonic() - self.opened_at >= self.reset_timeout:
                self.state = "half-open"  # let a trial request through
            else:
                raise CircuitOpenError(self.name)
        try:
            result = await fn(*args, **kwargs)
        except Exception:
            self._on_failure()
            raise
        self._on_success()
        return result

    def _on_failure(self):
        self.failures += 1
        if self.state == "half-open" or self.failures >= self.fail_threshold:
            self.state = "open"
            self.opened_at = time.monotonic()

    def _on_success(self):
        self.failures = 0
        self.state = "closed"


async def with_timeout(coro, seconds: float):
    return await asyncio.wait_for(coro, timeout=seconds)


async def retry(fn, *args, attempts: int = 3, base: float = 0.05, cap: float = 1.0,
                retry_on=(Exception,), **kwargs):
    """Exponential backoff with full jitter. Only use for idempotent operations."""
    for i in range(attempts):
        try:
            return await fn(*args, **kwargs)
        except retry_on:
            if i == attempts - 1:
                raise
            await asyncio.sleep(random.uniform(0, min(cap, base * 2 ** i)))
