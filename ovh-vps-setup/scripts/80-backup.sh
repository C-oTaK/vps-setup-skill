#!/usr/bin/env bash
# Install the backup job as a systemd timer (daily 03:15 + random delay).
source "$(dirname "$0")/lib.sh"; require_root; load_config
# Retention in whole days. Under 2, each run would upload again the files the previous run removed
# (the copy takes the last 2 days).
[[ "$BACKUP_LOCAL_DAYS" =~ ^[0-9]+$ ]] || die "BACKUP_LOCAL_DAYS must be a whole number of days (got '$BACKUP_LOCAL_DAYS')."
[[ -z "${BACKUP_RCLONE_REMOTE:-}" ]] || { [[ "${BACKUP_REMOTE_DAYS:-}" =~ ^[0-9]+$ ]] && (( BACKUP_REMOTE_DAYS >= 2 )); } \
  || die "BACKUP_REMOTE_DAYS must be a whole number of days, 2 or more (got '${BACKUP_REMOTE_DAYS:-}')."

install -d -m 700 /etc/openbao-backup
write_file /etc/openbao-backup/backup.env 0600 <<CONF || (( $? == 1 ))
BACKUP_DIR="$BACKUP_DIR"
BACKUP_LOCAL_DAYS="$BACKUP_LOCAL_DAYS"
BACKUP_RCLONE_REMOTE="$BACKUP_RCLONE_REMOTE"
BACKUP_REMOTE_DAYS="$BACKUP_REMOTE_DAYS"
CONF
install -m 0750 "$SKILL_DIR/scripts/openbao-backup.sh" /usr/local/sbin/openbao-backup
install -m 0750 "$SKILL_DIR/scripts/backup-verify.sh" /usr/local/sbin/vps-backup-verify   # offsite readability check

write_file /etc/systemd/system/openbao-backup.service 0644 <<'CONF' || (( $? == 1 ))
[Unit]
Description=OpenBao raft snapshot backup
After=docker.service
Requires=docker.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/openbao-backup
CONF
write_file /etc/systemd/system/openbao-backup.timer 0644 <<'CONF' || (( $? == 1 ))
[Unit]
Description=Daily OpenBao backup
[Timer]
OnCalendar=*-*-* 03:15:00
RandomizedDelaySec=15m
Persistent=true
[Install]
WantedBy=timers.target
CONF
systemctl daemon-reload
systemctl enable --now openbao-backup.timer
ok "Backup timer enabled: $(systemctl list-timers openbao-backup.timer --no-legend | awk '{print $1, $2}')"

# rclone.conf holds the Drive token and the crypt passwords (rclone-obscured, i.e. reversible).
# It is written in RAM by `rclone config`, imported here into OpenBao (config/backup), then shredded.
NEW_RCONF=/run/vps-setup/rclone.conf
[[ -s "$NEW_RCONF" || ! -s /etc/openbao-backup/rclone.conf ]] || NEW_RCONF=/etc/openbao-backup/rclone.conf  # earlier versions
if [[ -s "$NEW_RCONF" ]]; then
  # The backup writes to BACKUP_RCLONE_REMOTE (a crypt remote over the Drive one): both must exist.
  if [[ -n "${BACKUP_RCLONE_REMOTE:-}" ]]; then
    rname="${BACKUP_RCLONE_REMOTE%%:*}"
    grep -qxF "[$rname]" "$NEW_RCONF" || die "$NEW_RCONF has no remote [$rname] (BACKUP_RCLONE_REMOTE=$BACKUP_RCLONE_REMOTE). Add it with: rclone config --config $NEW_RCONF (SKILL.md section 4), then re-run 80-backup.sh. File kept."
    section="$(awk -v h="[$rname]" '$0 == h {on=1; next} /^\[/ {on=0} on' "$NEW_RCONF")"
    grep -qx 'type = crypt' <<<"$section" \
      || die "Remote [$rname] is not of type crypt: the snapshots would go to Drive unencrypted. File kept."
    under="$(sed -n 's/^remote = \([^:]*\):.*/\1/p' <<<"$section")"
    [[ -n "$under" ]] && grep -qxF "[$under]" "$NEW_RCONF" \
      || die "Crypt remote [$rname] wraps '${under:-?}', which is not in $NEW_RCONF (expected e.g. remote = gdrive:vps-backups and a [gdrive] remote). File kept."
  fi
  jq -Rs '{rclone_conf: .}' < "$NEW_RCONF" | ob_put backup
  [[ "$(ob_get backup rclone_conf)" == "$(<"$NEW_RCONF")" ]] || die "rclone config read back from OpenBao differs; file kept."
  if bws_enabled; then
    ( bws_login ) && bws_put "$(bws_key rclone-conf)" \
      "rclone.conf for the OpenBao offsite backup (Drive token + crypt passwords)." < "$NEW_RCONF" \
      || warn "rclone config not saved to Bitwarden SM."
  fi
  shred -u "$NEW_RCONF"
  ok "rclone config stored in OpenBao ($OB_MOUNT/config/backup); local file shredded."
elif [[ -n "${BACKUP_RCLONE_REMOTE:-}" ]] && ! ob_get backup rclone_conf >/dev/null 2>&1; then
  warn "Google Drive not configured yet. See SKILL.md 'Google Drive backup': run"
  warn "  sudo install -d -m 700 /run/vps-setup && sudo rclone config --config /run/vps-setup/rclone.conf"
  warn "then re-run 80-backup.sh to move it into OpenBao."
fi
rm -f /etc/openbao-backup/token
info "Test now: sudo systemctl start openbao-backup && journalctl -u openbao-backup -n 20"
