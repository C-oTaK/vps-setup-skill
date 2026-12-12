#!/usr/bin/env bash
# OpenBao in Docker: raft storage, bound to 127.0.0.1:8200 + the internal "secrets" network.
# Lives in /opt/openbao, owned by root.
source "$(dirname "$0")/lib.sh"; require_root; load_config

D=/opt/openbao
IMG="openbao/openbao:$OPENBAO_VERSION"
docker pull -q "$IMG" >/dev/null
# The image runs as its own "openbao" user; read its uid/gid instead of guessing.
OB_UID=$(docker run --rm --entrypoint id "$IMG" -u openbao)
OB_GID=$(docker run --rm --entrypoint id "$IMG" -g openbao)
install -d -m 750 "$D"
install -d -m 750 -o "$OB_UID" -g "$OB_GID" "$D/config"
install -d -m 700 -o "$OB_UID" -g "$OB_GID" "$D/data" "$D/logs" "$D/seal" "$BACKUP_DIR"

# --- Seal mode -------------------------------------------------------------------------
# Auto-unseal uses OpenBao's "static" seal: a 32-byte key file on this server. OpenBao unlocks
# itself at boot. Trade-off: root on this box (or a copy of /opt/openbao) = all secrets.
# The key is NEVER generated twice and is not part of the backup tarball.
HCL="$(cat "$TEMPLATES/openbao/openbao.hcl")"
if [[ "${OPENBAO_AUTO_UNSEAL:-no}" == yes ]]; then
  KEY=$(ls "$D/seal"/unseal-*.key 2>/dev/null | head -1 || true)
  if [[ -z "$KEY" ]]; then
    [[ -e "$D/data/raft/raft.db" ]] && die "OpenBao already initialized with manual unseal. Switching needs a seal migration (see OpenBao docs), not this script."
    KID="$(date -u +%Y%m%d)-1"; KEY="$D/seal/unseal-$KID.key"
    openssl rand -out "$KEY" 32
    chown "$OB_UID:$OB_GID" "$KEY"; chmod 400 "$KEY"
    if bws_enabled && ( bws_login ) && base64 -w0 "$KEY" | bws_put "$(bws_key openbao-seal-key)" \
         "OpenBao static seal key $KID (base64). Needed to restore any backup."; then
      :   # stored; the key is created only once, so a failure falls through to showing it
    else
      warn "New auto-unseal key created. Save this base64 value in your password manager NOW."
      warn "Without it, no backup can ever be restored:"
      base64 -w0 "$KEY"; echo
      read -rp "Saved? Type 'saved': " a; [[ "$a" == saved ]] || warn "Copy it later with: sudo base64 -w0 $KEY"
    fi
  fi
  KID="$(basename "$KEY" .key)"; KID="${KID#unseal-}"
  HCL+=$'

seal "static" {
  current_key_id = "'"$KID"$'"
  current_key    = "file:///openbao/seal/unseal-'"$KID"$'.key"
}
'
else
  ls "$D/seal"/unseal-*.key &>/dev/null && [[ -e "$D/data/raft/raft.db" ]] && \
    die "OpenBao uses auto-unseal; switching to manual needs a seal migration."
fi

sed "s/__VERSION__/$OPENBAO_VERSION/; s#__BACKUP_DIR__#$BACKUP_DIR#" \
  "$TEMPLATES/openbao/compose.yaml" | write_file "$D/compose.yaml" 0640 || (( $? == 1 ))
printf '%s\n' "$HCL" | write_file "$D/config/openbao.hcl" 0640 || (( $? == 1 ))
chown "$OB_UID:$OB_GID" "$D/config/openbao.hcl"

cd "$D" && docker compose pull -q && docker compose up -d
sleep 5
docker compose up -d --force-recreate >/dev/null   # pick up config changes
sleep 3
docker exec openbao bao status || true   # exit 2 = sealed or not initialized yet

# Host-side 'bao' wrapper so you do not need the binary on the host.
write_file /usr/local/bin/bao 0755 <<'CONF' || (( $? == 1 ))
#!/bin/sh
exec docker exec -i -e BAO_TOKEN -e BAO_ADDR=http://127.0.0.1:8200 openbao bao "$@"
CONF
install -m 0755 "$SKILL_DIR/scripts/bao-unseal.sh" /usr/local/bin/bao-unseal

# The audit log (declared in openbao.hcl) grows with every request: rotate it weekly, keep
# 8 compressed weeks, or sooner past 100M (logrotate runs daily). SIGHUP makes OpenBao reopen the
# file; if it fails, logrotate exits non-zero so logrotate.service fails and the health check reports it.
# 'create' names no owner on purpose: the new file takes the old one's owner. logrotate only takes
# user/group names that exist on the host, and the container's openbao uid/gid usually do not.
write_file /etc/logrotate.d/openbao-audit 0644 <<CONF || (( $? == 1 ))
$D/logs/audit.log {
  weekly
  rotate 8
  maxsize 100M
  compress
  delaycompress
  missingok
  notifempty
  create 0600
  postrotate
    if docker inspect -f '{{.State.Running}}' openbao 2>/dev/null | grep -q true; then
      docker kill -s HUP openbao >/dev/null 2>&1 || { logger -p user.err -t openbao-audit "SIGHUP failed: OpenBao still writes to the rotated audit log"; exit 1; }
    fi
  endscript
}
CONF
ok "OpenBao running. Next: sudo ./scripts/71-openbao-init.sh (one time, interactive)."
