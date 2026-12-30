#!/usr/bin/env bash
# Serve mode — GitHub Actions as the mobile-app host:
#   1. join the tailnet as an ephemeral Tailscale node (stable hostname: gh-agent)
#   2. run `opencode serve` (API + web, Basic auth) and `opencode pair` (one-time QR)
#   3. push the connection info + QR to the user's chat through the worker
#   4. babysit until: /off, idle (no connected client), or the ~6h cap
#      (worker re-dispatches a fresh runner; hostname + password are stable, so
#       paired mobile clients simply reconnect)
set -uo pipefail

# public-repo hygiene: mask runtime secrets in Actions logs
[ -n "${TS_AUTHKEY:-}" ] && echo "::add-mask::$TS_AUTHKEY"
[ -n "${RUNNER_TOKEN:-}" ] && echo "::add-mask::$RUNNER_TOKEN"

: "${WORKER_URL:?WORKER_URL missing}"
: "${RUNNER_TOKEN:?RUNNER_TOKEN missing}"
API="$WORKER_URL/agent"

CHECK_S=20
IDLE_OFF_MIN=20     # no connected client for this long -> auto shutdown
HARD_CAP_MIN=330    # hand over to a fresh runner before GitHub's ~6h job kill
START_TS="$(date +%s)"
LAST_CONN="$START_TS"
LAST_HB=0
REASON="cap"

say() { echo "[serve] $*"; }

announce() {
  curl -sf -X POST "$API/announce" -H "Authorization: Bearer $RUNNER_TOKEN" \
    -H 'Content-Type: application/json' -d "$1" >/dev/null 2>&1 || true
}

off_now() {
  curl -sf -X POST "$API/next" -H "Authorization: Bearer $RUNNER_TOKEN" \
    -H 'Content-Type: application/json' -d '{"check":"off"}' 2>/dev/null \
    | jq -r '.off // false'
}

cleanup() {
  say "shutdown reason=$REASON"
  announce "{\"kind\":\"serve-down\",\"reason\":\"$REASON\"}"
  # remove the ephemeral node immediately so the next runner can reuse the
  # hostname (renewal); without logout, Tailscale renames the new node
  sudo tailscale logout >/dev/null 2>&1 || true
  pkill -f "opencode serve" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# ---- 1) config from the worker (model key + fixed server password) ----
CFG="$(curl -sf "$API/serve-config" -H "Authorization: Bearer $RUNNER_TOKEN" 2>/dev/null)" || {
  echo "FATAL: /agent/serve-config unreachable"; exit 1
}
OC_KEY="$(echo "$CFG" | jq -r '.opencode_key // ""')"
SRV_PASS="$(echo "$CFG" | jq -r '.password // ""')"
IDLE_OFF_MIN="$(echo "$CFG" | jq -r '.idle_min // 20')"
[ -z "$SRV_PASS" ] && { echo "FATAL: empty server password"; exit 1; }

mkdir -p "$HOME/.config/opencode"
# NOTE: no permission block — denying built-in tools breaks the zen free tier
cat > "$HOME/.config/opencode/opencode.json" <<JSON
{
  "\$schema": "https://opencode.ai/config.json",
  "share": "disabled",
  "provider": { "opencode": { "options": { "apiKey": "$OC_KEY" } } }
}
JSON
# the pair endpoint binds localhost unless the shared service hostname is widened
opencode service set hostname 0.0.0.0 >/dev/null 2>&1 || true

# ---- 2) join the tailnet (ephemeral node, stable hostname) ----
curl -fsSL https://tailscale.com/install.sh | sh >/dev/null 2>&1
sudo mkdir -p /var/lib/tailscale
sudo tailscaled --state=/var/lib/tailscale/tailscaled.state \
  --socket=/var/run/tailscale/tailscaled.sock >/tmp/tsd.log 2>&1 &
sleep 3
up_ok=""
for i in 1 2 3 4 5; do
  if sudo tailscale up --authkey="$TS_AUTHKEY" --hostname=gh-agent --timeout=90s 2>/tmp/tsup.err; then
    SELF="$(sudo tailscale status --json 2>/dev/null | jq -r '.Self.DNSName // ""' | sed 's/\.$//')"
    # DNSName is the full MagicDNS name (gh-agent.<tailnet>.ts.net); a clash
    # would come up as gh-agent-1.<tailnet>.ts.net
    case "$SELF" in
      gh-agent|gh-agent.*) up_ok=1; break ;;
      *) say "hostname came up as '$SELF' (clash with previous node?) — retrying"
         sudo tailscale logout >/dev/null 2>&1; sleep 10 ;;
    esac
  else
    say "tailscale up failed (attempt $i): $(head -c 300 /tmp/tsup.err)"
    sleep 10
  fi
done
[ -n "$up_ok" ] || { REASON="tailscale-failed"; exit 1; }
TS_HOST="$(sudo tailscale status --json | jq -r '.Self.DNSName // ""' | sed 's/\.$//')"
TS_IP="$(sudo tailscale ip -4 | head -1)"
say "tailnet node up: $TS_HOST ($TS_IP)"

# ---- 3) start the opencode server ----
mkdir -p work/serve && cd work/serve
cp -f "$GITHUB_WORKSPACE/AGENTS.md" . 2>/dev/null || true
OPENCODE_PASSWORD="$SRV_PASS" opencode serve --hostname 0.0.0.0 --port 4096 >/tmp/serve.log 2>&1 &
up=""
for i in $(seq 1 30); do
  curl -sf -u "opencode:$SRV_PASS" http://127.0.0.1:4096/api/info >/dev/null 2>&1 && { up=1; break; }
  sleep 2
done
[ -n "$up" ] || { REASON="serve-failed"; say "$(tail -c 300 /tmp/serve.log)"; exit 1; }
say "opencode listening on :4096"

# ---- 4) one-time pairing link + QR ----
# (the pair link is single-use and expires in 5 min; manual connection with
#  url + user "opencode" + password stays valid forever — both are announced)
OPENCODE_PASSWORD="$SRV_PASS" nohup opencode pair >/tmp/pair.log 2>&1 &
PAIR_URL=""
for i in $(seq 1 10); do
  PAIR_URL="$(grep -Eo 'http://127\.0\.0\.1:[0-9]+/auth/connect/[^ ]+' /tmp/pair.log | head -1)"
  [ -n "$PAIR_URL" ] && break
  sleep 1
done
PAIR_URL="${PAIR_URL/127.0.0.1/$TS_HOST}"
QR_B64=""
if [ -n "$PAIR_URL" ]; then
  say "pair link: $PAIR_URL"
  python3 -m pip install --quiet --user qrcode 2>/dev/null || true
  QR_B64="$(PAIR_URL="$PAIR_URL" python3 - <<'PY' 2>/dev/null
import base64, io, os
try:
    import qrcode
    img = qrcode.make(os.environ["PAIR_URL"])
    b = io.BytesIO(); img.save(b, format="PNG")
    print(base64.b64encode(b.getvalue()).decode())
except Exception:
    pass
PY
)"
else
  say "pair link missing — manual connection still works"
fi

# ---- 5) tell the user (worker forwards to telegram + bale) ----
announce "$(jq -cn \
  --arg url "http://$TS_HOST:4096" --arg host "$TS_HOST" --arg pass "$SRV_PASS" \
  --arg link "$PAIR_URL" --arg qr "$QR_B64" --argjson run "${GITHUB_RUN_ID:-0}" \
  '{kind:"serve-up",url:$url,host:$host,password:$pass,link:$link,qr_b64:$qr,run_id:$run}')"
say "announced: http://$TS_HOST:4096"

# ---- 6) babysit: /off | idle | hard-cap renewal ----
while true; do
  sleep "$CHECK_S"
  if [ "$(off_now)" = "true" ]; then REASON="off"; exit 0; fi
  # client activity = any ESTABLISHED tcp session on the server/pair ports
  if ss -tn state established 2>/dev/null | grep -qE ':(4096|49374) '; then
    LAST_CONN="$(date +%s)"
  fi
  now="$(date +%s)"
  if [ $((now - LAST_HB)) -ge 300 ]; then
    announce '{"kind":"serve-hb"}'
    LAST_HB="$now"
  fi
  if [ $((now - LAST_CONN)) -ge $((IDLE_OFF_MIN * 60)) ]; then
    REASON="idle"
    exit 0
  fi
  if [ $((now - START_TS)) -ge $((HARD_CAP_MIN * 60)) ]; then
    # worker sees serve-down(reason=renew) and dispatches a fresh runner;
    # cleanup() logs out the ephemeral node so the hostname stays "gh-agent"
    REASON="renew"
    exit 0
  fi
done
