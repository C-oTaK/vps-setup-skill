#!/usr/bin/env bash
# Optional: Discord alerts. Skipped when NOTIFY_ENABLED is not "yes".
#   - the webhook lives in OpenBao (vps-setup-skill/config/alerts): imported from config.env by
#     71-openbao-init.sh, or asked here at a hidden prompt; saved to Bitwarden SM when enabled
#   - vps-notify reads it with the read-only "alerts" job token at each alert
#   - NOTIFY_FALLBACK=yes keeps a root-only copy for alerts while OpenBao itself is down or sealed
#   - daily health check (errors + warnings) and an error as soon as the backup, VPN maintenance
#     or certificate renewal job fails
source "$(dirname "$0")/lib.sh"; require_root; load_config
[[ "${NOTIFY_ENABLED:-no}" == yes ]] || { info "NOTIFY_ENABLED is not yes: skipping."; exit 0; }
[[ "$(bao_sealed)" == false ]] || die "OpenBao must be running and unsealed (run 70/71 first)."
D=/etc/vps-notify
install -d -m 700 "$D"
valid() { [[ "$1" =~ ^https://(discord|discordapp)\.com/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$ ]]; }

# --- Webhook in OpenBao --------------------------------------------------------------------------------
ob_job_token alerts
URL="${DISCORD_WEBHOOK_URL:-}"          # only set while config.env still holds it
[[ -n "$URL" ]] || URL="$(ob_get alerts webhook_url 2>/dev/null || true)"
if [[ -z "$URL" ]]; then read -rsp "Discord webhook URL (hidden): " URL; echo; fi
valid "$URL" || die "That is not a Discord webhook URL (https://discord.com/api/webhooks/<id>/<token>)."
if [[ "$(ob_get alerts webhook_url 2>/dev/null || true)" != "$URL" ]]; then
  jq -n --arg u "$URL" '{webhook_url: $u}' | ob_put alerts
fi
[[ "$(ob_get alerts webhook_url)" == "$URL" ]] || die "Webhook read back from OpenBao differs."
if bws_enabled; then
  ( bws_login ) && printf '%s' "$URL" | bws_put "$(bws_key discord-webhook)" "Discord webhook for server alerts" \
    || warn "Webhook not saved to Bitwarden SM."
fi
if [[ "${NOTIFY_FALLBACK:-yes}" == yes ]]; then
  ( umask 077; printf '%s\n' "$URL" > "$D/webhook" )
else
  rm -f "$D/webhook"
fi
unset URL
ok "Webhook in OpenBao ($OB_MOUNT/config/alerts)."

write_file "$D/notify.env" 0600 <<CONF || (( $? == 1 ))
NOTIFY_LEVEL="${NOTIFY_LEVEL:-warning}"
NOTIFY_NAME="${SERVER_HOSTNAME:-$(hostname)}"
SKILL_DIR="$SKILL_DIR"
BACKUP_DIR="$BACKUP_DIR"
CONF
install -m 0750 "$SKILL_DIR/scripts/vps-notify.sh" /usr/local/sbin/vps-notify
install -m 0750 "$SKILL_DIR/scripts/vps-health.sh" /usr/local/sbin/vps-health
# --- Daily health check ------------------------------------------------------------------------------
write_file /etc/systemd/system/vps-health.service 0644 <<'CONF' || (( $? == 1 ))
[Unit]
Description=Daily server health check with Discord alerts
After=docker.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vps-health
CONF
write_file /etc/systemd/system/vps-health.timer 0644 <<CONF || (( $? == 1 ))
[Unit]
Description=Daily server health check
[Timer]
OnCalendar=*-*-* ${NOTIFY_TIME:-08:00}:00
Persistent=true
[Install]
WantedBy=timers.target
CONF

# --- Immediate error when a scheduled job fails ----------------------------------------------------
write_file /etc/systemd/system/vps-notify-failure@.service 0644 <<'CONF' || (( $? == 1 ))
[Unit]
Description=Discord alert for failed %i
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vps-notify failed %i
CONF
for unit in openbao-backup vpn-maintain certbot; do
  write_file "/etc/systemd/system/$unit.service.d/notify.conf" 0644 <<'CONF' || (( $? == 1 ))
[Unit]
OnFailure=vps-notify-failure@%N.service
CONF
done
systemctl daemon-reload
systemctl enable --now vps-health.timer

vps-notify info "Alerts are on for ${SERVER_HOSTNAME:-this server}. Daily check at ${NOTIFY_TIME:-08:00}, level: ${NOTIFY_LEVEL:-warning}." \
  && ok "Test message sent to Discord." || die "Could not reach Discord: check the webhook."
