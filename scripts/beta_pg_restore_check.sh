#!/usr/bin/env bash
# ADR-201: restore checks for the self-hosted beta database (PostgreSQL 18, API host).
#
# Owner runs this as root on the API host. Dry run by default; --apply makes changes.
#
#   beta_pg_restore_check.sh [--dump FILE] [--apply]
#       Restore drill. Restores FILE (default: the newest *.dump in /var/backups/detourvpn-db)
#       into a scratch database detourvpn_restore_check, prints the Alembic revision and
#       row counts of a fixed list of tables, then drops the scratch database (also on error).
#       The live detourvpn database is not touched.
#
#   beta_pg_restore_check.sh --into-live --dump FILE [--apply]
#       Migration only (Phase 1 first copy and Phase 2 final copy): replaces the contents of
#       the local detourvpn database with FILE, in one transaction, as vpn_migrator, then
#       re-applies the closed_migrate.py privilege revocations and prints the same counts.
#       Refuses when /etc/detourvpn-beta/api.env already points at a loopback database
#       (after cutover the local database is the source of truth, do not overwrite it) or
#       when any other session is connected to detourvpn.
#
# Output: fixed labels, table names, counts and the Alembic revision only.
set -Eeuo pipefail
export LC_ALL=C
umask 077

PG_MAJOR=18
PG_PORT=5432
PG_BIN=/usr/lib/postgresql/${PG_MAJOR}/bin
LIVE_DB=detourvpn
SCRATCH_DB=detourvpn_restore_check
BACKUP_DIR=/var/backups/detourvpn-db
API_ENV=/etc/detourvpn-beta/api.env
MIN_FREE_KIB=2000000
# Tables created by services/api/migrations (0001..0029). Counts only, no row contents.
TABLES=(users auth_identities devices session_families quota_operations quota_ledger
        vpn_nodes peer_window_allocations peer_window_holds peer_window_receipts
        beta_invites subscriptions)

into_live=0
apply=0
dump=""
while (( $# )); do
  case "$1" in
    --apply) apply=1 ;;
    --into-live) into_live=1 ;;
    --dump) shift; dump=${1:-} ;;
    *) printf 'usage: %s [--into-live] [--dump FILE] [--apply]\n' "$0" >&2; exit 2 ;;
  esac
  shift
done

say() { printf '%s\n' "$*"; }
fail() { printf 'pg_restore_check=failed; reason=%s\n' "$1" >&2; exit 1; }
as_pg() { setpriv --reuid=postgres --regid=postgres --init-groups env HOME=/var/lib/postgresql "$@"; }
psql_pg() { as_pg "$PG_BIN/psql" --no-psqlrc -X -q -At --set=ON_ERROR_STOP=1 -h /var/run/postgresql -p "$PG_PORT" "$@"; }

[[ "$(id -u)" == 0 ]] || fail root_required
[[ -x "$PG_BIN/pg_restore" ]] || fail "pg_restore_${PG_MAJOR}_missing"

if [[ -z "$dump" ]]; then
  (( into_live == 0 )) || fail dump_required_for_into_live
  dump=$(find "$BACKUP_DIR" -maxdepth 1 -type f -name '*.dump' -printf '%T@ %p\n' 2>/dev/null \
    | sort -rn | awk 'NR == 1 { print $2 }')
  [[ -n "$dump" ]] || fail no_dump_found
fi
[[ -f "$dump" && -r "$dump" ]] || fail dump_not_readable
"$PG_BIN/pg_restore" --list "$dump" >/dev/null || fail dump_unreadable
# pg_restore runs as root and only turns the root-only dump into SQL on stdout (no database
# connection); psql runs as postgres and reads that SQL from the pipe.
# psql errors can quote row values, so they go to a root-only file, not the terminal.
# Fixed path, created only by --apply runs (umask 077 makes it root-only), removed on success.
errlog=/root/detourvpn-restore-errors.log
restore_failed() {
  say "pg_restore_check=failed; reason=restore_error; details=${errlog} (root only; may contain row values, do not paste into chat)" >&2
  exit 1
}

counts() { # $1 = database
  local db=$1 t n
  say "alembic_version=$(psql_pg -d "$db" -c 'SELECT string_agg(version_num, $$,$$) FROM public.alembic_version')"
  for t in "${TABLES[@]}"; do
    if [[ "$(psql_pg -d "$db" -c "SELECT to_regclass('public.${t}') IS NOT NULL")" == t ]]; then
      n=$(psql_pg -d "$db" -c "SELECT count(*) FROM public.${t}")
      say "rows.${t}=${n}"
    else
      say "rows.${t}=missing"
    fi
  done
}

if (( into_live == 0 )); then
  if (( apply == 0 )); then
    say "pg_restore_check=dry_run (nothing changed; pass --apply to run)"
    say "plan: dump=$(basename "$dump")"
    say "plan: create scratch database ${SCRATCH_DB}, restore with --no-owner --no-privileges in one transaction"
    say "plan: print alembic_version and row counts: ${TABLES[*]}"
    say "plan: drop ${SCRATCH_DB} (also on failure)"
    exit 0
  fi
  free=$(df -Pk /var/lib/postgresql | awk 'NR == 2 { print $4 }')
  (( free > MIN_FREE_KIB )) || fail "low_disk_space_kib_${free}"
  cleanup() { psql_pg -d postgres -c "DROP DATABASE IF EXISTS ${SCRATCH_DB} WITH (FORCE)" >/dev/null 2>&1 || true; }
  trap cleanup EXIT
  cleanup
  psql_pg -d postgres -c "CREATE DATABASE ${SCRATCH_DB}" >/dev/null
  say "created: database ${SCRATCH_DB}"
  "$PG_BIN/pg_restore" --no-owner --no-privileges -f - < "$dump" \
    | psql_pg -d "$SCRATCH_DB" --single-transaction -f - >/dev/null 2>"$errlog" || restore_failed
  say "restored: $(basename "$dump")"
  rm -f "$errlog"
  counts "$SCRATCH_DB"
  cleanup
  trap - EXIT
  say "dropped: database ${SCRATCH_DB}"
  say "pg_restore_check=ok"
  exit 0
fi

# --into-live
[[ -r "$API_ENV" ]] || fail api_env_missing
if grep -Eq '^VPN_DATABASE_URL=.*@(127\.0\.0\.1|localhost|\[::1\])([:/]|$)' "$API_ENV"; then
  fail api_env_already_points_at_local_database
fi
others=$(psql_pg -d postgres -c "SELECT count(*) FROM pg_stat_activity WHERE datname = '${LIVE_DB}' AND backend_type = 'client backend' AND pid <> pg_backend_pid()")
if (( apply == 0 )); then
  say "pg_restore_check=dry_run mode=into_live (nothing changed; pass --apply to run)"
  say "plan: dump=$(basename "$dump")"
  say "plan: in ONE transaction on ${LIVE_DB}: drop schema public, recreate it owned by vpn_migrator,"
  say "      restore as vpn_migrator (--no-owner --no-privileges), revoke vpn_api extras on alembic_version and quota_ledger"
  say "plan: print alembic_version and row counts"
  say "check: api.env database is not loopback (ok); other sessions on ${LIVE_DB}=${others}"
  exit 0
fi
[[ "$others" == 0 ]] || fail "other_sessions_on_${LIVE_DB}_${others}"

{
  cat <<'SQL'
DROP SCHEMA public CASCADE;
CREATE SCHEMA public AUTHORIZATION vpn_migrator;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO vpn_api;
ALTER DEFAULT PRIVILEGES FOR ROLE vpn_migrator IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO vpn_api;
ALTER DEFAULT PRIVILEGES FOR ROLE vpn_migrator IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO vpn_api;
SET ROLE vpn_migrator;
SQL
  "$PG_BIN/pg_restore" --no-owner --no-privileges -f - < "$dump"
  cat <<'SQL'
RESET ROLE;
REVOKE ALL ON public.alembic_version FROM vpn_api;
GRANT SELECT ON public.alembic_version TO vpn_api;
REVOKE UPDATE, DELETE ON public.quota_ledger FROM vpn_api;
SQL
} | psql_pg -d "$LIVE_DB" --single-transaction -f - >/dev/null 2>"$errlog" || restore_failed
rm -f "$errlog"
say "restored_into: ${LIVE_DB} from $(basename "$dump")"
counts "$LIVE_DB"
say "pg_restore_check=ok mode=into_live"
