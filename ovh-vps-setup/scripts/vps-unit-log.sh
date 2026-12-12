#!/usr/bin/env bash
# Why a systemd unit failed, in a form safe to send to Discord. Installed as
# /usr/local/sbin/vps-unit-log by 85-notify.sh; used by vps-health and vps-notify.
#   vps-unit-log <unit> [max-chars]     (default 1200 characters)
# Prints one line (how it ended, exit status, when), then the last log lines of its last run in a
# code block: systemd's start/stop chatter dropped, long lines cut, and anything that looks like a
# secret (webhook URLs, tokens, passwords, keys, long random strings) replaced by [hidden]. The
# masking is a safety net, not a guarantee: the scripts already keep secrets out of their logs.
set -Euo pipefail
unit="${1:-}"; max="${2:-1200}"
[[ -n "$unit" && "$max" =~ ^[0-9]+$ ]] || { echo "usage: vps-unit-log <unit> [max-chars]" >&2; exit 2; }
[[ "$unit" == *.* ]] || unit+=.service

prop() { systemctl show "$unit" -p "$1" --value 2>/dev/null; }
result="$(prop Result)"; status="$(prop ExecMainStatus)"; inv="$(prop InvocationID)"
when="$(prop InactiveEnterTimestamp)"; [[ -n "$when" && "$when" != n/a ]] && when="$(date -d "$when" '+%d/%m %H:%M' 2>/dev/null || echo "$when")"
head="**$unit** failed (${result:-unknown result}"
[[ -z "$status" || "$status" == 0 ]] || head+=", exit status $status"
head+=")"
[[ -z "$when" || "$when" == n/a ]] || head+=" at $when"

# Lines of the last run only (its invocation id), else the unit's lines of the last day.
lines=""
if [[ -n "$inv" ]]; then
  lines="$(journalctl --no-pager -o cat -n 60 "_SYSTEMD_INVOCATION_ID=$inv" + "INVOCATION_ID=$inv" 2>/dev/null || true)"
fi
[[ -n "$lines" ]] || lines="$(journalctl --no-pager -o cat -n 60 -u "$unit" --since '-1 day' 2>/dev/null || true)"

redact() {
  perl -pe '
    s{https?://\S*/api/webhooks/\S*}{[webhook hidden]}g;
    s{(://)[^/@\s]+:[^/@\s]+@}{$1\[hidden\]@}g;
    s{\b(Bearer|Basic)\s+[\w.~+/=-]+}{$1 \[hidden\]}gi;
    s{\b((?:token|secret|password|passwd|pass|api[_-]?key|private[_-]?key|access[_-]?key|authorization|credential)\w*["\x27]?\s*[:=]\s*)[^\s,;]+}{$1\[hidden\]}gi;
    s{\b(?:s|hvs|hvb|hvr|b|r)\.[\w-]{20,}}{[token hidden]}g;
    # Long random-looking strings (keys, base64): letters and digits mixed, 32+ characters.
    s{(?=[\w+/=-]*\d)(?=[\w+/=-]*[A-Za-z])[\w+/=-]{32,}}{[hidden]}g;
  '
}
body="$(printf '%s\n' "$lines" \
  | grep -vE '^(Starting|Started|Stopping|Stopped|Finished) |: Deactivated successfully\.$|: Consumed .* CPU time|: Main process exited, |: Failed with result |^$' \
  | redact | cut -c1-240 | sed 's/```/ʼʼʼ/g' | tail -n 12)"
[[ -n "$body" ]] || body="(no log lines found: journalctl -u $unit)"
# Fit in max: drop the oldest lines first.
room=$(( max - ${#head} - 10 ))
while (( ${#body} > room )) && [[ "$body" == *$'\n'* ]]; do body="${body#*$'\n'}"; done
(( ${#body} <= room )) || body="${body:0:room}"
printf '%s\n```\n%s\n```\n' "$head" "$body"
