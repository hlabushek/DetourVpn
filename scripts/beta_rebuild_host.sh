#!/usr/bin/env bash
# Rebuild the closed beta API host on a NEW, empty Ubuntu 24.04 server from one owner-run script.
#
# Owner runs this as root on the NEW host. Dry run by default: checks inputs and prints the plan,
# changes nothing. Add --apply to make changes. Safe to run again (steps are idempotent or stop).
#
# Put these three files in /root/restore/ on the new host first (copy them yourself, e.g. scp):
#   1. detourvpn.dump      the DECRYPTED newest backup (pg_dump -Fc). Decrypt it on your PC with
#                          your age key into a folder you control. Never copy the age key itself
#                          to the server. Delete the plaintext dump from the server after the run.
#   2. api-src.tar.gz      source archive, made on your PC from the repo root. Commit the files first
#                          (the PostgreSQL scripts are not committed yet), then:
#                          git archive --format=tar.gz -o api-src.tar.gz HEAD services pyproject.toml uv.lock alembic.ini scripts infra/beta
#                          The script stops before any change if a required script is missing.
#   3. api.env             your API settings, WITHOUT any VPN_DATABASE_URL line (the script adds
#                          it). Filled on your PC from your own secrets. Never paste values in chat.
#
# What it does (in order):
#   - checks OS, root, inputs, and that the host is empty (no /opt/detourvpn-beta, no API unit)
#   - installs apt packages, a pinned uv (0.11.17, from pyproject.toml) and Python 3.13
#   - unpacks the source to /opt/detourvpn-beta and syncs the locked dependencies (uv.lock)
#   - runs scripts/beta_pg_install.sh --apply (PostgreSQL 18, loopback only, roles, database)
#   - restores the dump into the live database with scripts/beta_pg_restore_check.sh --into-live
#   - writes /etc/detourvpn-beta/api.env (your file + the local database URL), mode 600
#   - installs the API systemd unit from infra/beta, starts it and checks /api/v1/ready on loopback
#   - installs the daily local backup timer (scripts/beta_pg_backup.sh --install-timer)
#
# NOT done by this script (separate steps, need your decisions):
#   - Caddy and the public HTTPS certificate for the new server IP (infra/beta/Caddyfile.ip-closed).
#     Until then the API is reachable only on the server itself, so the phone app and Mini App
#     cannot reach it.
#   - Telegram bot / Mini App URL settings that point at the new address.
#   - VPN node servers. Each node is a separate server with its own install script.
#   - Off-server backup copy to Cloudflare R2 (scripts/beta_pg_offsite.sh): needs rclone config.
#
# Output: fixed labels and states only. No secrets, no connection strings, no dump contents.
set -Eeuo pipefail
export LC_ALL=C
umask 077
# The service runs as a non-root user with ProtectHome, so Python must not live under /root.
export UV_PYTHON_INSTALL_DIR=/opt/detourvpn-python

RESTORE_DIR=/root/restore
APP_DIR=/opt/detourvpn-beta
ENV_DIR=/etc/detourvpn-beta
ROLES_FILE=$ENV_DIR/db-roles.env
API_ENV=$ENV_DIR/api.env
UNIT_SRC=infra/beta/detourvpn-beta-api.service
UNIT_DST=/etc/systemd/system/detourvpn-beta-api.service
UV_VERSION=0.11.17
PY_VERSION=3.13
DUMP=$RESTORE_DIR/detourvpn.dump
SRC_TGZ=$RESTORE_DIR/api-src.tar.gz
OWNER_ENV=$RESTORE_DIR/api.env
READY_URL=http://127.0.0.1:28000/api/v1/ready

apply=0
case "${1:-}" in
  "") ;;
  --apply) apply=1 ;;
  *) printf 'usage: %s [--apply]\n' "$0" >&2; exit 2 ;;
esac

say() { printf '%s\n' "$*"; }
fail() { printf 'refused=%s\n' "$1" >&2; exit 1; }

# ---- preflight (read-only) -------------------------------------------------------------------
[[ "$(id -u)" == 0 ]] || fail not_root
grep -q '^VERSION_ID="24.04"' /etc/os-release || fail os_not_ubuntu_24_04
pre_restored=0
if [[ -r "$API_ENV" ]] && grep -Eq '^VPN_DATABASE_URL=.*@127\.0\.0\.1:5432/detourvpn$' "$API_ENV"; then pre_restored=1; fi
if (( pre_restored == 0 )); then [[ -f "$DUMP" ]] || fail missing_restore_dump_detourvpn_dump; fi
[[ -f "$SRC_TGZ" ]] || fail missing_source_archive_api_src
[[ -f "$OWNER_ENV" ]] || fail missing_owner_api_env
if grep -q '^VPN_DATABASE_URL=' "$OWNER_ENV"; then fail owner_env_must_not_contain_database_url; fi
archive_list=$(tar -tzf "$SRC_TGZ")
for needed in scripts/beta_pg_install.sh scripts/beta_pg_restore_check.sh scripts/beta_pg_backup.sh infra/beta/detourvpn-beta-api.service uv.lock pyproject.toml; do
  grep -qx "$needed" <<<"$archive_list" || grep -qx "./$needed" <<<"$archive_list" || fail "archive_missing_$(basename "$needed")"
done

say "preflight=ok"
say "plan: apt packages; uv $UV_VERSION; python $PY_VERSION; unpack source to $APP_DIR"
say "plan: beta_pg_install.sh --apply; beta_pg_restore_check.sh --into-live --apply"
say "plan: write $API_ENV (mode 600); install $UNIT_DST; start API; check $READY_URL"
say "plan: install backup timer (beta_pg_backup.sh --install-timer --apply)"

if (( apply == 0 )); then
  say "rebuild=dry_run (nothing changed; run again with --apply)"
  exit 0
fi

say "rebuild=apply"

# ---- 1. system packages and tools --------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq python3-venv python3-pip curl ca-certificates openssl >/dev/null
say "step=apt_ok"

BOOT=/root/.cache/detourvpn-uv-bootstrap
python3 -m venv "$BOOT"
"$BOOT/bin/pip" install -q "uv==$UV_VERSION"
UV="$BOOT/bin/uv"
"$UV" python install "$PY_VERSION" >/dev/null
say "step=uv_ok"

# ---- 2. unpack source and sync locked dependencies --------------------------------------------
install -d -o root -g root -m 0755 "$APP_DIR"
tar -xzf "$SRC_TGZ" -C "$APP_DIR"
test -f "$APP_DIR/pyproject.toml"
test -f "$APP_DIR/uv.lock"
# alembic.ini lives at the repo root; the readiness check cannot find migrations without it.
test -f "$APP_DIR/alembic.ini" || fail missing_alembic_ini_at_root
test -f "$APP_DIR/$UNIT_SRC"
for needed in scripts/beta_pg_install.sh scripts/beta_pg_restore_check.sh scripts/beta_pg_backup.sh; do
  test -f "$APP_DIR/$needed" || fail "missing_in_archive_$needed"
done
# Recreate the venv so its interpreter link points to /opt, not to /root from an earlier run.
rm -rf -- "$APP_DIR/.venv"
(
  cd "$APP_DIR"
  UV_PROJECT_ENVIRONMENT="$APP_DIR/.venv" "$UV" sync --frozen --no-dev --python "$PY_VERSION" >/dev/null
)
test -x "$APP_DIR/.venv/bin/python"
# umask 077 makes new files private; the service user must be able to read and run them.
chmod -R a+rX "$APP_DIR" /opt/detourvpn-python
say "check: api python is outside /root"
readlink -f "$APP_DIR/.venv/bin/python" | grep -q '^/opt/' || fail venv_python_not_under_opt
say "step=deps_ok"

if ! id detourvpn-beta >/dev/null 2>&1; then
  useradd --system --no-create-home --shell /usr/sbin/nologin detourvpn-beta
fi
install -d -o root -g root -m 0700 "$ENV_DIR"
chown -R root:root "$APP_DIR"
say "step=user_and_dirs_ok"

# ---- 3. PostgreSQL 18 (loopback) --------------------------------------------------------------
(cd "$APP_DIR" && bash scripts/beta_pg_install.sh --apply)
say "step=postgresql_ok"

# A re-run after a successful restore must not restore again (that would replace the live data).
already_restored=0
if [[ -r "$API_ENV" ]] && grep -Eq '^VPN_DATABASE_URL=.*@127\.0\.0\.1:5432/detourvpn$' "$API_ENV"; then
  already_restored=1
fi
if (( already_restored == 0 )); then
# The restore check needs an api.env that exists and has no local database URL yet.
# The owner file has no VPN_DATABASE_URL, so it is installed as-is here; step 5 adds the URL.
install -d -o root -g root -m 0700 "$ENV_DIR"
install -o root -g root -m 0600 "$OWNER_ENV" "$API_ENV"

# ---- 4. restore the dump into the live database ----------------------------------------------
(cd "$APP_DIR" && bash scripts/beta_pg_restore_check.sh --into-live --dump "$DUMP" --apply)
say "step=restore_ok"
else
  say "step=restore_skipped_already_restored"
fi

# ---- 5. API settings file (owner values + local database URL, from the roles file) -----------
api_pw=$(sed -n 's/^PG_API_PASSWORD=//p' "$ROLES_FILE")
[[ -n "$api_pw" ]] || fail roles_file_has_no_api_password
tmp_env=$(mktemp "$ENV_DIR/.api.env.XXXXXX")
{
  grep -v '^VPN_DATABASE_URL=' "$OWNER_ENV" || true
  printf 'VPN_DATABASE_URL=postgresql+psycopg://vpn_api:%s@127.0.0.1:5432/detourvpn\n' "$api_pw"
} > "$tmp_env"
chmod 0600 "$tmp_env"
mv -f "$tmp_env" "$API_ENV"
unset api_pw
say "step=api_env_ok"

# ---- 6. API service ---------------------------------------------------------------------------
install -o root -g root -m 0644 "$APP_DIR/$UNIT_SRC" "$UNIT_DST"
systemctl daemon-reload
systemctl enable detourvpn-beta-api.service >/dev/null 2>&1
systemctl restart detourvpn-beta-api.service

ready=000
for _ in $(seq 1 30); do
  ready=$(curl -s -o /dev/null -w '%{http_code}' "$READY_URL" || true)
  if [[ "$ready" == 200 ]]; then break; fi
  sleep 2
done
if [[ "$ready" == 200 ]]; then
  say "step=api_ready_ok"
else
  say "step=api_not_ready http_code=$ready"
  say "check: journalctl -u detourvpn-beta-api.service -n 50 --no-pager (review before sharing)"
  exit 1
fi

# ---- 7. daily local backup timer ---------------------------------------------------------------
(cd "$APP_DIR" && bash scripts/beta_pg_backup.sh --install-timer --apply)
say "step=backup_timer_ok"

say "rebuild=done_api_local_only"
say "next: delete the plaintext dump from $RESTORE_DIR once you have checked the counts"
say "next: Caddy and HTTPS, Telegram URLs, and node servers are separate steps"
