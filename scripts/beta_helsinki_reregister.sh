#!/usr/bin/env bash
# Re-register the beta VPN node "helsinki" as a NEW node on the API host (owner-run, as root, ON the API host).
#
# Why: the old node's agent files (/etc/detourvpn-node) are gone and the old credential cannot be
# recovered, so this creates a new node row, a new node agent install and new slot keys, and adds the
# new node to the window manifest. Dry run by default (reads only, changes nothing); --apply acts.
#
# Put these in /root/restore/ on the API host first (see the owner checklist):
#   node-agent-*.tar.gz   exactly one archive of services/node-agent (already there: node-agent-c4941e7.tar.gz)
#   node-bin/awg, node-bin/amneziawg-go     the two hash-pinned binaries copied from a working node
#                                           (/opt/detourvpn-node/current/ on NL or PL)
#   node-units/detourvpn-beta-node-agent.service, detourvpn-beta-slot-bootstrap.service,
#   node-units/detourvpn-beta-core@.service  from infra/beta-node/ in the repo
#
# Safety: refuses if /etc/detourvpn-node or /opt/detourvpn-node already exists unless --force-new
# (then they are MOVED aside to *.old-<time>, never deleted). Never prints credentials, private keys,
# header keys, the DB password or env values. Prints only fixed labels, the node id and status words.
set -Eeuo pipefail
export LC_ALL=C
umask 077
cd /

RESTORE_DIR=/root/restore
APP_DIR=/opt/detourvpn-beta
ENV_DIR=/etc/detourvpn-beta
API_ENV=$ENV_DIR/api.env
MANIFEST=$ENV_DIR/window-manifest.json
NODE_OPT=/opt/detourvpn-node
NODE_ETC=/etc/detourvpn-node
RUN_DIR=/run/detourvpn-beta
READY_URL=http://127.0.0.1:28000/api/v1/ready
UV_VERSION=0.11.17
NODE_NAME=detourvpn-beta-helsinki
NODE_REGION=helsinki
NODE_COUNTRY=FI
NODE_CITY=Helsinki
POOL_PEERS=32
SLOT_IF=dvbh1
SLOT_PORT=51901

apply=0; force_new=0
while (($#)); do
  case "$1" in
    --apply) apply=1 ;;
    --force-new) force_new=1 ;;
    --pool-peers) shift; POOL_PEERS="${1:-}" ;;
    *) printf 'usage: %s [--apply] [--force-new] [--pool-peers N]\n' "$0" >&2; exit 2 ;;
  esac
  shift
done
[[ "$POOL_PEERS" =~ ^([2-9]|[1-9][0-9]|1[0-9][0-9]|2[0-4][0-9]|250)$ ]] || { printf 'refused=pool_peers_invalid\n' >&2; exit 2; }

say() { printf '%s\n' "$*"; }
fail() { printf 'refused=%s\n' "$1" >&2; exit 1; }
PYBIN="$APP_DIR/.venv/bin/python"
STAGE=""
cleanup() { [[ -n "$STAGE" && -d "$STAGE" ]] && rm -rf -- "$STAGE"; return 0; }
trap cleanup EXIT
trap 'printf "failed_step=%s\n" "${step:-unknown}" >&2' ERR
step=preflight

# ---- preflight (read-only) -------------------------------------------------------------------
[[ "$(id -u)" == 0 ]] || fail not_root
[[ -r "$API_ENV" ]] || fail api_env_missing
[[ -x "$PYBIN" ]] || fail api_venv_missing
[[ -f "$MANIFEST" ]] || fail window_manifest_missing
id detourvpn-beta >/dev/null 2>&1 || getent group detourvpn-beta >/dev/null || fail group_detourvpn_beta_missing
for tool in ip nft curl tar sha256sum systemctl install journalctl; do command -v "$tool" >/dev/null || fail "tool_missing_$tool"; done
[[ -x /usr/lib/systemd/systemd-executor ]] || fail systemd_executor_missing
[[ -e /dev/net/tun ]] || fail dev_net_tun_missing

shopt -s nullglob
archives=("$RESTORE_DIR"/node-agent-*.tar.gz)
shopt -u nullglob
((${#archives[@]} == 1)) || fail node_agent_archive_not_exactly_one
ARCHIVE="${archives[0]}"
listing=$(tar -tzf "$ARCHIVE")
for member in services/node-agent/window_daemon.py services/node-agent/beta_node_preflight.py \
  services/node-agent/beta_slot_bootstrap.py services/node-agent/beta_slot_config.py \
  services/node-agent/window_gate.py services/node-agent/window_peer.py services/node-agent/window_pool.py \
  services/node-agent/window-requirements.txt; do
  grep -qx "$member" <<<"$listing" || fail "archive_missing_$(basename "$member")"
done
for needed in "$RESTORE_DIR/node-bin/awg" "$RESTORE_DIR/node-bin/amneziawg-go" \
  "$RESTORE_DIR/node-units/detourvpn-beta-node-agent.service" \
  "$RESTORE_DIR/node-units/detourvpn-beta-slot-bootstrap.service" \
  "$RESTORE_DIR/node-units/detourvpn-beta-core@.service"; do
  [[ -f "$needed" && ! -L "$needed" ]] || fail "restore_file_missing_$(basename "$needed")"
done
for tree in vpn_api/__init__.py vpn_api/tunnels/__init__.py vpn_api/tunnels/keys.py vpn_api/tunnels/awg_profile.py \
  vpn_api/tunnels/v3_contracts.py vpn_api/tunnels/window_journal.py vpn_api/tunnels/window_runtime.py; do
  [[ -f "$APP_DIR/services/api/src/$tree" ]] || fail "api_source_missing_$(basename "$tree")"
done

# Pinned binary hashes come from the node source itself (same check the node performs at runtime).
awg_hash=$(tar -xzOf "$ARCHIVE" services/node-agent/window_peer.py | sed -nE 's/^AWG_HASH = "([0-9a-f]{64})"$/\1/p')
core_hash=$(tar -xzOf "$ARCHIVE" services/node-agent/window_peer.py | sed -nE 's/^CORE_HASH = "([0-9a-f]{64})"$/\1/p')
[[ -n "$awg_hash" && -n "$core_hash" ]] || fail pinned_hashes_not_found
[[ "$(sha256sum "$RESTORE_DIR/node-bin/awg" | cut -d' ' -f1)" == "$awg_hash" ]] || fail awg_binary_hash_mismatch
[[ "$(sha256sum "$RESTORE_DIR/node-bin/amneziawg-go" | cut -d' ' -f1)" == "$core_hash" ]] || fail amneziawg_go_hash_mismatch

if [[ -e "$NODE_ETC" || -e "$NODE_OPT" ]]; then
  ((force_new == 1)) || fail existing_node_install_present_use_force_new
fi

# Uplink and public address are taken from the host itself (never typed or stored in the repo).
route_line=$(ip -4 route get 1.1.1.1 2>/dev/null | head -n1)
UPLINK=$(sed -nE 's/.* dev ([A-Za-z0-9_.-]+).*/\1/p' <<<"$route_line")
PUBLIC_IP=$(sed -nE 's/.* src ([0-9.]+).*/\1/p' <<<"$route_line")
[[ -n "$UPLINK" && -n "$PUBLIC_IP" ]] || fail uplink_not_detected
"$PYBIN" -I -c 'import ipaddress,sys; sys.exit(0 if ipaddress.IPv4Address(sys.argv[1]).is_global else 1)' "$PUBLIC_IP" || fail public_ip_not_global
UFW=absent
if command -v ufw >/dev/null 2>&1; then
  if ufw status 2>/dev/null | grep -q '^Status: active'; then UFW=active; else UFW=inactive; fi
fi
[[ "$(cat /proc/sys/net/ipv4/ip_forward)" == 1 ]] && FORWARD=on || FORWARD=off

say "preflight=ok"
say "uplink_detected=yes ufw=$UFW ip_forward=$FORWARD force_new=$force_new pool_peers=$POOL_PEERS"
say "plan: new node row ($NODE_NAME, disabled) via NodeRegistry; credential only under $RUN_DIR (0600)"
say "plan: install $NODE_OPT (agent sources, 6 vpn_api modules, pinned binaries, uv venv with hashed requirements, 3 units)"
say "plan: $NODE_ETC/slots.json, agent.json, awg/slot-1.conf, credential (new keys, 1 pool slot)"
say "plan: ufw route rules for $SLOT_IF <-> uplink and udp $SLOT_PORT (only if ufw is active)"
say "plan: start slot-bootstrap, activate node row, start node-agent"
say "plan: merge node into $MANIFEST (backup kept), restart detourvpn-beta-api, check $READY_URL"
if ((apply == 0)); then
  say "reregister=dry_run (nothing changed; run again with --apply)"
  exit 0
fi
say "reregister=apply"

# ---- helpers (all run with the API venv; fixed error codes only, never values) -----------------
STAGE=$(mktemp -d /root/.rereg-stage.XXXXXX)
tar -xzf "$ARCHIVE" -C "$STAGE" services/node-agent
export PYTHONPATH="$APP_DIR/services/api/src:$STAGE/services/node-agent" PYTHONDONTWRITEBYTECODE=1
install -d -m 0700 -o root -g root "$RUN_DIR"
STATE=$RUN_DIR/helsinki-rereg.state

run_py() { # $1 = fixed error label; code on stdin; extra args follow
  local label="$1"; shift
  "$PYBIN" -c "$(cat)" "$@" 2>/dev/null || { printf 'failed=%s\n' "$label" >&2; return 1; }
}

# ---- 1. new node row ---------------------------------------------------------------------------
step=provision
if [[ -f "$STATE" && -f "$RUN_DIR/helsinki-rereg-credential.json" ]]; then
  NODE_ID=$(sed -n '1p' "$STATE")
  say "step=provision_reused_from_earlier_run"
else
  KEY=$("$PYBIN" -I -c 'import uuid;print(uuid.uuid4())')
  NODE_ID=$(run_py provision_node "$KEY" "$NODE_NAME" "$NODE_REGION" "$NODE_COUNTRY" "$NODE_CITY" "$RUN_DIR/helsinki-rereg-credential.json" <<'PY'
import json, os, sys
from pathlib import Path
from uuid import UUID
import os as _os
env_path = Path("/etc/detourvpn-beta/api.env")
key, name, region, country, city, out = sys.argv[1:7]
inherited = {k: v for k, v in _os.environ.items() if k.startswith("VPN_")}
for k in inherited:
    _os.environ.pop(k, None)
from vpn_api.config import Settings
from vpn_api.db.connection import create_database_engine
from vpn_api.nodes.contracts import ProvisionNodeInput
from vpn_api.nodes.service import NodeRegistry
settings = Settings(_env_file=env_path)
if not (settings.environment == "closed" and settings.enable_auth and settings.beta_invites_only):
    raise SystemExit(1)
engine = create_database_engine(settings)
try:
    result = NodeRegistry(engine).provision(
        ProvisionNodeInput(idempotency_key=UUID(key), name=name, region=region, country_code=country, city=city),
        initial_status="disabled",
    )
finally:
    engine.dispose()
if result.replayed or result.secret is None:
    raise SystemExit(1)
payload = json.dumps({"version": 1, "node_id": str(result.node_id), "credential": result.secret}).encode("ascii") + b"\n"
fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
with os.fdopen(fd, "wb") as stream:
    stream.write(payload)
    stream.flush()
    os.fsync(stream.fileno())
print(result.node_id)
PY
  )
  printf '%s\n' "$NODE_ID" >"$STATE"
fi
[[ "$NODE_ID" =~ ^[0-9a-f-]{36}$ ]] || fail node_id_invalid
say "step=provision_ok node_id=$NODE_ID status=disabled"

# ---- 2. install /opt/detourvpn-node ------------------------------------------------------------
step=install
if [[ -e "$NODE_ETC" || -e "$NODE_OPT" ]]; then
  stamp=$(date +%Y%m%d%H%M%S)
  systemctl disable --now detourvpn-beta-node-agent.service detourvpn-beta-slot-bootstrap.service >/dev/null 2>&1 || true
  [[ -e "$NODE_ETC" ]] && mv -- "$NODE_ETC" "$NODE_ETC.old-$stamp"
  [[ -e "$NODE_OPT" ]] && mv -- "$NODE_OPT" "$NODE_OPT.old-$stamp"
  say "step=old_install_moved_aside"
fi
install -d -m 0700 "$NODE_OPT" "$NODE_OPT/current" "$NODE_OPT/vpn_api" "$NODE_OPT/vpn_api/tunnels" "$NODE_ETC" "$NODE_ETC/awg"
for name in window_daemon.py beta_node_preflight.py beta_slot_bootstrap.py window_gate.py window_peer.py window_pool.py; do
  install -m 0600 "$STAGE/services/node-agent/$name" "$NODE_OPT/$name"
done
[[ -f "$STAGE/services/node-agent/latency_probe.py" ]] && install -m 0600 "$STAGE/services/node-agent/latency_probe.py" "$NODE_OPT/latency_probe.py"
install -m 0600 "$STAGE/services/node-agent/window-requirements.txt" "$NODE_OPT/requirements.txt"
for name in __init__.py tunnels/__init__.py tunnels/keys.py tunnels/awg_profile.py tunnels/v3_contracts.py tunnels/window_journal.py tunnels/window_runtime.py; do
  install -m 0600 "$APP_DIR/services/api/src/vpn_api/$name" "$NODE_OPT/vpn_api/$name"
done
install -m 0700 "$RESTORE_DIR/node-bin/awg" "$NODE_OPT/current/awg"
install -m 0700 "$RESTORE_DIR/node-bin/amneziawg-go" "$NODE_OPT/current/amneziawg-go"

UV=/root/.cache/detourvpn-uv-bootstrap/bin/uv
if [[ ! -x "$UV" ]]; then
  python3 -m venv "$STAGE/uvboot"
  "$STAGE/uvboot/bin/pip" install -q "uv==$UV_VERSION" >/dev/null
  UV="$STAGE/uvboot/bin/uv"
fi
base_python=$(readlink -f "$PYBIN")
export UV_CACHE_DIR="$STAGE/uv-cache" UV_NO_CONFIG=1 UV_NO_PROGRESS=1
"$UV" venv --no-project --python "$base_python" "$NODE_OPT/.venv" >/dev/null 2>&1
"$UV" pip install --python "$NODE_OPT/.venv/bin/python" --require-hashes --no-deps --only-binary :all: \
  -r "$NODE_OPT/requirements.txt" >/dev/null 2>&1
"$NODE_OPT/.venv/bin/python" -I -c 'import pydantic' >/dev/null
say "step=install_ok"

# ---- 3. node configuration: keys, slots.json, agent.json, awg conf, credential -----------------
step=config
run_py render_node_config "$NODE_ID" "$PUBLIC_IP" "$POOL_PEERS" "$RUN_DIR/helsinki-rereg-credential.json" \
  "$RUN_DIR/helsinki-rereg-manifest-node.json" <<'PY'
import base64, json, os, sys
from pathlib import Path
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from beta_slot_config import render_configs

node_id, ip, pool, cred_path, entry_path = sys.argv[1:6]
cred = json.loads(Path(cred_path).read_bytes())
if cred["node_id"] != node_id or len(cred["credential"]) != 43:
    raise SystemExit(1)
private = X25519PrivateKey.generate().private_bytes(
    serialization.Encoding.Raw, serialization.PrivateFormat.Raw, serialization.NoEncryption())
source = {
    "version": 1, "node_id": node_id, "api_origin": "https://" + ip, "pool_peers": int(pool),
    "slots": [{
        "slot_id": 1, "endpoint": ip + ":51901",
        "server_private_key": base64.b64encode(private).decode("ascii"),
        "header_protection_key": base64.b64encode(os.urandom(32)).decode("ascii"),
    }],
}
rendered = render_configs(json.dumps(source, sort_keys=True).encode("ascii"))
root = Path("/etc/detourvpn-node")

def write_new(path, data):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "wb") as stream:
        stream.write(data)
        stream.flush()
        os.fsync(stream.fileno())

write_new(root / "slots.json", rendered["node_slots"])
write_new(root / "agent.json", rendered["agent_config"])
for name, data in rendered["awg_configs"].items():
    write_new(root / "awg" / name, data)
write_new(root / "credential", (cred["credential"] + "\n").encode("ascii"))
entry = json.loads(rendered["api_manifest"])["nodes"][0]
write_new(entry_path, (json.dumps(entry, sort_keys=True) + "\n").encode("ascii"))
PY
say "step=config_ok"

# ---- 4. units, firewall routing, slot bootstrap -------------------------------------------------
step=units
for unit in detourvpn-beta-node-agent.service detourvpn-beta-slot-bootstrap.service 'detourvpn-beta-core@.service'; do
  install -m 0644 -o root -g root "$RESTORE_DIR/node-units/$unit" "/etc/systemd/system/$unit"
done
systemctl daemon-reload
if [[ "$(cat /proc/sys/net/ipv4/ip_forward)" != 1 ]]; then
  printf 'net.ipv4.ip_forward = 1\n' >/etc/sysctl.d/99-detourvpn-node.conf
  sysctl -q -p /etc/sysctl.d/99-detourvpn-node.conf >/dev/null
  say "step=ip_forward_enabled"
fi
if [[ "$UFW" == active ]]; then
  ufw route allow in on "$SLOT_IF" out on "$UPLINK" comment 'detourvpn beta helsinki slot1' >/dev/null
  ufw route allow in on "$UPLINK" out on "$SLOT_IF" comment 'detourvpn beta helsinki slot1' >/dev/null
  ufw allow "$SLOT_PORT"/udp comment 'detourvpn beta helsinki slot1' >/dev/null
  say "step=ufw_rules_ok"
else
  say "step=ufw_skipped ($UFW)"
fi
step=bootstrap
systemctl enable --now detourvpn-beta-slot-bootstrap.service >/dev/null 2>&1
systemctl is-active --quiet detourvpn-beta-slot-bootstrap.service
systemctl is-active --quiet 'detourvpn-beta-core@1.service'
say "step=bootstrap_ok"

# ---- 5. activate the node row, start the agent -------------------------------------------------
step=activate
run_py activate_node_row "$NODE_ID" "$NODE_NAME" <<'PY'
import os, sys
from pathlib import Path
from uuid import UUID
for k in [k for k in os.environ if k.startswith("VPN_")]:
    os.environ.pop(k, None)
from sqlalchemy import select
from vpn_api.config import Settings
from vpn_api.db.connection import create_database_engine, transaction
from vpn_api.db.models import VPNNode
settings = Settings(_env_file=Path("/etc/detourvpn-beta/api.env"))
engine = create_database_engine(settings)
try:
    with transaction(engine) as session:
        node = session.scalar(select(VPNNode).where(VPNNode.id == UUID(sys.argv[1])).with_for_update())
        if node is None or node.name != sys.argv[2] or node.status != "disabled":
            raise SystemExit(1)
        node.status = "active"
finally:
    engine.dispose()
PY
step=agent
systemctl enable --now detourvpn-beta-node-agent.service >/dev/null 2>&1
sleep 3
systemctl is-active --quiet detourvpn-beta-node-agent.service
say "step=agent_started status=active"

# ---- 6. manifest merge, API restart, readiness -------------------------------------------------
step=manifest
BACKUP="$MANIFEST.bak-$(date +%Y%m%d%H%M%S)"
install -o root -g root -m 0600 "$MANIFEST" "$BACKUP"
run_py merge_manifest "$MANIFEST" "$RUN_DIR/helsinki-rereg-manifest-node.json" "$RUN_DIR/helsinki-rereg-manifest-new.json" <<'PY'
import json, sys
from pathlib import Path
from vpn_api.tunnels.window_profiles import WindowManifest
manifest_path, entry_path, out_path = sys.argv[1:4]
current = json.loads(Path(manifest_path).read_bytes().decode("utf-8-sig"))
entry = json.loads(Path(entry_path).read_bytes())
new_endpoints = {slot["endpoint"] for slot in entry["slots"]}
kept = [
    node for node in current["nodes"]
    if node["node_id"] != entry["node_id"] and not (new_endpoints & {slot["endpoint"] for slot in node["slots"]})
]
current["nodes"] = kept + [entry]
WindowManifest.model_validate(current)
data = (json.dumps(current, indent=2, sort_keys=True) + "\n").encode("utf-8")
import os
fd = os.open(out_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
with os.fdopen(fd, "wb") as stream:
    stream.write(data)
print("manifest_nodes_kept=%d total=%d" % (len(kept), len(current["nodes"])))
PY
install -o root -g detourvpn-beta -m 0640 "$RUN_DIR/helsinki-rereg-manifest-new.json" "$MANIFEST"
step=api_restart
systemctl restart detourvpn-beta-api.service
ready=0
for _ in $(seq 1 30); do
  code=$(curl -s -o /dev/null -w '%{http_code}' -m 3 "$READY_URL" || true)
  if [[ "$code" == 200 ]]; then ready=1; break; fi
  sleep 1
done
if ((ready == 0)); then
  install -o root -g detourvpn-beta -m 0640 "$BACKUP" "$MANIFEST"
  systemctl restart detourvpn-beta-api.service || true
  say "api_ready=no manifest=restored_from_backup"
  fail api_not_ready_after_manifest_change
fi
say "api_ready=200"
origin_code=$(curl -ks -o /dev/null -w '%{http_code}' -m 5 "https://$PUBLIC_IP/api/v1/ready" || true)
say "node_origin_probe_http=$origin_code (200 expected; if 403/000 the Caddy node allowlist lacks this host's own address)"

rm -f -- "$RUN_DIR"/helsinki-rereg-credential.json "$RUN_DIR"/helsinki-rereg-manifest-node.json \
  "$RUN_DIR"/helsinki-rereg-manifest-new.json "$STATE"

# ---- result (no secrets) -----------------------------------------------------------------------
say "node_id=$NODE_ID"
say "slot_bootstrap=$(systemctl is-active detourvpn-beta-slot-bootstrap.service || true) node_agent=$(systemctl is-active detourvpn-beta-node-agent.service || true) api=$(systemctl is-active detourvpn-beta-api.service || true)"
say "node_agent_journal_last3:"
journalctl -u detourvpn-beta-node-agent.service -n 3 --no-pager -o cat 2>/dev/null \
  | sed -E 's/[A-Za-z0-9+\/=_-]{32,}/<redacted>/g; s/[0-9]{1,3}(\.[0-9]{1,3}){3}/<ip>/g' || true
say "reregister=done (a finished run is not proof of a working tunnel: check from a phone)"
