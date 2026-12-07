#!/usr/bin/env bash
# HTTPS for the closed beta API host: Caddy + Let's Encrypt IP certificate (HTTP-01).
#
# Owner runs this as root on the beta host. Dry run by default; --apply makes changes.
#
#   bash beta_https_setup.sh --ip <PUBLIC_IPV4>                  closed: 404 on every HTTPS path
#   bash beta_https_setup.sh --ip <PUBLIC_IPV4> --apply
#   bash beta_https_setup.sh --ip <PUBLIC_IPV4> --expose-api --node-ip <NODE_IPV4> --apply
#
# Default is CLOSED: the certificate is issued and Caddy answers 404 on every path (infra/beta/
# Caddyfile.ip-closed). The API is not reachable from the internet in this mode.
# --expose-api switches to infra/beta/Caddyfile.ip (app and Mini App paths go to the API).
# Use it only after the owner confirms the auth, invite and admin gates (infra/beta/README.md).
#
# Needs in /root/restore/: certbot-requirements.txt (copy of infra/closed/certbot-requirements.txt).
# Needs on the host: /opt/detourvpn-beta (from beta_rebuild_host.sh) and /etc/detourvpn-beta/api.env.
#
# Output: fixed labels and states only. No keys, tokens or file contents.
set -Eeuo pipefail
export LC_ALL=C
export UV_PYTHON_INSTALL_DIR=/opt/detourvpn-python
umask 022

APP=/opt/detourvpn-beta
ACME=/var/lib/detourvpn-beta/acme
TLS=/etc/detourvpn-beta/tls
LIVE=/etc/letsencrypt/live/detourvpn-beta-live
CERTBOT=/opt/detourvpn-certbot/bin/certbot
CADDY_PKG='caddy=2.6.2-6ubuntu0.24.04.3'
UV=/root/.cache/detourvpn-uv-bootstrap/bin/uv
PY_VERSION=3.13
REQ_SRC=/root/restore/certbot-requirements.txt
IPV4_RE='^([0-9]{1,3}\.){3}[0-9]{1,3}$'

say() { printf '%s\n' "$*"; }
fail() { printf 'refused=%s\n' "$1" >&2; exit 1; }

apply=0
expose=0
ip=""
node_ip=""
node_ips=""
while (($#)); do
  case "$1" in
    --apply) apply=1 ;;
    --expose-api) expose=1 ;;
    --ip) ip=${2:-}; shift ;;
    --node-ip) node_ip=${2:-}; shift ;;
    --node-ips) node_ips=${2:-}; shift ;;
    *) printf 'usage: %s --ip IPV4 [--expose-api --node-ip IPV4] [--apply]\n' "$0" >&2; exit 2 ;;
  esac
  shift
done

# ---- preflight (read-only) -------------------------------------------------------------------
[[ "$(id -u)" == 0 ]] || fail not_root
grep -q '^VERSION_ID="24.04"' /etc/os-release || fail os_not_ubuntu_24_04
[[ "$ip" =~ $IPV4_RE ]] || fail ip_argument_missing_or_invalid
# --node-ips "A B": node paths (v3 window agent POSTs) from these addresses.
# With --expose-api the user API paths are also opened, and node paths use this same list.
node_mode=0
if [[ -n "$node_ips" ]]; then
  for n in $node_ips; do [[ "$n" =~ $IPV4_RE ]] || fail bad_address_in_node_ips; done
  if (( expose )); then
    node_ip="$node_ips"
  else
    node_mode=1
  fi
fi
if (( expose )) && [[ -z "$node_ips" ]]; then
  [[ "$node_ip" =~ $IPV4_RE ]] || fail node_ip_required_with_expose_api
fi
ip -4 -o address show | grep -q " $ip/" || fail ip_not_on_this_host
test -f "$APP/infra/beta/Caddyfile.ip-bootstrap" || fail app_files_missing_rebuild_first
test -f "$APP/infra/beta/Caddyfile.ip-closed" || fail app_files_missing_rebuild_first
test -f "$APP/infra/beta/deploy-certificate.sh" || fail app_files_missing_rebuild_first
if (( expose )); then test -f "$APP/infra/beta/Caddyfile.ip" || fail app_files_missing_rebuild_first; fi
test -r /etc/detourvpn-beta/api.env || fail api_env_missing
test -x "$UV" || fail uv_bootstrap_missing_rebuild_first
if [[ ! -f "$APP/infra/closed/certbot-requirements.txt" ]]; then
  test -f "$REQ_SRC" || fail certbot_requirements_missing_copy_to_restore_folder
fi

say "preflight=ok"
say "plan: install Caddy $CADDY_PKG (pinned) and certbot 5.8.0 (hash-pinned) into /opt/detourvpn-certbot"
say "plan: HTTP challenge on port 80 for $ip, then staging certificate, then real certificate"
if (( expose )); then
  say "plan: Caddy config = Caddyfile.ip (API paths OPEN to the internet), node $node_ip"
else
  say "plan: Caddy config = Caddyfile.ip-closed (404 on every HTTPS path, API not exposed)"
fi
say "plan: TLS files to $TLS (group caddy), renewal hook, renewal timer, enable caddy"

if (( apply == 0 )); then
  say "https_setup=dry_run (nothing changed; run again with --apply)"
  exit 0
fi

say "https_setup=apply"

# ---- 1. packages ------------------------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq --no-install-recommends "$CADDY_PKG" ca-certificates openssl curl >/dev/null
systemctl stop caddy 2>/dev/null || true
say "step=caddy_installed"

# ---- 2. certbot (hash-pinned) -----------------------------------------------------------------
if [[ ! -f "$APP/infra/closed/certbot-requirements.txt" ]]; then
  install -d -o root -g root -m 0755 "$APP/infra/closed"
  install -o root -g root -m 0644 "$REQ_SRC" "$APP/infra/closed/certbot-requirements.txt"
fi
rm -rf -- /opt/detourvpn-certbot
"$UV" venv /opt/detourvpn-certbot --python "$PY_VERSION" >/dev/null
"$UV" pip sync --python /opt/detourvpn-certbot/bin/python --require-hashes \
  "$APP/infra/closed/certbot-requirements.txt" >/dev/null
test -x "$CERTBOT"
chmod -R a+rX /opt/detourvpn-certbot /opt/detourvpn-python
say "step=certbot_ok"

# ---- 3. HTTP challenge ------------------------------------------------------------------------
install -d -o root -g root -m 0755 "$ACME/.well-known/acme-challenge"
printf 'detourvpn-acme-preflight\n' > "$ACME/.well-known/acme-challenge/preflight"
chmod 0644 "$ACME/.well-known/acme-challenge/preflight"
sed "s/{\$DETOURVPN_BETA_IP}/$ip/g" "$APP/infra/beta/Caddyfile.ip-bootstrap" > /etc/caddy/Caddyfile
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null
systemctl enable caddy >/dev/null 2>&1 || true
systemctl restart caddy
test "$(curl -fsS --max-time 10 "http://$ip/.well-known/acme-challenge/preflight")" = detourvpn-acme-preflight \
  || fail http_challenge_not_reachable_check_provider_firewall_port_80
say "step=http_challenge_ok"

# ---- 4. certificate: staging first, then real -------------------------------------------------
install -d -m 0700 /etc/letsencrypt-staging /var/lib/letsencrypt-staging /var/log/letsencrypt-staging
"$CERTBOT" certonly --non-interactive --agree-tos --register-unsafely-without-email \
  --staging --config-dir /etc/letsencrypt-staging --work-dir /var/lib/letsencrypt-staging \
  --logs-dir /var/log/letsencrypt-staging --cert-name detourvpn-beta-live \
  --preferred-profile shortlived --keep-until-expiring --webroot -w "$ACME" --ip-address "$ip" >/dev/null
say "step=staging_certificate_ok"
"$CERTBOT" certonly --non-interactive --agree-tos --register-unsafely-without-email \
  --cert-name detourvpn-beta-live --preferred-profile shortlived --keep-until-expiring \
  --webroot -w "$ACME" --ip-address "$ip" >/dev/null
test -f "$LIVE/fullchain.pem"
say "step=certificate_ok"

# ---- 5. TLS files for Caddy -------------------------------------------------------------------
# Caddy (user caddy) must traverse /etc/detourvpn-beta but cannot read the secrets inside it.
chmod 0711 /etc/detourvpn-beta
install -d -o root -g caddy -m 0750 "$TLS"
install -o root -g caddy -m 0640 "$LIVE/fullchain.pem" "$TLS/fullchain.pem"
install -o root -g caddy -m 0640 "$LIVE/privkey.pem" "$TLS/privkey.pem"
install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
install -o root -g root -m 0755 "$APP/infra/beta/deploy-certificate.sh" \
  /etc/letsencrypt/renewal-hooks/deploy/detourvpn-beta.sh
say "step=tls_files_ok"

# ---- 6. Caddy site ----------------------------------------------------------------------------
if (( node_mode )); then
  # Node paths only. Same reverse proxy and path list as infra/beta/Caddyfile.ip; everything else 404.
  cat > /etc/caddy/Caddyfile <<CADDY
{
	auto_https disable_certs
}
http://$ip {
	handle /.well-known/acme-challenge/* {
		root * /var/lib/detourvpn-beta/acme
		file_server
	}
	handle {
		redir https://$ip{uri} permanent
	}
}
https://$ip {
	tls /etc/detourvpn-beta/tls/fullchain.pem /etc/detourvpn-beta/tls/privkey.pem
	header {
		X-Content-Type-Options "nosniff"
		Referrer-Policy "no-referrer"
	}
	@beta_node_v3 {
		remote_ip $node_ips
		method POST
		path /api/internal/v3/windows/inventory /api/internal/v3/windows/start /api/internal/v3/windows/poll
	}
	handle @beta_node_v3 {
		reverse_proxy 127.0.0.1:28000 {
			header_up X-Forwarded-For {remote_host}
		}
	}
	handle {
		respond 404
	}
}
CADDY
else
src="$APP/infra/beta/Caddyfile.ip-closed"
if (( expose )); then src="$APP/infra/beta/Caddyfile.ip"; fi
sed -e "s/{\$DETOURVPN_BETA_IP}/$ip/g" \
    -e "s/{\$DETOURVPN_BETA_NODE_IP}/${node_ip:-203.0.113.1}/g" "$src" > /etc/caddy/Caddyfile
fi
caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null
systemctl restart caddy
systemctl is-active --quiet caddy || fail caddy_not_active
say "step=caddy_site_ok mode=$( ((expose)) && echo api_exposed || echo closed )"

# ---- 7. renewal timer -------------------------------------------------------------------------
cat > /etc/systemd/system/detourvpn-beta-certificate.service <<'UNIT'
[Unit]
Description=Renew isolated beta IP certificate and check remaining lifetime
After=network-online.target caddy.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/opt/detourvpn-certbot/bin/certbot renew --quiet --cert-name detourvpn-beta-live
ExecStart=/usr/bin/openssl x509 -checkend 172800 -noout -in /etc/detourvpn-beta/tls/fullchain.pem
TimeoutStartSec=15min
UMask=0077
PrivateTmp=true
UNIT
cat > /etc/systemd/system/detourvpn-beta-certificate.timer <<'UNIT'
[Unit]
Description=Daily check of the isolated beta IP certificate

[Timer]
OnCalendar=*-*-* 03:17:00
RandomizedDelaySec=900
Persistent=true

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now detourvpn-beta-certificate.timer >/dev/null 2>&1
say "step=renewal_timer_ok"

# ---- 8. checks --------------------------------------------------------------------------------
code_ready=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "https://$ip/api/v1/ready" || true)
code_root=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 "https://$ip/" || true)
say "check: https /api/v1/ready=$code_ready (closed mode expects 404; exposed mode expects 200)"
say "check: https /=$code_root (expects 404)"
cert_end=$(echo | openssl s_client -connect "$ip:443" -servername "$ip" 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null || true)
say "check: certificate $cert_end"
say "https_setup=done"
