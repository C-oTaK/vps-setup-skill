#!/usr/bin/env bash
# Send a message to Discord. Installed as /usr/local/sbin/vps-notify by 85-notify.sh.
#   vps-notify error|warning|info "message"
#   vps-notify failed <unit>      (systemd OnFailure: error with the unit's last log lines)
# Webhook URL: read from OpenBao (vps-setup-skill/config/alerts) with the read-only "alerts" job
# token; only when OpenBao is down or sealed (exactly when an alert matters) it falls back to the
# root-only copy in /etc/vps-notify/webhook, if NOTIFY_FALLBACK=yes. Never on a command line.
set -Euo pipefail
D=/etc/vps-notify
source "$D/notify.env"   # NOTIFY_LEVEL NOTIFY_NAME
level="${1:-}"; msg="${2:-}"
if [[ "$level" == failed && -n "$msg" ]]; then
  unit="$msg"; level=error
  msg="Job **$unit** failed. Last log lines:"$'\n''```'$'\n'"$(journalctl -u "$unit" -n 15 --no-pager -o cat 2>/dev/null | tail -c 1500)"$'\n''```'
fi
[[ "$level" =~ ^(error|warning|info)$ && -n "$msg" ]] || { echo "usage: vps-notify error|warning|info \"message\"" >&2; exit 2; }
[[ "$level" != warning || "${NOTIFY_LEVEL:-warning}" == warning ]] || exit 0   # NOTIFY_LEVEL=error: errors only

url=""
TOKEN=/etc/vps-setup/tokens/alerts
if [[ -s "$TOKEN" ]]; then
  export BAO_TOKEN BAO_ADDR=http://127.0.0.1:8200
  BAO_TOKEN="$(<"$TOKEN")"
  url="$(docker exec -e BAO_TOKEN -e BAO_ADDR openbao bao kv get -mount=vps-setup-skill -field=webhook_url config/alerts 2>/dev/null || true)"
  # Keep the periodic token alive (32-day period; this runs at least daily).
  docker exec -e BAO_TOKEN -e BAO_ADDR openbao bao token renew >/dev/null 2>&1 || true
  unset BAO_TOKEN
fi
[[ -n "$url" ]] || url="$(cat "$D/webhook" 2>/dev/null || true)"
[[ "$url" =~ ^https://(discord|discordapp)\.com/api/webhooks/ ]] || { echo "vps-notify: no Discord webhook available" >&2; exit 1; }

case "$level" in error) color=15158332; icon="🔴";; warning) color=15105570; icon="🟠";; *) color=3066993; icon="🟢";; esac
body="$(jq -n --arg t "$icon ${level^^} on ${NOTIFY_NAME:-$(hostname)}" --arg d "${msg:0:3900}" --argjson c "$color" \
  '{username: "vps", embeds: [{title: $t, description: $d, color: $c, timestamp: (now | todate)}]}')"
code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 -K <(printf 'url = "%s"\n' "$url") \
  -H 'Content-Type: application/json' --data-binary @- <<<"$body" || true)"
[[ "$code" =~ ^2 ]] || { echo "vps-notify: Discord answered HTTP $code" >&2; exit 1; }
