import pytest


@pytest.fixture(autouse=True)
def _reset_security_state():
    """Shared in-memory limiter/lockout must not leak between tests."""
    from app.security.ratelimit import pair_lockout, rate_limiter

    from app.services import failover

    rate_limiter._hits.clear()
    pair_lockout._fails.clear()
    failover.reset()  # benched providers must not leak between tests
    yield
