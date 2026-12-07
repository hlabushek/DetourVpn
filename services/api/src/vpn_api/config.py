from pathlib import Path
from typing import Literal

from pydantic import Field, IPvAnyAddress, SecretStr, field_validator, model_validator
from pydantic_settings import BaseSettings, SettingsConfigDict

from vpn_api.app_update import UPDATE_SIGNING_PUBLIC_KEY
from vpn_api.db.url import parse_database_url


class Settings(BaseSettings):
    """Local settings; database credentials must not appear in repr or validation text."""

    model_config = SettingsConfigDict(
        env_prefix="VPN_",
        env_file=".env",
        env_file_encoding="utf-8",
        extra="ignore",
        hide_input_in_errors=True,
    )

    environment: Literal["local", "test", "closed"] = "local"
    public_origin: str = ""
    enable_api_docs: bool = False
    enable_admin: bool = False
    closed_admin_only: bool = False
    admin_encryption_key: SecretStr | None = None
    database_url: SecretStr | None = None
    enable_auth: bool = False
    enable_mini_app: bool = False
    beta_invites_only: bool = False
    mini_app_static_dir: Path | None = None
    auth_pepper: SecretStr | None = None
    telegram_webhook_secret: SecretStr | None = None
    telegram_bot_token: SecretStr | None = None
    telegram_bot_username: str = ""
    telegram_bot_id: int = 0
    # Bot welcome menu links. Empty = the matching button is omitted. HTTPS only.
    telegram_mini_app_url: str = Field(default="", max_length=256)
    telegram_android_url: str = Field(default="", max_length=256)
    telegram_support_url: str = Field(default="", max_length=256)
    initial_quota_bytes: int = Field(default=0, ge=0, le=2**63 - 1)
    # Active devices per account; a later plan entitlement may replace it (ADR-093).
    device_limit: int = Field(default=5, ge=1, le=50)
    tunnel_profile_file: Path | None = Field(default=None, repr=False)
    # Latest-release manifest for the in-app updater (ADR-107). Unset = no update offered.
    app_update_manifest_file: Path | None = Field(default=None, repr=False)
    # Folder holding the release APK that the manifest points to (served at /api/v1/app/download/).
    app_update_download_dir: Path | None = Field(default=None, repr=False)
    # Ed25519 public key that must have signed it (ADR-107). Defaults to the key in the repo,
    # which is also compiled into the app; overriding it here cannot make the app accept it.
    app_update_public_key: str = Field(default=UPDATE_SIGNING_PUBLIC_KEY, max_length=44)
    enable_window_tunnels: bool = False
    window_manifest_file: Path | None = Field(default=None, repr=False)
    # ADR-115: list imported panel servers to devices and give Windows devices their VLESS
    # profile. Off by default: a panel link is one shared panel client and is not metered.
    deliver_panel_servers: bool = False
    # ADR-171: the local reverse proxy (Caddy) whose X-Forwarded-For is trusted for rate
    # limiting. Unset = never trust the header (direct peer only, the previous behaviour).
    trusted_proxy_address: IPvAnyAddress | None = None

    @field_validator("telegram_mini_app_url", "telegram_android_url", "telegram_support_url")
    @classmethod
    def validate_menu_url(cls, value: str) -> str:
        if value and not (value.startswith("https://") and value.isascii() and " " not in value):
            raise ValueError("Bot menu URLs must be HTTPS")
        return value

    @model_validator(mode="after")
    def validate_window_tunnels(self) -> "Settings":
        if self.enable_window_tunnels and (
            not self.enable_auth or self.window_manifest_file is None
        ):
            raise ValueError(
                "Window tunnels require authentication and explicit operator inventory"
            )
        if self.deliver_panel_servers and (
            not self.enable_window_tunnels or self.admin_encryption_key is None
        ):
            raise ValueError("Panel server delivery requires window tunnels and the admin key")
        return self

    @model_validator(mode="after")
    def validate_closed_environment(self) -> "Settings":
        if self.closed_admin_only and (
            self.environment != "closed" or self.enable_auth or not self.enable_admin
        ):
            raise ValueError(
                "Admin-only setup requires closed environment, admin and disabled auth"
            )
        if self.environment != "closed":
            return self
        from urllib.parse import urlsplit

        origin = urlsplit(self.public_origin)
        if (
            not (self.enable_auth or self.closed_admin_only)
            or self.database_url is None
            or self.enable_api_docs
            or origin.scheme != "https"
            or not origin.hostname
            or origin.username is not None
            or origin.password is not None
            or origin.path not in ("", "/")
            or origin.query
            or origin.fragment
        ):
            raise ValueError(
                "Closed operation requires auth or explicit admin setup, DB, HTTPS and no docs"
            )
        url = parse_database_url(self.database_url).url
        if url.username != "vpn_api" or not url.password:
            raise ValueError(
                "Closed operation requires the dedicated password-protected runtime role"
            )
        return self

    @field_validator("mini_app_static_dir", "window_manifest_file", mode="before")
    @classmethod
    def validate_static_dir(cls, value: object) -> object:
        # An empty env example must never turn into Path('.') and expose the checkout.
        if value == "":
            return None
        return value

    @field_validator("initial_quota_bytes", mode="before")
    @classmethod
    def validate_initial_quota(cls, value: object) -> int:
        # Env is textual; reject floats, bools, exponents and fractional coercion.
        if isinstance(value, str) and value.isascii() and value.isdecimal():
            return int(value)
        if type(value) is not int:
            raise ValueError("Initial quota must be an integer number of bytes")
        return value

    @model_validator(mode="after")
    def validate_auth(self) -> "Settings":
        if self.enable_admin:
            from cryptography.fernet import Fernet

            if self.database_url is None or self.admin_encryption_key is None:
                raise ValueError("Administration requires database and independent encryption key")
            try:
                Fernet(self.admin_encryption_key.get_secret_value().encode("ascii"))
            except (ValueError, UnicodeError):
                raise ValueError("Invalid administration encryption key") from None
        if self.enable_mini_app and not self.enable_auth:
            raise ValueError("Mini App requires authentication")
        if not self.enable_auth:
            return self
        import re

        if self.database_url is None:
            raise ValueError("Authentication requires a local database")
        for value in (self.auth_pepper, self.telegram_webhook_secret):
            if value is None or not re.fullmatch(
                r"[A-Za-z0-9_-]{43,128}", value.get_secret_value()
            ):
                raise ValueError("Authentication secrets require 43-128 URL-safe characters")
        token = self.telegram_bot_token
        if (
            self.telegram_bot_id <= 0
            or token is None
            or not re.fullmatch(
                str(self.telegram_bot_id) + r":[A-Za-z0-9_-]{30,128}", token.get_secret_value()
            )
            or not re.fullmatch(
                r"[A-Za-z][A-Za-z0-9_]{1,28}[Bb][Oo][Tt]", self.telegram_bot_username
            )
        ):
            raise ValueError("Authentication requires a matching Telegram bot configuration")
        return self

    @model_validator(mode="after")
    def validate_beta_invites(self) -> "Settings":
        if self.environment == "closed" and self.enable_mini_app and not self.beta_invites_only:
            raise ValueError("Closed Mini App requires beta invite enforcement")
        if self.beta_invites_only and (
            self.environment not in {"closed", "test"} or not self.enable_auth
        ):
            raise ValueError("Beta invite enforcement requires closed/test authenticated mode")
        return self

    @field_validator("database_url")
    @classmethod
    def validate_database_url(cls, value: SecretStr | None) -> SecretStr | None:
        if value is None or not value.get_secret_value():
            return None
        parse_database_url(value)
        return value
