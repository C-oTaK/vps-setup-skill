#!/usr/bin/env bash
# Daily OpenBao raft snapshot -> local dir (+ optional rclone crypt remote). Installed by 80-backup.sh.
set -Eeuo pipefail
source /etc/openbao-backup/backup.env
export BAO_TOKEN="" BAO_ADDR=http://127.0.0.1:8200
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
NAME="openbao-$STAMP.snap"
bx() { docker exec -i -e BAO_TOKEN -e BAO_ADDR openbao bao "$@"; }
RCONF=""
# On exit: shred the RAM copy of rclone.conf, revoke this run's token.
trap '[[ -z "$RCONF" ]] || shred -u "$RCONF" 2>/dev/null || true; [[ -z "$BAO_TOKEN" ]] || bx token revoke -self </dev/null >/dev/null 2>&1 || true' EXIT

# Prints "true" or "false". `bao status` exits 2 when sealed but still prints JSON, so its exit
# code is ignored and the JSON is checked instead; anything else (container down) is an error.
bao_sealed() {
  local out s
  out="$(docker exec openbao bao status -format=json 2>/dev/null || true)"
  s="$(jq -r '.sealed | if type == "boolean" then tostring else empty end' <<<"$out" 2>/dev/null || true)"
  [[ -n "$s" ]] || { echo "Cannot read OpenBao status (is the openbao container running?)" >&2; return 2; }
  echo "$s"
}

SEALED="$(bao_sealed)"   # exits here (set -e) if the status cannot be read
if [[ "$SEALED" == true ]]; then
  echo "OpenBao is sealed, skipping backup" >&2; exit 1
fi
# A 1-hour token of the backup job (vps-job-token): reads/writes only vps-setup-skill/config/backup
# and takes raft snapshots. Passed to docker by name, never on a command line.
BAO_TOKEN="$(vps-job-token backup)"
bx operator raft snapshot save "/openbao/backup/$NAME"
[[ -s "$BACKUP_DIR/$NAME" ]] || { echo "snapshot empty" >&2; exit 1; }
( cd "$BACKUP_DIR" && sha256sum "$NAME" > "$NAME.sha256" )
# Config travels with the snapshot.
tar -C /opt/openbao -czf "$BACKUP_DIR/openbao-config-$STAMP.tgz" compose.yaml config
find "$BACKUP_DIR" -type f -mtime +"$BACKUP_LOCAL_DAYS" -delete

# Offsite copy: rclone.conf (Drive token + crypt passwords) comes from OpenBao into RAM for this
# run only. rclone may refresh the Drive token in it; the new version is written back.
if [[ -n "${BACKUP_RCLONE_REMOTE:-}" ]]; then
  ORIG="$(bx kv get -mount=vps-setup-skill -field=rclone_conf config/backup 2>/dev/null || true)"
  if [[ -z "$ORIG" ]]; then
    echo "Offsite copy skipped: no rclone config in OpenBao yet (see SKILL.md, Google Drive backup)." >&2
  else
    install -d -m 700 /run/vps-setup
    RCONF="$(mktemp /run/vps-setup/rclone.XXXXXX)"
    printf '%s\n' "$ORIG" > "$RCONF"
    R=(rclone --config "$RCONF")
    "${R[@]}" copy "$BACKUP_DIR" "$BACKUP_RCLONE_REMOTE" --max-age 2d
    "${R[@]}" delete "$BACKUP_RCLONE_REMOTE" --min-age "${BACKUP_REMOTE_DAYS}d"
    if [[ "$(cat "$RCONF")" != "$ORIG" ]]; then
      jq -Rs '{rclone_conf: .}' < "$RCONF" | bx kv put -mount=vps-setup-skill config/backup - >/dev/null
    fi
  fi
fi
MSG="Backup OK: $NAME ($(du -h "$BACKUP_DIR/$NAME" | cut -f1))${RCONF:+, copied to $BACKUP_RCLONE_REMOTE}"
echo "$MSG"
command -v vps-notify >/dev/null 2>&1 && vps-notify info "$MSG" >/dev/null 2>&1 || true
