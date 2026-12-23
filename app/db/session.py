from sqlalchemy.ext.asyncio import AsyncSession, async_sessionmaker, create_async_engine

from app.core.config import get_settings

_engine = None


def get_engine():
    global _engine
    if _engine is None:
        _engine = create_async_engine(get_settings().database_url, echo=False)
    return _engine


def reset_engine() -> None:
    """For tests: drop the cached engine so new settings take effect."""
    global _engine
    _engine = None


async def init_db() -> None:
    from app.models import db  # noqa: F401

    async with get_engine().begin() as conn:
        await conn.run_sync(db.Base.metadata.create_all)


async def get_session():
    maker = async_sessionmaker(get_engine(), class_=AsyncSession, expire_on_commit=False)
    async with maker() as session:
        yield session
