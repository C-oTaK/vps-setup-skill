#!/usr/bin/env bash
# Daily health check -> Discord. Installed as /usr/local/sbin/vps-health by 85-notify.sh.
# Errors: things that are broken now. Warnings: things that will break if nobody acts.
set -Euo pipefail
source /etc/vps-notify/notify.env   # SKILL_DIR BACKUP_DIR
errors=(); warnings=()

# OpenBao
st="$(docker exec openbao bao status -format=json 2>/dev/null || true)"
case "$(jq -r '.sealed | tostring' <<<"$st" 2>/dev/null)" in
  false) ;;
  true)  errors+=("OpenBao is **sealed**: projects cannot read secrets. Run \`bao-unseal\`.") ;;
  *)     errors+=("OpenBao is **not responding** (\`docker logs openbao\`).") ;;
esac

# Backups
newest="$(find "$BACKUP_DIR" -name '*.snap' -mtime -2 2>/dev/null | head -1)"
[[ -n "$newest" ]] || errors+=("No OpenBao backup in the last 2 days (\`journalctl -u openbao-backup\`).")

# Disk
use="$(df --output=pcent / | tail -1 | tr -dc 0-9)"
if   (( use >= 90 )); then errors+=("Disk / is ${use}% full.")
elif (( use >= 80 )); then warnings+=("Disk / is ${use}% full.")
fi

# Memory: what is left for new work. Swap counts only while RAM is also tight: pages stay in swap
# after a spike ends, so swap use alone is not a sign of a shortage.
avail="$(awk '/MemTotal/{t=$2} /MemAvailable/{a=$2} END{print int(a*100/t)}' /proc/meminfo)"
swap="$(awk '/SwapTotal/{t=$2} /SwapFree/{f=$2} END{print (t ? int((t-f)*100/t) : 0)}' /proc/meminfo)"
(( avail >= 10 )) || warnings+=("Only ${avail}% of RAM available (\`docker stats --no-stream\`).")
(( swap < 50 || avail >= 25 )) || warnings+=("Swap ${swap}% used and ${avail}% of RAM available: the server is short of RAM.")

# Failed systemd units, each with why it failed (vps-unit-log: status + last log lines, secrets
# masked). Discord takes about 4000 characters per message: the details share 2400 of them, and
# past 4 units the rest are only named.
mapfile -t failed < <(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}')
if (( ${#failed[@]} > 0 )); then
  item="Failed services: ${failed[*]}"
  if command -v vps-unit-log >/dev/null; then
    per=$(( 2400 / (${#failed[@]} < 4 ? ${#failed[@]} : 4) ))
    for u in "${failed[@]:0:4}"; do item+=$'\n'"$(vps-unit-log "$u" "$per")"; done
    (( ${#failed[@]} <= 4 )) || item+=$'\n'"(details of the others: \`journalctl -u <name> -n 30\`)"
    item+=$'\n'"After fixing: \`systemctl reset-failed\` clears the list."
  fi
  errors+=("$item")
fi

# Everything else the audit checks (certificate expiry, firewall, SSH, VPN...): warnings.
while IFS= read -r line; do warnings+=("Audit: $line"); done < <(
  bash "$SKILL_DIR/scripts/90-audit.sh" 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | sed -n 's/^\[FAIL\] //p' |
  grep -vE '^(OpenBao running|OpenBao unsealed|Backup less than)' )   # already reported as errors above

join() { local IFS=$'\n'; printf -- '- %s\n' "$@"; }
(( ${#errors[@]} == 0 ))   || vps-notify error   "$(join "${errors[@]}")"
(( ${#warnings[@]} == 0 )) || vps-notify warning "$(join "${warnings[@]}")"
if (( ${#errors[@]} + ${#warnings[@]} == 0 )); then
  echo "All checks passed."; vps-notify info "Daily check: all good." || true
fi
