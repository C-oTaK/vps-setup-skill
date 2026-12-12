#!/usr/bin/env bash
# Send a message to Discord. Installed as /usr/local/sbin/vps-notify by 85-notify.sh.
#   vps-notify error|warning|info "message"
#   vps-notify failed <unit>      (systemd OnFailure: error with the unit's last log lines)
# Two Discord webhooks, both in OpenBao (vps-setup-skill/config/alerts), read with a short-lived
# token of the "alerts" job (vps-job-token): webhook_url for errors and warnings, info_webhook_url
# (another channel) for successes; without info_webhook_url, successes are not sent. Only when
# OpenBao is down, sealed or unreachable, or the alerts job's login is refused, does a message fall
# back to the root-only copies (NOTIFY_FALLBACK=yes): /etc/vps-notify/webhook for errors/warnings,
# /etc/vps-notify/info-webhook for successes.
# No URL or token is ever on a command line.
set -Euo pipefail
D=/etc/vps-notify
source "$D/notify.env"   # NOTIFY_LEVEL NOTIFY_NAME
level="${1:-}"; msg="${2:-}"
if [[ "$level" == failed && -n "$msg" ]]; then
  unit="$msg"; level=error
  if command -v vps-unit-log >/dev/null; then
    msg="$(vps-unit-log "$unit" 2500)"   # status + last lines of that run, secrets masked
  else
    msg="Job **$unit** failed. Last log lines:"$'\n''```'$'\n'"$(journalctl -u "$unit" -n 15 --no-pager -o cat 2>/dev/null | tail -c 1500)"$'\n''```'
  fi
fi
[[ "$level" =~ ^(error|warning|info)$ && -n "$msg" ]] || { echo "usage: vps-notify error|warning|info \"message\"" >&2; exit 2; }
# NOTIFY_LEVEL: info = everything (successes too), warning = warnings + errors, error = errors only.
rank() { case "$1" in error) echo 3;; warning) echo 2;; *) echo 1;; esac; }
(( $(rank "$level") >= $(rank "${NOTIFY_LEVEL:-info}") )) || exit 0

url=""; reached=no
field=webhook_url; fallback="$D/webhook"
[[ "$level" != info ]] || { field=info_webhook_url; fallback="$D/info-webhook"; }
# A 1-hour token from the alerts job's single-use login (vps-job-token), revoked right after use.
login_err=""; errf="$(mktemp)"
if [[ -s /etc/vps-setup/approle/alerts/secret_id ]] && command -v vps-job-token >/dev/null \
   && BAO_TOKEN="$(vps-job-token alerts 2>"$errf")"; then
  export BAO_TOKEN BAO_ADDR=http://127.0.0.1:8200
  # Read the whole entry: success means OpenBao answered, so a missing field is "not configured",
  # never a reason to use the fallback.
  if data="$(docker exec -e BAO_TOKEN -e BAO_ADDR openbao bao kv get -mount=vps-setup-skill -format=json config/alerts 2>/dev/null)"; then
    reached=yes
    url="$(jq -r --arg f "$field" '.data.data[$f] // empty' <<<"$data" 2>/dev/null || true)"
  fi
  unset data
  docker exec -e BAO_TOKEN -e BAO_ADDR openbao bao token revoke -self >/dev/null 2>&1 || true
  unset BAO_TOKEN
else
  login_err="$(head -c 300 "$errf" 2>/dev/null)"
fi
rm -f "$errf"
if [[ -z "$url" && "$reached" == no ]]; then
  # OpenBao down, sealed or unreachable: the root-only copy of this level's webhook, if kept.
  url="$(cat "$fallback" 2>/dev/null || true)"
  # Say why the fallback was needed when it is not just OpenBao being down.
  [[ "$login_err" != *refused* ]] || msg+=$'\n\n'"⚠️ The alerts job could not log in to OpenBao: \`sudo vps-job-token status\`, then \`sudo vps-job-token reset alerts\`."
fi
# No success webhook configured (or kept): successes are simply not sent.
[[ -n "$url" || "$level" != info ]] || exit 0
[[ "$url" =~ ^https://(discord|discordapp)\.com/api/webhooks/ ]] || { echo "vps-notify: no Discord webhook available" >&2; exit 1; }

case "$level" in error) color=15158332; icon="🔴";; warning) color=15105570; icon="🟠";; *) color=3066993; icon="🟢";; esac
body="$(jq -n --arg t "$icon ${level^^} on ${NOTIFY_NAME:-$(hostname)}" --arg d "${msg:0:3900}" --argjson c "$color" \
  '{username: "vps", embeds: [{title: $t, description: $d, color: $c, timestamp: (now | todate)}]}')"
code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 -K <(printf 'url = "%s"\n' "$url") \
  -H 'Content-Type: application/json' --data-binary @- <<<"$body" || true)"
[[ "$code" =~ ^2 ]] || { echo "vps-notify: Discord answered HTTP $code" >&2; exit 1; }
