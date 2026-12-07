# I-004: локальная БД и миграции

Команды выполнять из корня. Никакого автоматического upgrade при запуске HTTP API.
Для разработки нужен собственный PostgreSQL 17 на loopback: dev Compose
(`infra/compose/compose.yaml`, образ `postgres:17-bookworm`) или отдельно установленный
локальный сервер. Если порт — SSH-forward, не направляйте его на production.

Versions (checked 2026-11-28 against the repository): the dev Compose file and the old beta
Compose file (`infra/beta/compose.yaml`) both pin `postgres:17-bookworm`. The beta API host
(ADR-201) uses PostgreSQL 18 from the PostgreSQL apt repository, see the section
"Beta host (PostgreSQL 18, loopback)" at the end of this file.

## Запуск с dev Compose

1. Запустите Docker Engine вручную, скопируйте `.env.example` в `.env`.
2. В локальном редакторе задайте случайный VPN_DEV_POSTGRES_PASSWORD и соответствующий
   VPN_DATABASE_URL: driver postgresql+psycopg, user/database vpn_dev, адрес
   127.0.0.1:15432. Пароль в URL должен быть URL-encoded. Не вставляйте его в чат,
   командную строку/history или Git. Значения `.env` не подставляются друг в друга.
3. Проверьте config и поднимите только свой dev stack:

```bash
uv sync --frozen
docker compose --env-file .env -f infra/compose/compose.yaml config --quiet
docker compose --env-file .env -f infra/compose/compose.yaml up -d --wait
uv run --frozen alembic upgrade head
uv run --frozen alembic current
uv run --frozen alembic check
```

URL принимается только с loopback host, явными user/database и без query parameters.
Remote/Docker hostname postgres не принимается: API сейчас запускается на host,
а не в контейнере. TLS отключён только для этого локального режима.
Пустой VPN_DATABASE_URL разрешён для liveness API, но миграции без него откажут.
Не выводить `.env` или полный URL диагностическими командами.

После upgrade head: accounts, login_attempts, session_families/credentials,
bot_updates, code_issues, rate_buckets, devices, quota_operations/quota_ledger и
alembic_version; I-008 добавляет usage_streams/usage_epochs/usage_samples. Миграции не
создают реальных пользователей, credential defaults или fake Telegram credentials.
Авторизация включается отдельно по docs/runbooks/authentication.md.

## Откат

Сначала остановите своё приложение/worker, проверьте target и сделайте проверенную
резервную копию, если в local DB есть нужные данные. Для пустой test/dev схемы:

```bash
uv run --frozen alembic downgrade base
uv run --frozen alembic upgrade head
```

Downgrade с account/auth/device/quota rows откажет. Перед проверкой пустоты берутся table locks;
lock wait ограничен 5 секундами. Ошибка откатывает DDL и Alembic revision. Не удаляйте
данные ради прохождения этой команды: для изменения непустой схемы нужна новая
forward migration либо изолированный restore plan. Секретных force флагов нет.
`upgrade head --sql` генерирует PostgreSQL DDL без подключения; это не реальная миграция.

## Integration tests

Обычный `uv run --frozen pytest` без VPN_TEST_DATABASE_URL явно пропускает postgres
tests. Это не полная проверка I-004. Есть два пути полноценной проверки:

- Указать в локальном окружении VPN_TEST_DATABASE_URL своего disposable local server
  и выполнить pytest. User должен иметь CREATEDB; каждый тест создаёт случайную
  database с prefix vpn_i004_ и удаляет только её. Не использовать production URL
  или произвольный важный cluster, даже если он доступен через loopback.
- Запустить встроенный test runner с доверенными PostgreSQL binaries:

```bash
uv run --frozen python scripts/test_with_postgres.py --postgres-bin /path/to/postgresql/bin
```

Windows вариант (если runtime уже подготовлен в текущей рабочей папке):

```powershell
uv run --frozen python scripts/test_with_postgres.py --postgres-bin .cache/i-004/portable/pgsql/bin
```

Runner не скачивает и не устанавливает PostgreSQL. Нужны initdb, pg_ctl и их штатные
runtime/share files. На Linux запускать от непривилегированного пользователя.
Runner создаёт отдельный cluster внутри .cache/postgres-tests, случайный пароль,
loopback port и тестовые БД. В конце stop + удаление только его cluster path.
При неудачном stop cluster остаётся для диагностики; его нельзя удалять до остановки.
Команда проверяет schema/ORM, auth/device API и concurrency. Telegram sender/HTTP
transport явно mocked только в tests; live Telegram API и настоящий VPN не проверяет.

В CI добавлен отдельный ephemeral PostgreSQL service без постоянных данных.
Trust authentication там предназначена только для isolated loopback runner;
dev Compose по-прежнему требует локальный пароль. Миграции не открывают admin API;
RBAC gate default-deny, отдельное admin MFA enrollment пока не реализовано.

## Beta host (PostgreSQL 18, loopback)

Status: **prepared, not installed** (ADR-201, proposed). Move procedure:
`docs/runbooks/self-hosted-postgres-migration.md`. Until the cutover, the beta API still uses
Neon. The owner runs every command on the host; scripts are dry run unless given `--apply`.

| Item | Value |
| --- | --- |
| Server | PostgreSQL 18 from the PostgreSQL apt repository (PGDG), Ubuntu 24.04, cluster `18/main`, unit `postgresql@18-main` |
| Listen | `listen_addresses = '127.0.0.1'`, port 5432 (settings in `/etc/postgresql/18/main/conf.d/50-detourvpn.conf`) |
| Auth | `password_encryption = scram-sha-256`; `pg_hba.conf` from the package: local `peer`, host `127.0.0.1/32` and `::1/128` with `scram-sha-256`. The install script refuses any other line. |
| Logging | `log_statement = none`, `log_min_error_statement = panic`, `log_parameter_max_length_on_error = 0` (no SQL text or parameters in the server log) |
| Database | `detourvpn`, owner `vpn_migrator`; `CONNECT` revoked from `PUBLIC` |
| `vpn_migrator` | LOGIN, NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS; owns schema `public`; used only for migrations (`scripts/closed_migrate.py`) |
| `vpn_api` | Same attributes; `CONNECT` on `detourvpn`, `USAGE` on `public`, no `CREATE` on `public` or the database; table rights through `ALTER DEFAULT PRIVILEGES FOR ROLE vpn_migrator` (as in `infra/beta/postgres-init.sh`); `closed_migrate.py` revocations on `alembic_version` and `quota_ledger` |
| Secrets | `/etc/detourvpn-beta/db-roles.env`, root:root, mode 600. Holds the two passwords, `VPN_DATABASE_URL` (migrator URL) and `VPN_API_DATABASE_URL` (runtime URL). Never print it. |
| Backups | `/var/backups/detourvpn-db/` (root, 700), daily `detourvpn-<UTC>.dump` (`pg_dump -Fc`), newest 7 kept; `neon-<UTC>.dump` copies are never rotated |

Scripts (copy them to the host, run as root, each is dry run by default):

- `scripts/beta_pg_install.sh [--apply]`: installs the server, settings, roles and database.
  Idempotent. Prints only object names, the least-privilege check and
  `systemctl is-active postgresql`. Does not read or change `/etc/detourvpn-beta/api.env`.
- `scripts/beta_pg_backup.sh [--apply]`: one local backup plus rotation.
  `--neon-copy` dumps Neon using the URL in `api.env` (password through the environment only).
  `--install-timer` installs `scripts/systemd/detourvpn-beta-pg-backup.service` and `.timer`
  (daily 02:37 UTC, before the existing encrypted backup at 03:17 UTC).
- `scripts/beta_pg_restore_check.sh [--apply]`: restores the newest dump into the scratch
  database `detourvpn_restore_check`, prints the Alembic revision and row counts, drops it.
  `--into-live --dump FILE` replaces the local `detourvpn` contents during the migration only;
  it refuses once `api.env` points at a loopback database.

The API URL rules do not change: `parse_database_url` (`services/api/src/vpn_api/db/url.py`)
accepts `127.0.0.1`/`localhost`/`::1` only without query parameters and then turns TLS off;
`environment=closed` additionally requires user `vpn_api` with a password, and
`readiness.database_ready` checks the role attributes and the missing `CREATE` rights above.
Runtime URL shape (placeholder only): `postgresql+psycopg://vpn_api:<LOCAL_PASSWORD>@127.0.0.1:5432/detourvpn`.
The generated passwords are hex, so no URL encoding is needed.

Not verified: the scripts were checked with `bash -n` and read through only. They have not
run on Ubuntu 24.04 or against PostgreSQL 18. The old Compose database
(`detourvpn-beta-database.service`, loopback port 25433) is left as it is.
