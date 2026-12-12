#!/usr/bin/env bash
# Checks that the offsite backup can be read and is intact, without touching OpenBao's data.
# Installed as /usr/local/sbin/vps-backup-verify by 80-backup.sh. Run as root: vps-backup-verify
#   1. fetches rclone.conf from OpenBao into RAM (with a 1-hour token of the backup job)
#   2. lists the remote (readable names = the crypt passwords work)
#   3. downloads the newest .snap and its .sha256 into a temp dir and checks the checksum
#   4. shreds the config and removes the temp dir, whatever happens
set -Eeuo pipefail
[[ $EUID -eq 0 ]] || { echo "Run as root (sudo vps-backup-verify)." >&2; exit 1; }
source /etc/openbao-backup/backup.env
[[ -n "${BACKUP_RCLONE_REMOTE:-}" ]] || { echo "BACKUP_RCLONE_REMOTE is empty: there is no offsite copy to check." >&2; exit 1; }

install -d -m 700 /run/vps-setup
RCONF="$(mktemp /run/vps-setup/verify-rclone.XXXXXX)"
TMP="$(mktemp -d /run/vps-setup/verify.XXXXXX)"   # RAM (tmpfs), not disk: the snapshot is secret data
trap 'shred -u "$RCONF" 2>/dev/null || rm -f "$RCONF"; find "$TMP" -type f -exec shred -u {} + 2>/dev/null; rm -rf "$TMP"' EXIT

export BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN
BAO_TOKEN="$(vps-job-token backup)"   # 1-hour token of the backup job, revoked just below
docker exec -e BAO_TOKEN -e BAO_ADDR openbao bao kv get -mount=vps-setup-skill -field=rclone_conf config/backup > "$RCONF" || true
docker exec -e BAO_TOKEN -e BAO_ADDR openbao bao token revoke -self >/dev/null 2>&1 || true
unset BAO_TOKEN
[[ -s "$RCONF" ]] || { echo "No rclone config in OpenBao (config/backup)." >&2; exit 1; }

R=(rclone --config "$RCONF")
echo "== Files on $BACKUP_RCLONE_REMOTE (newest last) =="
"${R[@]}" lsl "$BACKUP_RCLONE_REMOTE" | sort -k2,3 | tail -6
SNAPS="$("${R[@]}" lsf "$BACKUP_RCLONE_REMOTE" --include '*.snap' | sort)"
[[ -n "$SNAPS" ]] || { echo "No .snap file on the remote." >&2; exit 1; }
SNAP="$(tail -1 <<<"$SNAPS")"
echo "== $(wc -l <<<"$SNAPS") snapshots on the remote, from ${SNAPS%%$'\n'*} (kept ${BACKUP_REMOTE_DAYS:-?} days) =="
echo "== Newest snapshot: $SNAP =="
"${R[@]}" copy "$BACKUP_RCLONE_REMOTE" "$TMP" --include "$SNAP" --include "$SNAP.sha256"
( cd "$TMP" && sha256sum -c "$SNAP.sha256" )
echo "Offsite backup OK: the crypt passwords work and $SNAP matches its checksum."
