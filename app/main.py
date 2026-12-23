import logging
from contextlib import asynccontextmanager

from fastapi import FastAPI

from app.api.auth import router as auth_router
from app.api.routes import protected, router
from app.core.config import get_settings
from app.db.session import init_db
from app.security.middleware import SecurityMiddleware

settings = get_settings()
logging.basicConfig(level=settings.log_level)
log = logging.getLogger("vyuan")
# httpx logs full request URLs at INFO — Gemini's API key travels in the query
# string, so that would write the secret into every log. Keep it at WARNING.
for _noisy in ("httpx", "httpcore"):
    logging.getLogger(_noisy).setLevel(logging.WARNING)


@asynccontextmanager
async def lifespan(app: FastAPI):
    await init_db()
    if settings.api_host not in ("127.0.0.1", "localhost"):
        log.warning(
            "API bound to %s with NO TLS — acceptable on a trusted LAN only. "
            "For remote access use a VPN/tunnel (Tailscale, WireGuard) or a "
            "TLS-terminating proxy; never port-forward this to the internet.",
            settings.api_host,
        )
    if not settings.auth_secret or "CHANGE" in settings.auth_secret:
        log.warning("AUTH_SECRET is unset/placeholder — generate a real one")
    yield


app = FastAPI(title="vyuan backend", lifespan=lifespan)
app.add_middleware(SecurityMiddleware)
app.include_router(router)
app.include_router(auth_router)
app.include_router(protected)
