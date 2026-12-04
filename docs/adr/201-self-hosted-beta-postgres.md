# ADR-201: Host the beta PostgreSQL on the API host instead of Neon free plan

Status: **proposed** (owner decision recorded 2026-11-28; implementation not started).

## Context

- The beta control plane uses Neon (free plan) for PostgreSQL.
- On 2026-11-28 the monthly network-transfer allowance (5 GB) was used up. Neon blocks the
  database until the reset, and the API readiness check returns 503 (`dependencies_unavailable`).
  The Telegram Mini App and clients then show a generic server error.
- Measured use was about 0.9 GB per day. The main driver is the node daemon polling the control
  plane every second (`services/node-agent/window_daemon.py`, sleep of 1 s when healthy).
- A paid Neon plan adds a fixed monthly cost and still counts transfer. Polling changes need
  node redeploys.

## Decision

Run the beta PostgreSQL on the same host as the API, on loopback only, using PostgreSQL 18 (to
restore Neon dumps without version problems). Keep the existing URL rules: loopback host, no
query parameters, TLS off for loopback only. Use a separate migration role and a least-privilege
API role. Back up daily with off-server copies. See
`docs/runbooks/self-hosted-postgres-migration.md`.

## Consequences

- No per-transfer quota. The API host has 4 GB RAM and 40 GB disk, enough for the beta data
  (about 420 MB).
- Backups, patching and disk monitoring become the owner's responsibility.
- The API host becomes the single point for both API and database. This is acceptable for the
  closed beta and must be revisited before a public launch.
- `docs/runbooks/database.md` needs an update: it says PostgreSQL 17 and a dev-only setup.

## Alternatives considered

- Paid Neon plan (about $10/month, 25 GB transfer): fast, but the cost recurs and the limit
  still applies.
- Reduce node polling only: lowers traffic, does not remove the quota.
- Keep Neon and add IPv4 forcing in code: rejected. The URL validator forbids `hostaddr` on
  purpose.

## Open items

- Choose the off-server backup location (owner).
- Confirm `environment` in `/etc/detourvpn-beta/api.env` (`closed` or `local`).
