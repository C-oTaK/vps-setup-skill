#!/usr/bin/env bash
# Discord alert when the OpenBao audit log shows unusual access. Installed as
# /usr/local/sbin/vps-audit-watch by 85-notify.sh; a timer runs it every 5 minutes.
#   vps-audit-watch            read the new part of the audit log, alert on what it finds
#   vps-audit-watch show [N]   print the unusual events of the last N hours (default 24), no alert
#
# What counts as unusual (each request once, from its "response" line):
#   - failed login on any method (wrong password, used or stolen job secret_id...)      -> error
#   - request denied by a policy, or with an unknown or expired token                   -> warning
#   - any use of a root token (95-openbao-admin.sh revokes it; it should not come back)  -> warning
#   - a change to audit devices, login methods, policies, admin passwords, or a new
#     root token being generated                                                         -> warning
#   - a successful login by a person (not a job) between AUDIT_QUIET_HOURS (local time) -> warning
# Not alerted: the jobs' own logins and reads, your daytime logins, health checks, and root token
# use or security changes made while a vps-setup step runs (/var/lib/vps-setup/runs; a run
# that never logged its end counts as 4 hours).
# Noise control: one message per run at most; each kind is sent at most once an hour, and what
# happened in between is counted into the next message.
# The log holds no secrets in clear (OpenBao HMACs them); messages show paths, names, addresses.
set -Euo pipefail
source /etc/vps-notify/notify.env   # AUDIT_QUIET_HOURS NOTIFY_NAME
LOG=/opt/openbao/logs/audit.log
STATE_DIR=/var/lib/vps-audit-watch
STATE="$STATE_DIR/state.json"
COOLDOWN=3600
MAX_READ=$((50 * 1024 * 1024))   # never read more than 50 MB in one run
QUIET="${AUDIT_QUIET_HOURS:-00-07}"
[[ "$QUIET" =~ ^([0-9]{1,2})-([0-9]{1,2})$ ]] || { echo "AUDIT_QUIET_HOURS must look like 00-07" >&2; exit 2; }
Q_FROM=$((10#${BASH_REMATCH[1]})); Q_TO=$((10#${BASH_REMATCH[2]}))

# classify: audit lines in, one JSON object per unusual event out: {kind, level, time, what, who, from}.
# Times are shown and compared in the server's local time zone (jq localtime uses it).
classify() {
  # -R + fromjson?: a damaged line is skipped instead of stopping the whole read.
  jq -cR --argjson qf "$Q_FROM" --argjson qt "$Q_TO" '
    fromjson? | select(.type == "response")
    | (.request.path // "") as $p
    # A refused login can have no top-level error, only an (HMACed) response.data.error.
    | (.error // (if .response.data.error then "refused" else "" end) // "") as $e | (.request.operation // "") as $op
    | ((.auth.policies // []) + (.auth.token_policies // [])) as $pol
    | (if ($p | test("^auth/.+/login")) and $e != "" then "(login refused)"
       else (.auth.metadata.role_name // .auth.metadata.username // .auth.display_name // "unknown") end) as $who
    | ((.time // "") | sub("\\.[0-9]+"; "") | (try (fromdateiso8601 | localtime) catch null)) as $lt
    | ($lt | if . then strftime("%d/%m %H:%M") else "?" end) as $when
    | ($lt | if . then .[3] else -1 end) as $hour
    | {epoch: ((.time // "") | sub("\\.[0-9]+"; "") | (try fromdateiso8601 catch 0)), time: $when, from: (.request.remote_address // "?"), who: $who,
       what: ($op + " " + $p + (if $e != "" then " (" + ($e | gsub("[\\n\\t*]+"; " ") | gsub("1 error occurred: "; "") | gsub("^ +| +$"; "")) + ")" else "" end))}
    + (if ($p | test("^auth/.+/login")) and $e != "" then {kind: "login_failed", level: "error"}
       elif ($e | test("permission denied|invalid token|bad token"; "i")) then {kind: "denied", level: "warning"}
       elif ($pol | index("root")) then {kind: "root", level: "warning"}
       elif $e == "" and ($op | test("^(create|update|delete)$"))
            and ($p | test("^sys/(audit|auth|policy|policies|generate-root|rotate|raw|seal)(/|$)|^auth/userpass/users/"))
         then {kind: "config", level: "warning"}
       elif $e == "" and ($p | test("^auth/.+/login")) and ((.request.mount_type // "") != "approle")
            and ($hour >= 0) and (if $qf <= $qt then ($hour >= $qf and $hour < $qt) else ($hour >= $qf or $hour < $qt) end)
         then {kind: "night_login", level: "warning"}
       else empty end)
  ' 2>/dev/null
}

title() {
  case "$1" in
    login_failed) echo "Failed OpenBao login(s)" ;;
    denied)       echo "Denied request(s)" ;;
    root)         echo "Root token used" ;;
    config)       echo "Security settings changed" ;;
    night_login)  echo "Login during quiet hours ($QUIET)" ;;
  esac
}
hint() {
  case "$1" in
    login_failed) echo "A job login refused means its one-time login was used elsewhere or a run was cut: \`sudo vps-job-token status\`, then \`sudo vps-job-token reset <job>\`." ;;
    denied)       echo "Something asked for more than its policy allows, or used a dead token." ;;
    root)         echo "Nothing should use a root token after setup: was it you (\`bao operator generate-root\`)?" ;;
    config)       echo "Expected during a \`vps-setup\` run; otherwise check who did it." ;;
    night_login)  echo "Was it you?" ;;
  esac
}

if [[ "${1:-}" == show ]]; then
  hours="${2:-24}"; [[ "$hours" =~ ^[0-9]+$ ]] || { echo "usage: vps-audit-watch show [hours]" >&2; exit 2; }
  since="$(date -u -d "-$hours hours" +%Y-%m-%dT%H:%M:%S)"
  { [[ ! -f "$LOG.1" ]] || cat "$LOG.1"; cat "$LOG"; } 2>/dev/null \
    | jq -cR --arg s "$since" 'fromjson? | select((.time // "") >= $s)' 2>/dev/null | classify \
    | jq -r '"\(.time)  \(.level | ascii_upcase | .[0:4])  \(.kind)  \(.who) from \(.from): \(.what)"'
  exit 0
fi

[[ -r "$LOG" ]] || { echo "No audit log at $LOG" >&2; exit 1; }
install -d -m 700 "$STATE_DIR"
st='{}'; [[ -s "$STATE" ]] && st="$(jq -c . "$STATE" 2>/dev/null || echo '{}')"
inode="$(stat -L -c %i "$LOG")"; size="$(stat -L -c %s "$LOG")"
s_inode="$(jq -r '.inode // empty' <<<"$st")"; s_off="$(jq -r '.offset // empty' <<<"$st")"

# New lines since the last run. First run: start at the end (no alerts about the past).
# After a rotation (new inode) the rest of the old file is in $LOG.1 (logrotate's delaycompress).
TMP="$(mktemp)"; trap 'rm -f "$TMP" "$TMP.part"' EXIT
grab() { # file from to: append the whole lines of bytes [from, to) to $TMP; print the new offset
  local f="$1" from="$2" to="$3" n k
  (( to - from > MAX_READ )) && from=$((to - MAX_READ))
  tail -c +"$((from + 1))" "$f" 2>/dev/null | head -c "$((to - from))" > "$TMP.part"
  n="$(stat -c %s "$TMP.part")"
  if (( n > 0 )) && [[ -n "$(tail -c 1 "$TMP.part")" ]]; then
    # The last line is still being written: leave it for the next run.
    k=$(( n - $(tail -n 1 "$TMP.part" | wc -c) ))
  else
    k=$n
  fi
  head -c "$k" "$TMP.part" >> "$TMP"
  echo $((from + k))
}
off="$size"
if [[ -n "$s_inode" && -n "$s_off" ]]; then
  if [[ "$s_inode" == "$inode" ]]; then
    (( s_off <= size )) || s_off=0   # truncated
    off="$(grab "$LOG" "$s_off" "$size")"
  else
    if [[ -f "$LOG.1" && "$(stat -L -c %i "$LOG.1")" == "$s_inode" ]]; then
      grab "$LOG.1" "$s_off" "$(stat -L -c %s "$LOG.1")" >/dev/null
    fi
    off="$(grab "$LOG" 0 "$size")"
  fi
fi

# Count this run's events per kind, add what earlier runs held back, send what is due.
now="$(date +%s)"
# Root token use and security changes made while a vps-setup step ran are the install's own work
# (e.g. 95-openbao-admin with the setup token): not reported. Refused logins and denied requests are.
windows="$(awk 'NF >= 3 { e = ($2 == "-") ? $1 + 14400 : $2; printf "%s[%d,%d]", (n++ ? "," : ""), $1 - 60, e + 60 }' \
  /var/lib/vps-setup/runs 2>/dev/null | sed 's/^/[/; s/$/]/')"
[[ -n "$windows" ]] || windows='[]'
events="$(classify < "$TMP" | jq -sc --argjson w "$windows" '
  map(select(.kind as $k | .epoch as $t
    | ($k != "root" and $k != "config") or ([$w[] | select($t >= .[0] and $t <= .[1])] | length == 0)))')"
st="$(jq -c --argjson ev "$events" --argjson now "$now" --argjson cd "$COOLDOWN" '
  .pending = (reduce $ev[] as $e (.pending // {};
      .[$e.kind].count += 1 | .[$e.kind].level = $e.level
      | .[$e.kind].samples = (((.[$e.kind].samples // []) + [$e]) | unique_by(.who, .what) | .[-3:])))
  | .due = [.pending | to_entries[] | select(.value.count > 0)
            | select(($now - ((.value.sent // 0))) >= $cd) | .key]
' <<<"$st")"
due="$(jq -r '.due | join(" ")' <<<"$st")"
if [[ -n "$due" ]]; then
  level=warning; msg="Unusual access in the OpenBao audit log:"$'\n'
  for k in $due; do
    [[ "$(jq -r --arg k "$k" '.pending[$k].level' <<<"$st")" != error ]] || level=error
    msg+=$'\n'"**$(title "$k")**: $(jq -r --arg k "$k" '.pending[$k].count' <<<"$st")"$'\n'
    msg+="$(jq -r --arg k "$k" '.pending[$k].samples[] | "- \(.time) \(.who) from \(.from): `\(.what | .[0:160] | gsub("`"; "'"'"'"))`"' <<<"$st")"$'\n'
    msg+="$(hint "$k")"$'\n'
  done
  msg+=$'\n'"Details: \`sudo vps-audit-watch show\`"
  if vps-notify "$level" "${msg:0:3800}"; then
    for k in $due; do
      st="$(jq -c --arg k "$k" --argjson now "$now" '.pending[$k] = {count: 0, samples: [], sent: $now}' <<<"$st")"
    done
  else
    echo "vps-audit-watch: could not send the alert; it is kept for the next run." >&2
  fi
fi
jq -c --arg i "$inode" --argjson o "$off" 'del(.due) | .inode = $i | .offset = $o' <<<"$st" > "$STATE.tmp" && mv -f "$STATE.tmp" "$STATE"
