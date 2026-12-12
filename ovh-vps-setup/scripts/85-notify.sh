#!/usr/bin/env bash
# Optional: Discord alerts. Skipped when NOTIFY_ENABLED is not "yes".
#   - the webhook lives in OpenBao (vps-setup-skill/config/alerts): imported from config.env by
#     71-openbao-init.sh, or asked here at a hidden prompt; saved to Bitwarden SM when enabled
#   - vps-notify reads it at each alert with a 1-hour token of the read-only "alerts" job
#   - NOTIFY_FALLBACK=yes keeps root-only copies of both webhooks, used only while OpenBao is down,
#     sealed or unreachable
#   - daily health check (errors + warnings, failed services with why they failed) and an error as
#     soon as the backup, VPN maintenance, certificate renewal or log rotation job fails
#   - every 5 minutes, unusual access in the OpenBao audit log (vps-audit-watch.sh)
source "$(dirname "$0")/lib.sh"; require_root; load_config
[[ "${NOTIFY_ENABLED:-no}" == yes ]] || { info "NOTIFY_ENABLED is not yes: skipping."; exit 0; }
[[ "$(bao_sealed)" == false ]] || die "OpenBao must be running and unsealed (run 70/71 first)."
[[ "${AUDIT_QUIET_HOURS:-00-07}" =~ ^([01][0-9]|2[0-3])-([01][0-9]|2[0-3])$ ]] \
  || die "AUDIT_QUIET_HOURS must look like 00-07 (from hour - to hour, local time)."
D=/etc/vps-notify
install -d -m 700 "$D"
valid() { [[ "$1" =~ ^https://(discord|discordapp)\.com/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$ ]]; }

# --- Webhook in OpenBao --------------------------------------------------------------------------------
ob_job_token alerts
# Errors/warnings webhook (required) and successes webhook (optional, another channel).
URL="${DISCORD_WEBHOOK_URL:-}"; INFO="${DISCORD_INFO_WEBHOOK_URL:-}"   # set only while config.env holds them
[[ -n "$URL" ]] || URL="$(collected discord_webhook || true)"          # from 12-collect.sh
[[ -n "$INFO" ]] || INFO="$(collected discord_info_webhook || true)"
[[ -n "$URL" ]] || URL="$(ob_get alerts webhook_url 2>/dev/null || true)"
[[ -n "$INFO" ]] || INFO="$(ob_get alerts info_webhook_url 2>/dev/null || true)"
if [[ -z "$URL" ]]; then read -rsp "Discord webhook URL for errors and warnings (hidden): " URL; echo; fi
valid "$URL" || die "That is not a Discord webhook URL (https://discord.com/api/webhooks/<id>/<token>)."
[[ -z "$INFO" ]] || valid "$INFO" || die "DISCORD_INFO_WEBHOOK_URL is not a Discord webhook URL."
[[ "$URL" != "$INFO" ]] || warn "Both webhooks are the same: successes and alerts will share a channel."
WANT="$(jq -cn --arg u "$URL" --arg i "$INFO" '{webhook_url: $u} + (if $i != "" then {info_webhook_url: $i} else {} end)')"
HAVE="$(ob "$(ob_job alerts)" kv get -mount="$OB_MOUNT" -format=json config/alerts 2>/dev/null | jq -c '.data.data' 2>/dev/null || true)"
[[ "$HAVE" == "$WANT" ]] || ob_put alerts <<<"$WANT"
[[ "$(ob_get alerts webhook_url)" == "$URL" ]] || die "Webhook read back from OpenBao differs."
collect_forget discord_webhook discord_info_webhook
if bws_enabled; then
  ( bws_login ) && printf '%s' "$URL" | bws_put "$(bws_key discord-webhook)" "Discord webhook for server errors and warnings" \
    || warn "Webhook not saved to Bitwarden SM."
  [[ -z "$INFO" ]] || { ( bws_login ) && printf '%s' "$INFO" | bws_put "$(bws_key discord-info-webhook)" "Discord webhook for server successes" \
    || warn "Success webhook not saved to Bitwarden SM."; }
fi
[[ -n "$INFO" ]] || info "No DISCORD_INFO_WEBHOOK_URL: success messages (backups, renewals) are not sent."
if [[ "${NOTIFY_FALLBACK:-yes}" == yes ]]; then
  ( umask 077; printf '%s\n' "$URL" > "$D/webhook" )
  if [[ -n "$INFO" ]]; then ( umask 077; printf '%s\n' "$INFO" > "$D/info-webhook" ); else rm -f "$D/info-webhook"; fi
else
  rm -f "$D/webhook" "$D/info-webhook"
fi
unset URL INFO WANT HAVE
ok "Webhook in OpenBao ($OB_MOUNT/config/alerts)."

write_file "$D/notify.env" 0600 <<CONF || (( $? == 1 ))
NOTIFY_LEVEL="${NOTIFY_LEVEL:-info}"
NOTIFY_NAME="${SERVER_HOSTNAME:-$(hostname)}"
SKILL_DIR="$SKILL_DIR"
BACKUP_DIR="$BACKUP_DIR"
AUDIT_QUIET_HOURS="${AUDIT_QUIET_HOURS:-00-07}"
CONF
install -m 0750 "$SKILL_DIR/scripts/vps-notify.sh" /usr/local/sbin/vps-notify
install -m 0750 "$SKILL_DIR/scripts/vps-health.sh" /usr/local/sbin/vps-health
install -m 0750 "$SKILL_DIR/scripts/vps-unit-log.sh" /usr/local/sbin/vps-unit-log
install -m 0750 "$SKILL_DIR/scripts/vps-audit-watch.sh" /usr/local/sbin/vps-audit-watch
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

# --- OpenBao audit log watch, every 5 minutes (vps-audit-watch.sh) ----------------------------------
write_file /etc/systemd/system/vps-audit-watch.service 0644 <<'CONF' || (( $? == 1 ))
[Unit]
Description=Discord alert on unusual access in the OpenBao audit log
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vps-audit-watch
CONF
write_file /etc/systemd/system/vps-audit-watch.timer 0644 <<'CONF' || (( $? == 1 ))
[Unit]
Description=Check the OpenBao audit log every 5 minutes
[Timer]
OnCalendar=*:0/5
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
for unit in openbao-backup vpn-maintain certbot logrotate vps-audit-watch; do
  write_file "/etc/systemd/system/$unit.service.d/notify.conf" 0644 <<'CONF' || (( $? == 1 ))
[Unit]
OnFailure=vps-notify-failure@%N.service
CONF
done
systemctl daemon-reload
systemctl enable --now vps-health.timer vps-audit-watch.timer
vps-audit-watch || warn "vps-audit-watch could not read the audit log yet."   # first run: marks where to start

vps-notify warning "Test: alerts are on for ${SERVER_HOSTNAME:-this server} (errors and warnings land here)." \
  && ok "Test alert sent to Discord." || die "Could not reach Discord: check the webhook."
vps-notify info "Test: success messages for ${SERVER_HOSTNAME:-this server} land here. Daily check at ${NOTIFY_TIME:-08:00}." \
  || warn "Could not send to the success webhook: check DISCORD_INFO_WEBHOOK_URL."
