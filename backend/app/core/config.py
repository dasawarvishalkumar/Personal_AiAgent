from functools import lru_cache

from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_file=".env", extra="ignore")

    app_env: str = "development"
    app_name: str = "vyuan"
    api_host: str = "0.0.0.0"
    api_port: int = 8000

    database_url: str = "sqlite+aiosqlite:///./vyuan.db"

    model_provider: str = "mock"
    model_fallback_provider: str = ""
    # Extra providers to try, in order, after the primary + fallback.
    # Anything configured but not listed is appended automatically.
    model_chain: str = ""

    gemini_api_key: str = ""
    gemini_model: str = "gemini-3-flash-preview"
    # Gemini quotas are tracked PER MODEL, so when the main model's free/daily
    # limit is used up a sibling model usually still has quota. Tried in order,
    # before moving on to another vendor. A retired name just gets benched (404).
    gemini_fallback_models: str = "gemini-3.1-flash-lite,gemini-3.5-flash-lite"
    # Reasoning effort per agent step: minimal | low | medium | high ("" = model default).
    gemini_thinking_level: str = "low"
    openai_api_key: str = ""
    openai_model: str = "gpt-4o-mini"
    openai_stt_model: str = "whisper-1"
    # Groq: very fast; also provides Whisper speech-to-text.
    groq_api_key: str = ""
    groq_model: str = "llama-3.3-70b-versatile"
    groq_stt_model: str = "whisper-large-v3-turbo"
    # Cloudflare Workers AI (OpenAI-compatible endpoint). Needs both values.
    cloudflare_account_id: str = ""
    cloudflare_api_token: str = ""
    cloudflare_model: str = "@cf/meta/llama-3.3-70b-instruct-fp8-fast"
    ollama_base_url: str = "http://127.0.0.1:11434"
    ollama_model: str = "qwen2.5:3b"

    auth_secret: str = ""
    # Owner-only key for minting pairing codes on a hosted server (no localhost
    # there). Empty/short = endpoint disabled. Use 24+ random characters.
    admin_key: str = ""
    pairing_code_ttl_seconds: int = 300
    # Home-network convenience: a phone on the same private Wi-Fi may pair
    # without a code. Anyone on that network could, so it is opt-in.
    lan_auto_pair: bool = False
    log_level: str = "INFO"


@lru_cache
def get_settings() -> Settings:
    return Settings()
