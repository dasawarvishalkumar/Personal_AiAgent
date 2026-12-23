"""Security middleware: rate limit, body-size cap, response headers."""

import logging

from fastapi import Request
from fastapi.responses import JSONResponse
from starlette.middleware.base import BaseHTTPMiddleware

from app.security.ratelimit import rate_limiter

log = logging.getLogger("vyuan.security")

_MAX_BODY = 12 * 1024 * 1024  # 12 MB — covers STT uploads with headroom


class SecurityMiddleware(BaseHTTPMiddleware):
    async def dispatch(self, request: Request, call_next):
        ip = request.client.host if request.client else "unknown"
        path = request.url.path

        # body cap
        length = request.headers.get("content-length")
        if length and int(length) > _MAX_BODY:
            return JSONResponse(
                {"detail": "request too large"}, status_code=413
            )

        # rate limit (skip /health — load balancers poll it)
        if path != "/health":
            retry = rate_limiter.check(ip, path)
            if retry is not None:
                log.warning("rate limited %s on %s", ip, path)
                return JSONResponse(
                    {"detail": "rate limited", "retry_after": retry},
                    status_code=429,
                    headers={"Retry-After": str(retry)},
                )

        resp = await call_next(request)
        resp.headers["X-Content-Type-Options"] = "nosniff"
        resp.headers["Cache-Control"] = "no-store"
        resp.headers["X-Frame-Options"] = "DENY"
        return resp
