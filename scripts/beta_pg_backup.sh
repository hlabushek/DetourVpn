#!/usr/bin/env bash
# ADR-201: plain pg_dump backups of the self-hosted beta database.
#
# Owner runs this as root on the API host. Dry run by default; --apply makes changes.
#
#   beta_pg_backup.sh [--apply]
#       Daily local backup: pg_dump -Fc of the local detourvpn database (PostgreSQL 18,
#       connected as the postgres OS user over the Unix socket) into
#       /var/backups/detourvpn-db/detourvpn-<UTC>.dump. Keeps the newest 7 such files,
#       removes only older files matching detourvpn-*.dump in that directory.
#
#   beta_pg_backup.sh --neon-copy [--apply]
#       One-off copy from Neon for the migration: reads VPN_DATABASE_URL from
#       /etc/detourvpn-beta/api.env (read only, never printed) and writes
#       /var/backups/detourvpn-db/neon-<UTC>.dump. The password goes to pg_dump through its
#       environment, never on the command line. Refuses a loopback URL (that would mean the
#       cutover already happened). neon-*.dump files are never rotated automatically.
#       Each run transfers the whole database (about 420 MB) out of Neon.
#
#   beta_pg_backup.sh --install-timer [--apply]
#       Installs this script as /usr/local/sbin/detourvpn-beta-pg-backup and the units
#       detourvpn-beta-pg-backup.service / .timer (from scripts/systemd/ next to this
#       script) into /etc/systemd/system, then enables the timer.
#
# Files are root:root, directory mode 700, dump files mode 600. Output: fixed labels,
# file names and sizes only. No connection strings or passwords are printed.
# Off-server copies are the owner's job (see docs/runbooks/self-hosted-postgres-migration.md).
set -Eeuo pipefail
export LC_ALL=C
umask 077

PG_MAJOR=18
PG_PORT=5432
PG_BIN=/usr/lib/postgresql/${PG_MAJOR}/bin
DB_NAME=detourvpn
BACKUP_DIR=/var/backups/detourvpn-db
KEEP=7
API_ENV=/etc/detourvpn-beta/api.env
MIN_FREE_KIB=1000000
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

mode=local
apply=0
for arg in "$@"; do
  case "$arg" in
    --apply) apply=1 ;;
    --neon-copy) mode=neon ;;
    --install-timer) mode=timer ;;
    *) printf 'usage: %s [--neon-copy|--install-timer] [--apply]\n' "$0" >&2; exit 2 ;;
  esac
done

say() { printf '%s\n' "$*"; }
fail() { printf 'pg_backup=failed; reason=%s\n' "$1" >&2; exit 1; }

[[ "$(id -u)" == 0 ]] || fail root_required
[[ -x "$PG_BIN/pg_dump" ]] || fail "pg_dump_${PG_MAJOR}_missing"

stamp=$(date -u +%Y%m%dT%H%M%SZ)

ensure_dir() {
  install -d -m 700 -o root -g root "$BACKUP_DIR"
  local free
  free=$(df -Pk "$BACKUP_DIR" | awk 'NR == 2 { print $4 }')
  (( free > MIN_FREE_KIB )) || fail "low_disk_space_kib_${free}"
}

finish_dump() { # $1 = tmp file, $2 = final name
  "$PG_BIN/pg_restore" --list "$1" >/dev/null || { rm -f "$1"; fail dump_unreadable; }
  chmod 600 "$1"
  mv -f "$1" "$BACKUP_DIR/$2"
  say "written: $BACKUP_DIR/$2 bytes=$(stat -c %s "$BACKUP_DIR/$2")"
}

case "$mode" in
  local)
    if (( apply == 0 )); then
      say "pg_backup=dry_run (nothing changed; pass --apply to run)"
      say "plan: pg_dump -Fc ${DB_NAME} (local PostgreSQL ${PG_MAJOR}, socket, as postgres) -> ${BACKUP_DIR}/detourvpn-${stamp}.dump"
      say "plan: keep newest ${KEEP} detourvpn-*.dump files, remove older ones in ${BACKUP_DIR} only"
      exit 0
    fi
    ensure_dir
    tmp=$(mktemp "$BACKUP_DIR/.detourvpn-${stamp}.XXXXXX")
    trap 'rm -f "$tmp"' ERR
    # pg_dump runs as postgres (peer auth); the file is opened by root, so postgres needs
    # no write access to the backup directory. setpriv (no PAM) also works inside the
    # hardened systemd unit.
    setpriv --reuid=postgres --regid=postgres --init-groups \
      env HOME=/var/lib/postgresql "$PG_BIN/pg_dump" -Fc -h /var/run/postgresql -p "$PG_PORT" \
      -d "$DB_NAME" > "$tmp"
    finish_dump "$tmp" "detourvpn-${stamp}.dump"
    trap - ERR
    mapfile -t old < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'detourvpn-*.dump' -printf '%T@ %f\n' \
      | sort -rn | awk -v keep="$KEEP" 'NR > keep { print $2 }')
    for f in "${old[@]}"; do
      [[ "$f" =~ ^detourvpn-[0-9]{8}T[0-9]{6}Z\.dump$ ]] || continue
      rm -f -- "$BACKUP_DIR/$f"
      say "removed: $BACKUP_DIR/$f"
    done
    say "pg_backup=ok kept=$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'detourvpn-*.dump' | wc -l)"
    ;;

  neon)
    [[ -r "$API_ENV" ]] || fail api_env_missing
    if (( apply == 0 )); then
      say "pg_backup=dry_run mode=neon_copy (nothing changed; pass --apply to run)"
      say "plan: read VPN_DATABASE_URL from ${API_ENV} (not printed), refuse loopback URL"
      say "plan: pg_dump ${PG_MAJOR} -Fc --no-owner --no-privileges from Neon (sslmode verify-full, system CA) -> ${BACKUP_DIR}/neon-${stamp}.dump"
      say "note: transfers the whole database out of Neon (counts against the Neon allowance)"
      exit 0
    fi
    ensure_dir
    tmp=$(mktemp "$BACKUP_DIR/.neon-${stamp}.XXXXXX")
    trap 'rm -f "$tmp"' ERR
    # Python parses the SQLAlchemy URL and execs pg_dump with PG* variables, so the
    # password is never in argv or in a file. Any parse problem prints a fixed label only.
    python3 - "$API_ENV" "$PG_BIN/pg_dump" "$tmp" <<'PY'
import os, sys
from urllib.parse import parse_qs, unquote, urlsplit

env_file, pg_dump, out = sys.argv[1:4]
def die(reason):
    print("pg_backup=failed; reason=" + reason, file=sys.stderr)
    sys.exit(1)
value = None
with open(env_file, encoding="utf-8") as fh:
    for line in fh:
        line = line.strip()
        if line.startswith("VPN_DATABASE_URL="):
            value = line.split("=", 1)[1].strip().strip("'\"")
if not value:
    die("database_url_missing")
try:
    parts = urlsplit(value)
except ValueError:
    die("database_url_unparsable")
if parts.scheme not in ("postgresql+psycopg", "postgresql"):
    die("database_url_scheme")
host = parts.hostname or ""
if host in ("127.0.0.1", "localhost", "::1"):
    die("database_url_is_loopback_cutover_already_done")
if not parts.username or not parts.password or not parts.path.strip("/"):
    die("database_url_incomplete")
query = {k: v[-1] for k, v in parse_qs(parts.query).items()}
env = {k: v for k, v in os.environ.items() if not k.startswith("PG")}
env.update(
    PGHOST=host,
    PGPORT=str(parts.port or 5432),
    PGUSER=unquote(parts.username),
    PGPASSWORD=unquote(parts.password),
    PGDATABASE=unquote(parts.path.strip("/")),
    PGSSLMODE=query.get("sslmode", "verify-full"),
    PGSSLROOTCERT="/etc/ssl/certs/ca-certificates.crt",
    PGCONNECT_TIMEOUT="15",
    PGAPPNAME="detourvpn-neon-copy",
)
if env["PGSSLMODE"] != "verify-full":
    die("database_url_sslmode_not_verify_full")
if query.get("channel_binding"):
    env["PGCHANNELBINDING"] = query["channel_binding"]
os.execve(pg_dump, [pg_dump, "-Fc", "--no-owner", "--no-privileges", "-f", out], env)
PY
    finish_dump "$tmp" "neon-${stamp}.dump"
    trap - ERR
    say "pg_backup=ok mode=neon_copy"
    ;;

  timer)
    src_service="$SCRIPT_DIR/systemd/detourvpn-beta-pg-backup.service"
    src_timer="$SCRIPT_DIR/systemd/detourvpn-beta-pg-backup.timer"
    [[ -f "$src_service" && -f "$src_timer" ]] || fail unit_files_missing_next_to_script
    if (( apply == 0 )); then
      say "pg_backup=dry_run mode=install_timer (nothing changed; pass --apply to run)"
      say "plan: create ${BACKUP_DIR} (root, 700)"
      say "plan: install this script -> /usr/local/sbin/detourvpn-beta-pg-backup (root, 700)"
      say "plan: install detourvpn-beta-pg-backup.service and .timer -> /etc/systemd/system"
      say "plan: systemctl daemon-reload; systemctl enable --now detourvpn-beta-pg-backup.timer"
      exit 0
    fi
    # The unit's ReadWritePaths needs the directory to exist before the first run.
    install -d -m 700 -o root -g root "$BACKUP_DIR"
    install -m 700 -o root -g root "$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")" /usr/local/sbin/detourvpn-beta-pg-backup
    install -m 644 -o root -g root "$src_service" /etc/systemd/system/detourvpn-beta-pg-backup.service
    install -m 644 -o root -g root "$src_timer" /etc/systemd/system/detourvpn-beta-pg-backup.timer
    systemctl daemon-reload
    systemctl enable --now --quiet detourvpn-beta-pg-backup.timer
    say "installed: /usr/local/sbin/detourvpn-beta-pg-backup"
    say "installed: detourvpn-beta-pg-backup.service, detourvpn-beta-pg-backup.timer"
    say "detourvpn-beta-pg-backup.timer=$(systemctl is-active detourvpn-beta-pg-backup.timer || true)"
    ;;
esac
