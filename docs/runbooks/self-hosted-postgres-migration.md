# Runbook: move the beta database from Neon to the API host

Status: **proposed, not started**. Decision record: `docs/adr/201-self-hosted-beta-postgres.md`.
Target setup: `docs/runbooks/database.md`, section "Beta host (PostgreSQL 18, loopback)".

Why: the beta database on Neon (free plan) hit the monthly network-transfer limit (5 GB) on
2026-11-28, and the control-plane readiness check (`/api/v1/ready`) returns 503 until it resets.
At the observed rate (about 0.9 GB per day, mostly node polling every second) the limit would
be hit again within about a week after reset. A local PostgreSQL on the API host has no
per-transfer quota.

Rules for every step:
- The owner runs every command that touches a server. Claude does not write to servers.
- Neon is the source of truth until the cutover is verified. Do not delete the Neon project.
- Nothing here is committed or deployed without the owner's go-ahead for each phase.
- Commands use placeholders. Never paste passwords, full connection strings or IP-based
  secrets into chat or into files in the repository.
- Every script is a dry run unless `--apply` is given. Run each step once without `--apply`,
  read the plan, then run it again with `--apply`.

How to run the commands: PowerShell on the owner PC, from the repository root. Add your usual
`-i <KEY_FILE>` option to `ssh`/`scp`. The remote part is in one pair of double quotes and
contains no `$`, no nested double quotes, so PowerShell passes it unchanged. Output is labels,
names, counts and states only; it is safe to paste into chat **except** the file named in a
`restore_error` message.

Scripts used (all in the repository, run as root on the API host):

| Script | Purpose |
| --- | --- |
| `scripts/beta_pg_install.sh` | Install PostgreSQL 18 (PGDG), loopback, SCRAM, roles `vpn_migrator`/`vpn_api`, database `detourvpn`; passwords only in `/etc/detourvpn-beta/db-roles.env` |
| `scripts/beta_pg_backup.sh` | Local daily `pg_dump -Fc` with 7-file rotation; `--neon-copy` one-off dump from Neon; `--install-timer` installs the units |
| `scripts/systemd/detourvpn-beta-pg-backup.service`, `.timer` | Daily backup at 02:37 UTC |
| `scripts/beta_pg_restore_check.sh` | Restore drill into scratch `detourvpn_restore_check`; `--into-live` replaces the local `detourvpn` contents during the migration only |

## Phase 0: prepare the host (no Neon traffic)

Can run now, while Neon is blocked. The API keeps running against Neon (and keeps failing
readiness until the reset); nothing here touches `api.env`.

1. Baseline, read-only (per AGENTS.md): disk, memory, services, port 5432, the old Compose
   database unit.

   ```powershell
   ssh -n root@<API_HOST> "df -Pk /; free -m; systemctl is-active detourvpn-beta-api detourvpn-beta-database; ss -Hltn sport = :5432; lsb_release -ds"
   ```

   Expect: more than 2,000,000 KiB available on `/`, `MemAvailable` well above 500 MB, no
   listener on 5432, Ubuntu 24.04. `detourvpn-beta-database` (old Compose PostgreSQL 17 on
   port 25433) may be active or inactive; leave it alone.

2. Copy the scripts to the host.

   ```powershell
   ssh -n root@<API_HOST> "install -d -m 700 /root/detourvpn-pg /root/detourvpn-pg/systemd"
   scp scripts/beta_pg_install.sh scripts/beta_pg_backup.sh scripts/beta_pg_restore_check.sh root@<API_HOST>:/root/detourvpn-pg/
   scp scripts/systemd/detourvpn-beta-pg-backup.service scripts/systemd/detourvpn-beta-pg-backup.timer root@<API_HOST>:/root/detourvpn-pg/systemd/
   ssh -n root@<API_HOST> "cd /root/detourvpn-pg && sha256sum beta_pg_*.sh systemd/*"
   ```

   Compare the hashes with `Get-FileHash -Algorithm SHA256 scripts\beta_pg_*.sh, scripts\systemd\detourvpn-beta-pg-backup.*`
   on the PC (they must match).

3. Install PostgreSQL 18, roles and database (dry run, then apply).

   ```powershell
   ssh -n root@<API_HOST> "bash /root/detourvpn-pg/beta_pg_install.sh"
   ssh -n root@<API_HOST> "bash /root/detourvpn-pg/beta_pg_install.sh --apply"
   ```

   Expect at the end: `check: vpn_api least_privilege=ok`, `check: listen_addresses=127.0.0.1`,
   `server_version_major=18`, `postgresql@18-main=active`, `postgresql=active`.
   The passwords exist only in `/etc/detourvpn-beta/db-roles.env` (root, 600). Check its mode
   without reading it:

   ```powershell
   ssh -n root@<API_HOST> "stat -c %a:%U:%G /etc/detourvpn-beta/db-roles.env; ss -Hltn sport = :5432"
   ```

   Expect `600:root:root` and a listener on `127.0.0.1:5432` only.

4. Backups from day one: install the timer, take one backup of the (still empty) database and
   run one restore drill to prove the tools work.

   ```powershell
   ssh -n root@<API_HOST> "bash /root/detourvpn-pg/beta_pg_backup.sh --install-timer"
   ssh -n root@<API_HOST> "bash /root/detourvpn-pg/beta_pg_backup.sh --install-timer --apply"
   ssh -n root@<API_HOST> "systemctl start detourvpn-beta-pg-backup.service; systemctl is-active detourvpn-beta-pg-backup.timer; ls -l /var/backups/detourvpn-db"
   ssh -n root@<API_HOST> "bash /root/detourvpn-pg/beta_pg_restore_check.sh --apply"
   ```

   On the empty database the drill prints `alembic_version=` (empty) and `rows.<table>=missing`;
   that is expected before Phase 1. The owner copies the newest dump off the server weekly
   (location: open question below). The database is about 420 MB, so the disk is fine.

5. URL shape the API accepts (`services/api/src/vpn_api/db/url.py`, `config.py`): loopback host,
   explicit user and database, no query parameters (TLS is then off); with
   `environment=closed` the user must be `vpn_api` with a password. Shape only:
   `postgresql+psycopg://vpn_api:<LOCAL_PASSWORD>@127.0.0.1:5432/detourvpn`.
   The install script already wrote exactly this line as `VPN_API_DATABASE_URL` in
   `db-roles.env`; nobody needs to type it.

## Phase 1: copy the data (after Neon resets, about 2 days)

1. Check the reset in the Neon billing page. The banner says "Resets in 2 days" on
   2026-11-28. Check that readiness is back:

   ```powershell
   ssh -n root@<API_HOST> "curl -s -o /dev/null -w %{http_code} http://127.0.0.1:28000/api/v1/ready"
   ```

   Expect `200`.

2. Record the Neon schema version (read-only, a few KB of Neon traffic). This runs Alembic as
   the API user with the existing `api.env`:

   ```powershell
   ssh -n root@<API_HOST> "systemd-run --quiet --wait --pipe -p User=detourvpn-beta -p WorkingDirectory=/opt/detourvpn-beta -p EnvironmentFile=/etc/detourvpn-beta/api.env -E PYTHONDONTWRITEBYTECODE=1 /opt/detourvpn-beta/.venv/bin/python -m alembic -c /opt/detourvpn-beta/alembic.ini current"
   ```

   Note the revision. The repository head is `0029_window_hot_path_indexes`; if Neon shows
   something else, stop and ask before continuing.

3. Dump from Neon once (about 420 MB, counts against the monthly allowance). The script reads
   the URL from `api.env` itself; it is never on a command line.

   ```powershell
   ssh -n root@<API_HOST> "bash /root/detourvpn-pg/beta_pg_backup.sh --neon-copy"
   ssh -n root@<API_HOST> "bash /root/detourvpn-pg/beta_pg_backup.sh --neon-copy --apply"
   ```

   Expect `written: /var/backups/detourvpn-db/neon-<UTC>.dump bytes=...`. If it fails with a
   permission error, the Neon runtime role cannot read every table; stop and ask (the Neon
   owner role would then be needed, entered only in a local secure prompt).

4. Restore drill on the Neon dump (gives the Neon row counts at dump time):

   ```powershell
   ssh -n root@<API_HOST> "bash /root/detourvpn-pg/beta_pg_restore_check.sh --dump /var/backups/detourvpn-db/neon-<UTC>.dump --apply"
   ```

5. Restore into the local database (dry run, then apply) and compare: the printed
   `alembic_version` and every `rows.*` line must equal step 4.

   ```powershell
   ssh -n root@<API_HOST> "bash /root/detourvpn-pg/beta_pg_restore_check.sh --into-live --dump /var/backups/detourvpn-db/neon-<UTC>.dump"
   ssh -n root@<API_HOST> "bash /root/detourvpn-pg/beta_pg_restore_check.sh --into-live --dump /var/backups/detourvpn-db/neon-<UTC>.dump --apply"
   ```

6. Local schema check with the migration role: `alembic current` must print the same revision
   as Phase 1 step 2; `closed_migrate.py` must print `closed_migration_passed` (upgrade to head
   is a no-op at head; it re-applies the privilege revocations and runs `alembic check`).

   ```powershell
   ssh -n root@<API_HOST> "systemd-run --quiet --wait --pipe -p User=detourvpn-beta -p WorkingDirectory=/opt/detourvpn-beta -p EnvironmentFile=/etc/detourvpn-beta/db-roles.env -E PYTHONDONTWRITEBYTECODE=1 /opt/detourvpn-beta/.venv/bin/python -m alembic -c /opt/detourvpn-beta/alembic.ini current"
   ssh -n root@<API_HOST> "systemd-run --quiet --wait --pipe -p User=detourvpn-beta -p WorkingDirectory=/opt/detourvpn-beta -p EnvironmentFile=/etc/detourvpn-beta/db-roles.env -E PYTHONDONTWRITEBYTECODE=1 /opt/detourvpn-beta/.venv/bin/python scripts/closed_migrate.py"
   ```

## Phase 2: cutover (a few minutes of downtime)

1. Stop the API so no writes happen.

   ```powershell
   ssh -n root@<API_HOST> "systemctl stop detourvpn-beta-api; systemctl is-active detourvpn-beta-api"
   ```

   Expect `inactive`. Check the other units that write to the database through
   `operations.env` (maintenance, encrypted backup) are not running right now:
   `systemctl is-active detourvpn-beta-maintenance.service detourvpn-beta-backup.service`.

2. Final dump from Neon, then restore into the local database (replaces the Phase 1 copy).
   The API is stopped, so the dump is consistent with the last write.

   ```powershell
   ssh -n root@<API_HOST> "bash /root/detourvpn-pg/beta_pg_backup.sh --neon-copy --apply"
   ssh -n root@<API_HOST> "bash /root/detourvpn-pg/beta_pg_restore_check.sh --dump /var/backups/detourvpn-db/neon-<UTC2>.dump --apply"
   ssh -n root@<API_HOST> "bash /root/detourvpn-pg/beta_pg_restore_check.sh --into-live --dump /var/backups/detourvpn-db/neon-<UTC2>.dump --apply"
   ```

   The counts of the second and third command must be equal.

3. **Schema version gate (must pass before step 4).** `alembic current` on the local database
   must equal the Neon revision. Run both and compare the revision lines; if they differ,
   do not change `api.env`, start the API again on Neon and stop here.

   ```powershell
   ssh -n root@<API_HOST> "systemd-run --quiet --wait --pipe -p User=detourvpn-beta -p WorkingDirectory=/opt/detourvpn-beta -p EnvironmentFile=/etc/detourvpn-beta/api.env -E PYTHONDONTWRITEBYTECODE=1 /opt/detourvpn-beta/.venv/bin/python -m alembic -c /opt/detourvpn-beta/alembic.ini current"
   ssh -n root@<API_HOST> "systemd-run --quiet --wait --pipe -p User=detourvpn-beta -p WorkingDirectory=/opt/detourvpn-beta -p EnvironmentFile=/etc/detourvpn-beta/db-roles.env -E PYTHONDONTWRITEBYTECODE=1 /opt/detourvpn-beta/.venv/bin/python -m alembic -c /opt/detourvpn-beta/alembic.ini current"
   ```

   The first command still reads Neon (the API is stopped, Alembic only reads
   `alembic_version`). Both must print the same revision, normally
   `0029_window_hot_path_indexes (head)`.

4. Back up `/etc/detourvpn-beta/api.env`, then change only the `VPN_DATABASE_URL` line to the
   local runtime URL from `db-roles.env`. First check there is exactly one such line (expect
   `1`), then replace it. No value is printed.

   ```powershell
   ssh -n root@<API_HOST> "grep -c ^VPN_DATABASE_URL= /etc/detourvpn-beta/api.env"
   ssh -n root@<API_HOST> "cd /etc/detourvpn-beta && cp -p api.env api.env.neon-backup && sed -i -e /^VPN_DATABASE_URL=/d api.env && echo >> api.env && grep ^VPN_API_DATABASE_URL= db-roles.env | sed s/^VPN_API_DATABASE_URL=/VPN_DATABASE_URL=/ >> api.env && grep -c ^VPN_DATABASE_URL= api.env && stat -c %n:%a:%U:%G api.env api.env.neon-backup"
   ```

   Expect `1` and the same mode/owner/group for both files.

5. Start the API and check readiness. `200` means the revision matches the code, the role is
   `vpn_api` with least privilege (when `environment=closed`) and the server is not in recovery.

   ```powershell
   ssh -n root@<API_HOST> "systemctl start detourvpn-beta-api; sleep 5; systemctl is-active detourvpn-beta-api; curl -s -o /dev/null -w %{http_code} http://127.0.0.1:28000/api/v1/ready"
   ```

6. Check the Mini App sign-in and the node heartbeat, then watch the journal for 15 minutes
   (look for database errors only; do not paste raw journal lines into chat).

7. Take the first local backup on the new primary and run the drill:

   ```powershell
   ssh -n root@<API_HOST> "systemctl start detourvpn-beta-pg-backup.service; bash /root/detourvpn-pg/beta_pg_restore_check.sh --apply"
   ```

Rollback before any user writes on the new database: restore the backed-up `api.env` and
restart the API; Neon still holds the pre-cutover data.

```powershell
ssh -n root@<API_HOST> "cd /etc/detourvpn-beta && cp -p api.env.neon-backup api.env && systemctl restart detourvpn-beta-api && systemctl is-active detourvpn-beta-api"
```

After user writes have happened on the new database, rolling back loses those writes, so
decide with the owner first. `--into-live` refuses to run once `api.env` points at a loopback
database, so the local data cannot be overwritten by mistake after cutover.

## Phase 3: after the cutover is verified

- Keep Neon untouched for two weeks as a read-only fallback.
- Deleting the Neon project is an owner decision. Do not do it without an explicit yes.
- Point `/etc/detourvpn-beta/operations.env` (maintenance timer and encrypted backup,
  ADR-180) at the local database, or the maintenance timer keeps running against Neon or the
  old Compose database. This is a separate owner step; no command is given here because the
  role used there must be confirmed first.
- Update `docs/beta-launch-checklist.md`. (`docs/runbooks/database.md` already describes the
  beta host setup.)

## Open questions for the owner

- Is the current `api.env` environment `closed` or `local`? It decides whether the
  least-privilege check runs. Check without printing other values:
  `ssh -n root@<API_HOST> "grep -E ^VPN_ENVIRONMENT= /etc/detourvpn-beta/api.env"`.
- Where will the weekly off-server backup copy be stored? (The existing encrypted backup that
  the owner PC pulls, `detourvpn-beta-backup.service`, could serve once `operations.env`
  points at the local database.)
- Which role and URL should `operations.env` use after the cutover?
