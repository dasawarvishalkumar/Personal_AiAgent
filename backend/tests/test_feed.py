import pytest

from app.services import feed
from tests.test_api import authed, client  # noqa: F401  (shared fixtures)

RSS = """<?xml version="1.0"?><rss><channel>
<item><title>OpenAI ships a new model - The Verge</title><link>https://example.com/a</link>
<pubDate>Thu, 18 Dec 2026 10:00:00 GMT</pubDate></item>
<item><title>Bad scheme</title><link>javascript:alert(1)</link></item>
<item><title>No link</title></item>
</channel></rss>"""

ATOM = """<?xml version="1.0"?><feed xmlns="http://www.w3.org/2005/Atom">
<entry><title>Gemini update</title><link href="https://example.com/b"/>
<published>2026-12-18T09:00:00Z</published></entry></feed>"""


def test_rss_parsing_splits_source_and_drops_unsafe_links():
    items = feed.parse_feed(RSS, "Fallback")
    assert len(items) == 1
    assert items[0]["title"] == "OpenAI ships a new model"
    assert items[0]["source"] == "The Verge"
    assert items[0]["url"].startswith("https://")
    assert items[0]["ts"] > 0


def test_atom_parsing():
    items = feed.parse_feed(ATOM, "The Verge")
    assert items[0]["url"] == "https://example.com/b" and items[0]["source"] == "The Verge"


def test_garbage_feed_is_empty():
    assert feed.parse_feed("<html><not xml") == []


def test_merge_dedupes_and_sorts_newest_first():
    a = [{"title": "Same story!", "source": "x", "url": "https://a", "ts": 1.0}]
    b = [{"title": "same story", "source": "y", "url": "https://b", "ts": 5.0},
         {"title": "Other", "source": "y", "url": "https://c", "ts": 3.0}]
    out = feed._merge(a, b, limit=5)
    assert [i["title"] for i in out] == ["same story", "Other"]


def test_weather_codes():
    assert feed.describe_code(0) == ("Clear sky", "clear")
    assert feed.describe_code(65)[1] == "rain"
    assert feed.describe_code(None)[0] == "—"


@pytest.mark.asyncio
async def test_feed_endpoint_survives_total_failure(authed, monkeypatch):
    feed.clear_cache()

    async def no_news():
        return {"ai": [], "top": []}

    async def no_weather(lat, lon):
        return None

    monkeypatch.setattr(feed, "fetch_news", no_news)
    monkeypatch.setattr(feed, "fetch_weather", no_weather)
    r = await authed.get("/api/v1/feed", params={"lat": 18.5, "lon": 73.8})
    assert r.status_code == 200
    body = r.json()
    assert body["weather"] is None and body["news"] == {"ai": [], "top": []}
    assert body["needs_location"] is False

    r = await authed.get("/api/v1/feed")
    assert r.json()["needs_location"] is True
    assert (await authed.get("/api/v1/feed", params={"lat": 999, "lon": 0})).status_code == 422
