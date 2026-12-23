import re

from app.core.config import get_settings
from app.providers.openai import OpenAIProvider, _placeholder

_ACCOUNT_RE = re.compile(r"^[0-9a-fA-F]{32}$")


class CloudflareProvider(OpenAIProvider):
    """Cloudflare Workers AI through its OpenAI-compatible endpoint.
    Needs an account id and an API token with the "Workers AI" permission."""

    name = "cloudflare"

    def _key(self) -> str:
        return get_settings().cloudflare_api_token

    def _model(self) -> str:
        return get_settings().cloudflare_model

    def _chat_url(self) -> str:
        acct = get_settings().cloudflare_account_id.strip()
        return f"https://api.cloudflare.com/client/v4/accounts/{acct}/ai/v1/chat/completions"

    def _stt(self):
        return None  # chat only

    def configured(self) -> bool:
        acct = get_settings().cloudflare_account_id.strip()
        return not _placeholder(self._key()) and bool(_ACCOUNT_RE.match(acct))
