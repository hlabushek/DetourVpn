#!/usr/bin/env bash
# Re-enable sign-in and Windows tunnels on the new beta API host after a restore lost the old secrets.
#
# Owner runs this as root on the API host, with a TTY (ssh -t) so the bot token can be typed hidden.
# Dry run by default; --apply writes api.env (a backup is kept) and restarts the API.
#
#   bash beta_auth_setup.sh --bot-username BOTNAME --public-origin https://IPV4
#   bash beta_auth_setup.sh --bot-username BOTNAME --public-origin https://IPV4 --apply
#
# Needs /root/restore/window-manifest.json (the node tunnel list, public keys and endpoints only).
# Generates a NEW admin encryption key. The old one is lost, so admin 2FA must be enrolled again.
#
# Output: fixed labels and states only. No token, key or file contents.
set -Eeuo pipefail
export LC_ALL=C
umask 077

API_ENV=/etc/detourvpn-beta/api.env
MANIFEST_SRC=/root/restore/window-manifest.json
MANIFEST=/etc/detourvpn-beta/window-manifest.json
PY=/opt/detourvpn-beta/.venv/bin/python
READY_URL=http://127.0.0.1:28000/api/v1/ready
IPV4_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}$'

say() { printf '%s\n' "$*"; }
fail() { printf 'refused=%s\n' "$1" >&2; exit 1; }

apply=0
bot_username=""
public_origin=""
while (($#)); do
  case "$1" in
    --apply) apply=1 ;;
    --bot-username) bot_username=${2:-}; shift ;;
    --public-origin) public_origin=${2:-}; shift ;;
    *) printf 'usage: %s --bot-username NAME --public-origin https://IPV4 [--apply]\n' "$0" >&2; exit 2 ;;
  esac
  shift
done

# ---- preflight (read-only) -------------------------------------------------------------------
[[ "$(id -u)" == 0 ]] || fail not_root
test -r "$API_ENV" || fail api_env_missing
test -r "$MANIFEST_SRC" || fail manifest_missing_copy_to_restore_folder
test -x "$PY" || fail api_python_missing
[[ "$bot_username" =~ ^[A-Za-z0-9_]{5,}$ ]] || fail bot_username_missing_or_invalid
[[ "$public_origin" =~ ^https://([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || fail public_origin_must_be_https_ipv4
ip_only=${public_origin#https://}
[[ "$ip_only" =~ $IPV4_RE ]] || fail public_origin_invalid
"$PY" -c 'import json,sys; json.load(open(sys.argv[1]))' "$MANIFEST_SRC" || fail manifest_not_valid_json

say "preflight=ok"
say "plan: back up $API_ENV, then set sign-in, closed environment, public origin $public_origin"
say "plan: bot username $bot_username (token typed hidden at the prompt, never printed)"
say "plan: generate a NEW admin encryption key (old one lost; admin 2FA must be enrolled again)"
say "plan: install window manifest to $MANIFEST and enable window tunnels"
say "plan: restart detourvpn-beta-api and check $READY_URL"

if (( apply == 0 )); then
  say "auth_setup=dry_run (nothing changed; run again with --apply)"
  exit 0
fi

# ---- 1. bot token (hidden prompt) -------------------------------------------------------------
if [[ ! -t 0 ]]; then fail token_prompt_needs_ssh_t; fi
read -r -s -p "Bot token (hidden): " bot_token
printf '\n'
[[ "$bot_token" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] || fail bot_token_format_invalid
bot_id=${bot_token%%:*}
say "step=bot_token_ok"

# ---- 2. new admin encryption key (kept in a variable, never printed) --------------------------
admin_key=$("$PY" -c 'from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())')
[[ -n "$admin_key" ]] || fail admin_key_generation_failed
say "step=admin_key_generated"

# ---- 3. api.env: back up, drop the keys we manage, append the new block -----------------------
backup="$API_ENV.bak-$(date -u +%Y%m%dT%H%M%SZ)"
cp -a -- "$API_ENV" "$backup"

# Auth secrets: keep existing values if they are valid (43-128 URL-safe chars), otherwise generate.
# Values are never printed.
secret_ok() { [[ "$1" =~ ^[A-Za-z0-9_-]{43,128}$ ]]; }
old_pepper=$(grep -E '^VPN_AUTH_PEPPER=' "$API_ENV" | tail -n 1 | cut -d= -f2- || true)
old_webhook=$(grep -E '^VPN_TELEGRAM_WEBHOOK_SECRET=' "$API_ENV" | tail -n 1 | cut -d= -f2- || true)
auth_pepper=$old_pepper
webhook_secret=$old_webhook
secret_ok "$auth_pepper" || auth_pepper=$("$PY" -c 'import secrets; print(secrets.token_urlsafe(48))')
secret_ok "$webhook_secret" || webhook_secret=$("$PY" -c 'import secrets; print(secrets.token_urlsafe(48))')
say "step=auth_secrets_ok"

tmp_env=$(mktemp /etc/detourvpn-beta/.api.env.XXXXXX)
grep -v -E '^(VPN_ENVIRONMENT|VPN_ENABLE_AUTH|VPN_PUBLIC_ORIGIN|VPN_TELEGRAM_BOT_TOKEN|VPN_TELEGRAM_BOT_USERNAME|VPN_TELEGRAM_BOT_ID|VPN_ENABLE_WINDOW_TUNNELS|VPN_WINDOW_MANIFEST_FILE|VPN_ADMIN_ENCRYPTION_KEY|VPN_ENABLE_ADMIN|VPN_ENABLE_MINI_APP|VPN_BETA_INVITES_ONLY|VPN_AUTH_PEPPER|VPN_TELEGRAM_WEBHOOK_SECRET)=' "$API_ENV" > "$tmp_env" || true
{
  printf 'VPN_ENVIRONMENT=closed\n'
  printf 'VPN_ENABLE_AUTH=true\n'
  printf 'VPN_PUBLIC_ORIGIN=%s\n' "$public_origin"
  printf 'VPN_TELEGRAM_BOT_TOKEN=%s\n' "$bot_token"
  printf 'VPN_TELEGRAM_BOT_USERNAME=%s\n' "$bot_username"
  printf 'VPN_TELEGRAM_BOT_ID=%s\n' "$bot_id"
  printf 'VPN_ENABLE_WINDOW_TUNNELS=true\n'
  printf 'VPN_WINDOW_MANIFEST_FILE=%s\n' "$MANIFEST"
  printf 'VPN_ADMIN_ENCRYPTION_KEY=%s\n' "$admin_key"
  printf 'VPN_ENABLE_ADMIN=false\n'
  printf 'VPN_ENABLE_MINI_APP=false\n'
  printf 'VPN_BETA_INVITES_ONLY=false\n'
  printf 'VPN_AUTH_PEPPER=%s\n' "$auth_pepper"
  printf 'VPN_TELEGRAM_WEBHOOK_SECRET=%s\n' "$webhook_secret"
} >> "$tmp_env"
chmod 0600 "$tmp_env"
mv -f -- "$tmp_env" "$API_ENV"
unset bot_token admin_key
say "step=api_env_ok backup=$(basename "$backup")"

# ---- 4. manifest (readable by the API service user, not by others) ---------------------------
install -o root -g detourvpn-beta -m 0640 "$MANIFEST_SRC" "$MANIFEST"
say "step=manifest_ok"

# ---- 5. restart and check ---------------------------------------------------------------------
systemctl reset-failed detourvpn-beta-api.service 2>/dev/null || true
systemctl restart detourvpn-beta-api.service
ready=000
for _ in $(seq 1 20); do
  sleep 2
  ready=$(curl -s -o /dev/null -w '%{http_code}' "$READY_URL" || true)
  if [[ "$ready" == 200 ]]; then break; fi
done
if [[ "$ready" == 200 ]]; then
  say "step=api_ready_ok"
else
  say "step=api_not_ready http_code=$ready"
  say "check: journalctl -u detourvpn-beta-api.service -n 8 --no-pager | cut -c1-160  (send only error names)"
  exit 1
fi
say "auth_setup=done"
say "next: enroll admin 2FA again (owner, interactive), then check node sessions"
