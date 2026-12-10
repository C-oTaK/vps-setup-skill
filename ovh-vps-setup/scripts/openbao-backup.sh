#!/usr/bin/env bash
# Daily OpenBao raft snapshot -> local dir (+ optional rclone crypt remote). Installed by 80-backup.sh.
set -Eeuo pipefail
source /etc/openbao-backup/backup.env
TOKEN="$(cat /etc/openbao-backup/token)"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
NAME="openbao-$STAMP.snap"
bx() { docker exec -e BAO_TOKEN="$TOKEN" -e BAO_ADDR=http://127.0.0.1:8200 openbao bao "$@"; }

if docker exec openbao bao status -format=json | jq -e '.sealed' >/dev/null; then
  echo "OpenBao is sealed, skipping backup" >&2; exit 1
fi
bx token renew >/dev/null
bx operator raft snapshot save "/openbao/backup/$NAME"
[[ -s "$BACKUP_DIR/$NAME" ]] || { echo "snapshot empty" >&2; exit 1; }
( cd "$BACKUP_DIR" && sha256sum "$NAME" > "$NAME.sha256" )
# Config travels with the snapshot.
tar -C /opt/openbao -czf "$BACKUP_DIR/openbao-config-$STAMP.tgz" compose.yaml config
find "$BACKUP_DIR" -type f -mtime +"$BACKUP_LOCAL_DAYS" -delete

if [[ -n "${BACKUP_RCLONE_REMOTE:-}" ]] && rclone listremotes --config /etc/openbao-backup/rclone.conf | grep -q "^${BACKUP_RCLONE_REMOTE%%:*}:"; then
  R="rclone --config /etc/openbao-backup/rclone.conf"
  $R copy "$BACKUP_DIR" "$BACKUP_RCLONE_REMOTE" --max-age 2d
  $R delete "$BACKUP_RCLONE_REMOTE" --min-age "${BACKUP_REMOTE_DAYS}d"
fi
echo "Backup OK: $NAME ($(du -h "$BACKUP_DIR/$NAME" | cut -f1))"
