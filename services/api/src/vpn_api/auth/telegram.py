"""Narrow Bot API sender. No URL/body/exception logging and no automatic send retries."""

import json
import urllib.error
import urllib.request
from typing import Any, Protocol

from pydantic import SecretStr


class DeliveryUnknown(Exception):
    pass


class Sender(Protocol):
    def send(self, chat_id: int, text: str, reply_markup: dict[str, Any] | None = None) -> None: ...

    def answer_callback(self, callback_id: str) -> None: ...


class TelegramSender:
    def __init__(self, bot_token: SecretStr) -> None:
        self._token = bot_token

    def send(self, chat_id: int, text: str, reply_markup: dict[str, Any] | None = None) -> None:
        payload: dict[str, Any] = {"chat_id": chat_id, "text": text, "protect_content": True}
        if reply_markup is not None:
            payload["reply_markup"] = reply_markup
        self._call("sendMessage", payload)

    def answer_callback(self, callback_id: str) -> None:
        self._call("answerCallbackQuery", {"callback_query_id": callback_id})

    def _call(self, method: str, payload: dict[str, Any]) -> None:
        request = urllib.request.Request(
            "https://api.telegram.org/bot" + self._token.get_secret_value() + "/" + method,
            data=json.dumps(payload).encode(),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        # Disable environment proxies and redirects: token-bearing URLs stay on this origin.
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
        try:
            with opener.open(request, timeout=8) as response:  # noqa: S310 - fixed HTTPS origin
                result = json.loads(response.read(64 * 1024))
                if (
                    response.status != 200
                    or not isinstance(result, dict)
                    or result.get("ok") is not True
                ):
                    raise DeliveryUnknown
        except (OSError, ValueError, urllib.error.URLError):
            raise DeliveryUnknown from None


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args: object, **kwargs: object) -> None:
        return None
