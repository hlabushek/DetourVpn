#!/usr/bin/env bash
# Encrypt the newest local PostgreSQL dump and copy it off the server to Cloudflare R2.
#
# Dry run by default: prints what it would do. Add --apply to upload.
#
# Prerequisites (owner, once, on the API host as root):
#   apt-get install -y age rclone
#   /etc/detourvpn-beta/backup-recipient.txt   public age key only (starts with "age1")
#   /root/.config/rclone/rclone.conf            remote "r2" with the R2 access key (mode 600)
#     [r2]
#     type = s3
#     provider = Cloudflare
#     access_key_id = <FROM_CLOUDFLARE_TOKEN>
#     secret_access_key = <FROM_CLOUDFLARE_TOKEN>
#     endpoint = https://<ACCOUNT_ID>.r2.cloudflarestorage.com
#     acl = private
#
# The age PRIVATE key is never stored on this server. The owner keeps it offline
# (password manager or a USB stick). Without it the backups cannot be restored.
set -euo pipefail

APPLY=0
if [[ "${1:-}" == "--apply" ]]; then APPLY=1; fi

BACKUP_DIR="/var/backups/detourvpn-db"
RECIPIENT_FILE="/etc/detourvpn-beta/backup-recipient.txt"
REMOTE="r2:detourvpn-backups/pg"
KEEP=7

say() { printf '%s\n' "$*"; }
run() {
  if [[ $APPLY -eq 1 ]]; then "$@"; else say "[dry-run] $*"; fi
}

for tool in age rclone; do
  command -v "$tool" >/dev/null || { say "missing tool: $tool"; exit 1; }
done
[[ -r "$RECIPIENT_FILE" ]] || { say "missing recipient file: $RECIPIENT_FILE"; exit 1; }
grep -q '^age1' "$RECIPIENT_FILE" || { say "recipient file must hold a public age key (age1...)"; exit 1; }

LATEST="$(ls -1t "$BACKUP_DIR"/detourvpn-*.dump 2>/dev/null | head -n 1 || true)"
[[ -n "$LATEST" ]] || { say "no dump found in $BACKUP_DIR; run beta_pg_backup.sh first"; exit 1; }

NAME="$(basename "$LATEST").age"
OUT_DIR="$(mktemp -d /root/offsite-XXXXXX)"
trap 'rm -rf "$OUT_DIR"' EXIT

say "newest dump: $(basename "$LATEST")"
run age -R "$RECIPIENT_FILE" -o "$OUT_DIR/$NAME" "$LATEST"
run rclone copyto "$OUT_DIR/$NAME" "$REMOTE/$NAME"

# Keep the newest $KEEP objects in R2, delete older ones.
if [[ $APPLY -eq 1 ]]; then
  mapfile -t OLD < <(rclone lsf --format tp "$REMOTE" | sort -r | tail -n +$((KEEP + 1)) | cut -d';' -f2)
  for f in "${OLD[@]}"; do
    [[ -n "$f" ]] && rclone deletefile "$REMOTE/$f"
  done
  rclone lsf "$REMOTE" | sed 's/^/remote: /'
else
  say "[dry-run] would keep the newest $KEEP objects in $REMOTE and delete the rest"
fi
say "done (apply=$APPLY)"
