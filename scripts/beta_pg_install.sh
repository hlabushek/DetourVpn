#!/usr/bin/env bash
# ADR-201: install PostgreSQL 18 (PGDG) on the beta API host, loopback only, with the
# vpn_migrator / vpn_api roles and the detourvpn database.
#
# Owner runs this as root on the API host. Dry run by default: prints the plan, changes
# nothing. Pass --apply to make changes. Safe to run again (idempotent).
#
# - Passwords are generated with `openssl rand` on first run and written only to
#   /etc/detourvpn-beta/db-roles.env (root:root, mode 600). They are never printed.
#   A second run reuses that file and re-applies the same passwords.
# - /etc/detourvpn-beta/api.env is NOT read or changed. The API keeps using Neon until the
#   cutover step of docs/runbooks/self-hosted-postgres-migration.md.
# - The old Docker Compose database (detourvpn-beta-database.service, loopback port 25433)
#   is not touched.
#
# Output: only fixed labels, names of created objects and service states.
set -Eeuo pipefail
export LC_ALL=C
umask 077

PG_MAJOR=18
PG_PORT=5432
DB_NAME=detourvpn
ROLES_FILE=/etc/detourvpn-beta/db-roles.env
CONF_DIR=/etc/postgresql/${PG_MAJOR}/main/conf.d
CONF_FILE=${CONF_DIR}/50-detourvpn.conf
PGDG_KEY=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc
PGDG_KEY_URL=https://www.postgresql.org/media/keys/ACCC4CF8.asc
# Fingerprint of the PostgreSQL apt repository signing key (postgresql.org/download/linux/ubuntu).
PGDG_FPR=B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8
PGDG_LIST=/etc/apt/sources.list.d/pgdg.list
PG_BIN=/usr/lib/postgresql/${PG_MAJOR}/bin

apply=0
case "${1:-}" in
  --apply) apply=1 ;;
  "") ;;
  *) printf 'usage: %s [--apply]\n' "$0" >&2; exit 2 ;;
esac

say() { printf '%s\n' "$*"; }
fail() { printf 'pg_install=failed; reason=%s\n' "$1" >&2; exit 1; }

[[ "$(id -u)" == 0 ]] || fail root_required
# shellcheck disable=SC1091
. /etc/os-release
[[ "${ID:-}" == ubuntu && "${VERSION_ID:-}" == 24.04 ]] || fail ubuntu_24_04_required
codename=${VERSION_CODENAME:-noble}

# Port 5432 must be free or already held by our own PostgreSQL 18 cluster.
port_owner=$(ss -Hltnp "sport = :${PG_PORT}" 2>/dev/null | grep -o 'users:(("[^"]*"' | head -n1 || true)
if [[ -n "$port_owner" && "$port_owner" != *postgres* ]]; then
  fail "port_${PG_PORT}_in_use_by_other_process"
fi

if (( apply == 0 )); then
  say "pg_install=dry_run (nothing changed; pass --apply to run)"
  say "plan: check os=ubuntu 24.04 (ok)"
  say "plan: add PGDG apt repository ${PGDG_LIST} (suite ${codename}-pgdg), verify key fingerprint"
  say "plan: apt install postgresql-${PG_MAJOR} postgresql-client-${PG_MAJOR}"
  say "plan: write ${CONF_FILE}: listen_addresses=127.0.0.1, port=${PG_PORT}, password_encryption=scram-sha-256, no statement logging"
  say "plan: create or update roles vpn_migrator, vpn_api (NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS NOREPLICATION)"
  say "plan: create database ${DB_NAME} owned by vpn_migrator; vpn_api gets CONNECT and USAGE only"
  if [[ -f "$ROLES_FILE" ]]; then
    say "plan: reuse existing ${ROLES_FILE}"
  else
    say "plan: generate passwords into ${ROLES_FILE} (mode 600, root) - never printed"
  fi
  say "plan: no change to /etc/detourvpn-beta/api.env"
  exit 0
fi

say "pg_install=apply"

# 1. PGDG repository and packages.
if ! dpkg-query -W -f='${Status}' "postgresql-${PG_MAJOR}" 2>/dev/null | grep -q 'install ok installed'; then
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ca-certificates curl gnupg postgresql-common >/dev/null
  install -d -m 755 /usr/share/postgresql-common/pgdg
  if [[ ! -s "$PGDG_KEY" ]]; then
    curl -fsSL --proto '=https' --tlsv1.2 -o "${PGDG_KEY}.tmp" "$PGDG_KEY_URL"
    got=$(gpg --show-keys --with-colons "${PGDG_KEY}.tmp" 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')
    if [[ "$got" != "$PGDG_FPR" ]]; then
      rm -f "${PGDG_KEY}.tmp"
      fail pgdg_key_fingerprint_mismatch
    fi
    chmod 644 "${PGDG_KEY}.tmp"
    mv -f "${PGDG_KEY}.tmp" "$PGDG_KEY"
  fi
  # If another source file already defines this repository (for example pgdg.sources from
  # an earlier setup), do not add a second one: apt refuses conflicting Signed-By values.
  other_source=$(grep -rl 'apt.postgresql.org/pub/repos/apt' /etc/apt/sources.list.d/ 2>/dev/null \
    | grep -v -x "$PGDG_LIST" || true)
  if [[ -n "$other_source" ]]; then
    if [[ -f "$PGDG_LIST" ]]; then
      mv -f "$PGDG_LIST" "/root/pgdg.list.duplicate.bak"
      say "moved duplicate ${PGDG_LIST} to /root/pgdg.list.duplicate.bak"
    fi
    say "pgdg: repository already configured in another source file"
  else
    printf 'deb [signed-by=%s] https://apt.postgresql.org/pub/repos/apt %s-pgdg main\n' \
      "$PGDG_KEY" "$codename" > "$PGDG_LIST"
    chmod 644 "$PGDG_LIST"
  fi
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    "postgresql-${PG_MAJOR}" "postgresql-client-${PG_MAJOR}" >/dev/null
  say "created: package postgresql-${PG_MAJOR}"
else
  say "exists: package postgresql-${PG_MAJOR}"
fi

# The Debian packaging creates cluster 18/main on install. Create it if it is missing.
if ! pg_lsclusters -h 2>/dev/null | awk -v v="$PG_MAJOR" '$1 == v && $2 == "main" { found = 1 } END { exit !found }'; then
  pg_createcluster "$PG_MAJOR" main -p "$PG_PORT" >/dev/null
  say "created: cluster ${PG_MAJOR}/main"
fi

# 2. Server settings: loopback only, SCRAM, no statement or parameter logging.
install -d -m 755 -o postgres -g postgres "$CONF_DIR"
conf_tmp=$(mktemp)
cat > "$conf_tmp" <<CONF
# Managed by scripts/beta_pg_install.sh (ADR-201). Do not edit by hand.
listen_addresses = '127.0.0.1'
port = ${PG_PORT}
password_encryption = 'scram-sha-256'
max_connections = 50
log_statement = 'none'
log_min_error_statement = 'panic'
log_parameter_max_length_on_error = 0
CONF
if ! cmp -s "$conf_tmp" "$CONF_FILE" 2>/dev/null; then
  install -m 644 -o postgres -g postgres "$conf_tmp" "$CONF_FILE"
  say "created: ${CONF_FILE}"
  restart_needed=1
else
  restart_needed=0
fi
rm -f "$conf_tmp"

# pg_hba.conf from the package: local peer, host 127.0.0.1/32 and ::1/128 scram-sha-256.
# Refuse to continue if anything allows trust/md5/password or a non-loopback address.
hba=/etc/postgresql/${PG_MAJOR}/main/pg_hba.conf
if grep -Ev '^[[:space:]]*(#|$)' "$hba" | awk '
    $1 == "host" || $1 == "hostssl" || $1 == "hostnossl" {
      if ($4 != "127.0.0.1/32" && $4 != "::1/128") bad = 1
      if ($5 != "scram-sha-256") bad = 1
    }
    $1 == "local" && $4 != "peer" && $4 != "scram-sha-256" { bad = 1 }
    END { exit !bad }'; then
  fail pg_hba_not_loopback_scram
fi

systemctl enable --quiet "postgresql@${PG_MAJOR}-main"
if (( restart_needed )); then
  systemctl restart "postgresql@${PG_MAJOR}-main"
else
  systemctl start "postgresql@${PG_MAJOR}-main"
fi
for _ in $(seq 1 30); do
  runuser -u postgres -- "$PG_BIN/pg_isready" -q -h /var/run/postgresql -p "$PG_PORT" && break
  sleep 1
done
runuser -u postgres -- "$PG_BIN/pg_isready" -q -h /var/run/postgresql -p "$PG_PORT" || fail server_not_ready

# 3. Passwords: generate once, keep only in the root-only roles file.
# The directory already exists on the beta host (api.env lives there); never change its mode.
[[ -d /etc/detourvpn-beta ]] || fail etc_detourvpn_beta_missing
if [[ ! -f "$ROLES_FILE" ]]; then
  migrator_pw=$(openssl rand -hex 32)
  api_pw=$(openssl rand -hex 32)
  roles_tmp=$(mktemp /etc/detourvpn-beta/.db-roles.XXXXXX)
  {
    printf '# Generated by scripts/beta_pg_install.sh (ADR-201). Root only. Never print or copy to chat.\n'
    printf 'PG_MIGRATOR_PASSWORD=%s\n' "$migrator_pw"
    printf 'PG_API_PASSWORD=%s\n' "$api_pw"
    printf '# For migrations and alembic current (owner role), used via systemd EnvironmentFile.\n'
    printf 'VPN_DATABASE_URL=postgresql+psycopg://vpn_migrator:%s@127.0.0.1:%s/%s\n' "$migrator_pw" "$PG_PORT" "$DB_NAME"
    printf '# Runtime URL to copy into api.env at cutover (least-privilege role).\n'
    printf 'VPN_API_DATABASE_URL=postgresql+psycopg://vpn_api:%s@127.0.0.1:%s/%s\n' "$api_pw" "$PG_PORT" "$DB_NAME"
  } > "$roles_tmp"
  chown root:root "$roles_tmp"
  chmod 600 "$roles_tmp"
  mv -f "$roles_tmp" "$ROLES_FILE"
  say "created: ${ROLES_FILE} (mode 600)"
else
  chown root:root "$ROLES_FILE"
  chmod 600 "$ROLES_FILE"
  migrator_pw=$(sed -n 's/^PG_MIGRATOR_PASSWORD=//p' "$ROLES_FILE")
  api_pw=$(sed -n 's/^PG_API_PASSWORD=//p' "$ROLES_FILE")
  [[ "$migrator_pw" =~ ^[0-9a-f]{64}$ && "$api_pw" =~ ^[0-9a-f]{64}$ ]] || fail roles_file_unreadable
  say "exists: ${ROLES_FILE}"
fi

# 4. Roles and database. Passwords reach psql only through its environment (\getenv);
#    statement logging is off (see conf above), so they are not written to the server log.
export DETOURVPN_MIGRATOR_PW="$migrator_pw" DETOURVPN_API_PW="$api_pw"
runuser -u postgres -- "$PG_BIN/psql" --no-psqlrc -X -q --set=ON_ERROR_STOP=1 \
  -h /var/run/postgresql -p "$PG_PORT" -d postgres -At <<SQL
\getenv migrator_pw DETOURVPN_MIGRATOR_PW
\getenv api_pw DETOURVPN_API_PW
SELECT 'CREATE ROLE vpn_migrator' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'vpn_migrator') \gexec
SELECT 'CREATE ROLE vpn_api' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'vpn_api') \gexec
ALTER ROLE vpn_migrator WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'migrator_pw';
ALTER ROLE vpn_api WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'api_pw';
SELECT 'CREATE DATABASE ${DB_NAME} OWNER vpn_migrator' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${DB_NAME}') \gexec
ALTER DATABASE ${DB_NAME} OWNER TO vpn_migrator;
REVOKE ALL ON DATABASE ${DB_NAME} FROM PUBLIC;
GRANT CONNECT ON DATABASE ${DB_NAME} TO vpn_api;
\connect ${DB_NAME}
ALTER SCHEMA public OWNER TO vpn_migrator;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO vpn_api;
ALTER DEFAULT PRIVILEGES FOR ROLE vpn_migrator IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO vpn_api;
ALTER DEFAULT PRIVILEGES FOR ROLE vpn_migrator IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO vpn_api;
SQL
unset DETOURVPN_MIGRATOR_PW DETOURVPN_API_PW migrator_pw api_pw
say "ensured: role vpn_migrator"
say "ensured: role vpn_api"
say "ensured: database ${DB_NAME} (owner vpn_migrator)"

# 5. Same least-privilege facts that readiness.database_ready checks for environment=closed.
lp=$(runuser -u postgres -- "$PG_BIN/psql" --no-psqlrc -X -At -h /var/run/postgresql -p "$PG_PORT" -d "$DB_NAME" -c "
  SELECT NOT rolsuper AND NOT rolcreatedb AND NOT rolcreaterole AND NOT rolbypassrls
     AND NOT rolreplication
     AND NOT has_schema_privilege('vpn_api', 'public', 'CREATE')
     AND NOT has_database_privilege('vpn_api', '${DB_NAME}', 'CREATE')
  FROM pg_roles WHERE rolname = 'vpn_api'")
[[ "$lp" == t ]] || fail vpn_api_not_least_privilege
say "check: vpn_api least_privilege=ok"

listen=$(runuser -u postgres -- "$PG_BIN/psql" --no-psqlrc -X -At -h /var/run/postgresql -p "$PG_PORT" -d postgres -c 'SHOW listen_addresses')
[[ "$listen" == 127.0.0.1 ]] || fail listen_addresses_not_loopback
say "check: listen_addresses=127.0.0.1"
say "server_version_major=$(runuser -u postgres -- "$PG_BIN/psql" --no-psqlrc -X -At -h /var/run/postgresql -p "$PG_PORT" -d postgres -c 'SHOW server_version_num' | cut -c1-2)"
say "postgresql@${PG_MAJOR}-main=$(systemctl is-active "postgresql@${PG_MAJOR}-main" || true)"
say "postgresql=$(systemctl is-active postgresql || true)"
