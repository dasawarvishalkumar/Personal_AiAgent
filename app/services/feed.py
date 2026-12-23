"""Home-screen feed: local weather + live news (AI and top stories).

All sources are free and keyless (Open-Meteo, BigDataCloud, Google News RSS,
The Verge, Hacker News). Each source can fail independently — the feed returns
whatever worked. Results are cached briefly so opening the app is instant and
we stay polite to the sources. Only http(s) links are passed on to the phone.
"""

import asyncio
import logging
import re
import time
import xml.etree.ElementTree as ET
from email.utils import parsedate_to_datetime
from urllib.parse import urlparse

import httpx

log = logging.getLogger("vyuan.feed")

_UA = {"User-Agent": "Mozilla/5.0 (compatible; vyuan-assistant/1.0)"}
_TIMEOUT = httpx.Timeout(8.0, connect=4.0)
_MAX_BYTES = 2_000_000
NEWS_TTL = 600.0
WEATHER_TTL = 900.0

_cache: dict[str, tuple[float, object]] = {}


def _cached(key: str, ttl: float):
    hit = _cache.get(key)
    if hit and time.monotonic() - hit[0] < ttl:
        return hit[1]
    return None


def _store(key: str, value):
    _cache[key] = (time.monotonic(), value)
    return value


def clear_cache() -> None:
    _cache.clear()


# ------------------------------------------------------------------ weather

# WMO weather interpretation codes -> (text, icon)
_WMO = {
    0: ("Clear sky", "clear"), 1: ("Mostly clear", "clear"), 2: ("Partly cloudy", "partly"),
    3: ("Overcast", "cloud"), 45: ("Fog", "fog"), 48: ("Fog", "fog"),
    51: ("Light drizzle", "rain"), 53: ("Drizzle", "rain"), 55: ("Heavy drizzle", "rain"),
    56: ("Freezing drizzle", "rain"), 57: ("Freezing drizzle", "rain"),
    61: ("Light rain", "rain"), 63: ("Rain", "rain"), 65: ("Heavy rain", "rain"),
    66: ("Freezing rain", "rain"), 67: ("Freezing rain", "rain"),
    71: ("Light snow", "snow"), 73: ("Snow", "snow"), 75: ("Heavy snow", "snow"),
    77: ("Snow grains", "snow"), 80: ("Rain showers", "rain"), 81: ("Rain showers", "rain"),
    82: ("Violent showers", "rain"), 85: ("Snow showers", "snow"), 86: ("Snow showers", "snow"),
    95: ("Thunderstorm", "storm"), 96: ("Thunderstorm with hail", "storm"),
    99: ("Thunderstorm with hail", "storm"),
}


def describe_code(code: int | None) -> tuple[str, str]:
    return _WMO.get(code if code is not None else -1, ("—", "cloud"))


async def _place_name(client: httpx.AsyncClient, lat: float, lon: float) -> str:
    try:
        r = await client.get(
            "https://api.bigdatacloud.net/data/reverse-geocode-client",
            params={"latitude": lat, "longitude": lon, "localityLanguage": "en"},
        )
        r.raise_for_status()
        j = r.json()
        city = j.get("city") or j.get("locality") or ""
        state = j.get("principalSubdivision") or ""
        return ", ".join(x for x in (city, state) if x) or "Your location"
    except Exception as exc:  # noqa: BLE001
        log.info("reverse geocode failed: %s", type(exc).__name__)
        return "Your location"


async def fetch_weather(lat: float, lon: float) -> dict | None:
    key = f"w:{round(lat, 2)}:{round(lon, 2)}"
    if (c := _cached(key, WEATHER_TTL)) is not None:
        return c  # type: ignore[return-value]
    try:
        async with httpx.AsyncClient(
            timeout=_TIMEOUT, headers=_UA, follow_redirects=True
        ) as client:
            wx, place = await asyncio.gather(
                client.get(
                    "https://api.open-meteo.com/v1/forecast",
                    params={
                        "latitude": lat, "longitude": lon, "timezone": "auto",
                        "forecast_days": 5,
                        "current": "temperature_2m,apparent_temperature,relative_humidity_2m,"
                                   "weather_code,wind_speed_10m,is_day",
                        "daily": "weather_code,temperature_2m_max,temperature_2m_min,"
                                 "precipitation_probability_max",
                    },
                ),
                _place_name(client, lat, lon),
            )
        wx.raise_for_status()
        j = wx.json()
        cur = j["current"]
        text, icon = describe_code(cur.get("weather_code"))
        d = j["daily"]
        days = []
        for i, date in enumerate(d["time"]):
            t, ic = describe_code(d["weather_code"][i])
            days.append({
                "date": date,
                "max": round(d["temperature_2m_max"][i]),
                "min": round(d["temperature_2m_min"][i]),
                "rain_chance": d["precipitation_probability_max"][i] or 0,
                "text": t, "icon": ic,
            })
        return _store(key, {
            "location": place,
            "current": {
                "temp": round(cur["temperature_2m"]),
                "feels": round(cur["apparent_temperature"]),
                "humidity": round(cur["relative_humidity_2m"]),
                "wind": round(cur["wind_speed_10m"]),
                "text": text, "icon": icon, "is_day": bool(cur.get("is_day", 1)),
            },
            "daily": days,
        })
    except Exception as exc:  # noqa: BLE001
        log.warning("weather unavailable: %s", type(exc).__name__)
        return None


# --------------------------------------------------------------------- news


def _safe_url(u: str) -> str:
    return u if urlparse(u).scheme in ("http", "https") else ""


def _local(tag: str) -> str:
    return tag.rsplit("}", 1)[-1]


def _when(text: str) -> float:
    try:
        return parsedate_to_datetime(text).timestamp()
    except Exception:  # noqa: BLE001
        pass
    try:
        from datetime import datetime

        return datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()
    except Exception:  # noqa: BLE001
        return 0.0


def parse_feed(xml_text: str, default_source: str = "") -> list[dict]:
    """RSS 2.0 or Atom -> [{title, source, url, ts}]."""
    try:
        root = ET.fromstring(xml_text)
    except ET.ParseError:
        return []
    out: list[dict] = []
    for el in root.iter():
        if _local(el.tag) not in ("item", "entry"):
            continue
        title = link = source = date = ""
        for ch in el:
            n = _local(ch.tag)
            if n == "title":
                title = (ch.text or "").strip()
            elif n == "link":
                link = (ch.get("href") or ch.text or "").strip() or link
            elif n == "source":
                source = (ch.text or "").strip()
            elif n in ("pubDate", "published", "updated", "date") and not date:
                date = (ch.text or "").strip()
        if not title or not _safe_url(link):
            continue
        # Google News appends " - Publisher" to the headline
        if not source and " - " in title:
            title, _, source = title.rpartition(" - ")
        out.append({
            "title": re.sub(r"\s+", " ", title),
            "source": source or default_source,
            "url": link,
            "ts": _when(date),
        })
    return out


async def _get_text(client: httpx.AsyncClient, url: str) -> str:
    r = await client.get(url)
    r.raise_for_status()
    return r.text[:_MAX_BYTES]


async def _rss(client: httpx.AsyncClient, url: str, source: str, limit: int) -> list[dict]:
    try:
        return parse_feed(await _get_text(client, url), source)[:limit]
    except Exception as exc:  # noqa: BLE001
        log.info("feed %s unavailable: %s", source, type(exc).__name__)
        return []


async def _hn(client: httpx.AsyncClient, limit: int) -> list[dict]:
    try:
        r = await client.get(
            "https://hn.algolia.com/api/v1/search",
            params={
                "query": "AI OR LLM OR OpenAI OR Gemini OR Anthropic OR Claude",
                "tags": "story", "numericFilters": "points>50", "hitsPerPage": limit,
            },
        )
        r.raise_for_status()
        return [
            {
                "title": h["title"],
                "source": "Hacker News",
                "url": _safe_url(h.get("url") or "")
                or f"https://news.ycombinator.com/item?id={h['objectID']}",
                "ts": float(h.get("created_at_i") or 0),
            }
            for h in r.json().get("hits", []) if h.get("title")
        ]
    except Exception as exc:  # noqa: BLE001
        log.info("hacker news unavailable: %s", type(exc).__name__)
        return []


def _merge(*lists: list[dict], limit: int) -> list[dict]:
    seen: set[str] = set()
    merged: list[dict] = []
    for item in sorted((i for l in lists for i in l), key=lambda i: -i["ts"]):
        k = re.sub(r"\W+", "", item["title"].lower())[:60]
        if k in seen:
            continue
        seen.add(k)
        merged.append(item)
    return merged[:limit]


_AI_QUERY = "(AI OR \"artificial intelligence\" OR LLM OR OpenAI OR Gemini OR Anthropic OR ChatGPT) when:2d"


async def fetch_news() -> dict:
    if (c := _cached("news", NEWS_TTL)) is not None:
        return c  # type: ignore[return-value]
    from urllib.parse import quote

    async with httpx.AsyncClient(timeout=_TIMEOUT, headers=_UA, follow_redirects=True) as client:
        ai_google, ai_verge, ai_hn, top_google, top_toi = await asyncio.gather(
            _rss(client, f"https://news.google.com/rss/search?q={quote(_AI_QUERY)}&hl=en-IN&gl=IN&ceid=IN:en", "Google News", 10),
            _rss(client, "https://www.theverge.com/rss/ai-artificial-intelligence/index.xml", "The Verge", 8),
            _hn(client, 8),
            _rss(client, "https://news.google.com/rss?hl=en-IN&gl=IN&ceid=IN:en", "Google News", 10),
            _rss(client, "https://timesofindia.indiatimes.com/rssfeedstopstories.cms", "Times of India", 8),
        )
    data = {
        "ai": _merge(ai_verge, ai_hn, ai_google, limit=8),
        "top": _merge(top_google, top_toi, limit=8),
    }
    if not data["ai"] and not data["top"]:
        return data  # don't cache a total failure
    return _store("news", data)


async def build_feed(lat: float | None, lon: float | None) -> dict:
    weather_task = fetch_weather(lat, lon) if lat is not None and lon is not None else None
    news, weather = await asyncio.gather(
        fetch_news(), weather_task if weather_task else asyncio.sleep(0, result=None)
    )
    return {
        "weather": weather,
        "needs_location": lat is None or lon is None,
        "news": news,
        "updated": int(time.time()),
    }
