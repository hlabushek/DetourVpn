# Recovery helper for the beta Germany node (window holds without receipts).
#
# Default: read-only. Prints what it would do and counts unsettled holds.
# -Execute: takes a database backup on the API host, then stops.
# Settling holds is NOT done here: it needs an explicit observation decision
# (ADR-179: "not_opened" vs "unknown") because it changes quota balances.
#
# Usage (run in the project folder on your PC; you type the root password yourself):
#   powershell -ExecutionPolicy Bypass -File .\scripts\beta_germany_recover.ps1 -ApiHost <IP>
#   powershell -ExecutionPolicy Bypass -File .\scripts\beta_germany_recover.ps1 -ApiHost <IP> -Execute

param(
    [Parameter(Mandatory = $true)][string]$ApiHost,
    [switch]$Execute
)

$container = 'detourvpn-beta-postgres-1'
$countSql = 'SELECT count(*) FROM peer_window_holds h LEFT JOIN peer_window_receipts r ON r.window_id = h.id WHERE r.window_id IS NULL;'

Write-Host "Step 1 (read-only): count holds without receipt"
$count = ssh "root@$ApiHost" "docker exec -i $container sh -c 'PGPASSWORD=`$POSTGRES_PASSWORD psql -U `$POSTGRES_USER -d `$POSTGRES_DB -tA -c `"$countSql`"'"
Write-Host "Holds without receipt: $count"

if (-not $Execute) {
    Write-Host ""
    Write-Host "Dry run. Nothing changed. Add -Execute to take the backup."
    exit 0
}

Write-Host ""
Write-Host "Step 2: database backup on the API host (written to /root)"
$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
ssh "root@$ApiHost" "docker exec $container sh -c 'PGPASSWORD=`$POSTGRES_PASSWORD pg_dump -U `$POSTGRES_USER -d `$POSTGRES_DB' | gzip > /root/beta-db-backup-$stamp.sql.gz && ls -l /root/beta-db-backup-$stamp.sql.gz"

Write-Host ""
Write-Host "Backup done. Next steps are manual:"
Write-Host "  1. Decide the observation for the stale holds (ADR-179): not_opened or unknown."
Write-Host "  2. Settle them through the API code path, not by SQL. Not implemented yet."
Write-Host "  3. On the Germany node: systemctl restart detourvpn-beta-node-agent"
Write-Host "  4. Admin panel: Germany must show 'На связи'. Then a phone test without VPN."
