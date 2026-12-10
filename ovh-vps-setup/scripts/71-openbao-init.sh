#!/usr/bin/env bash
# One-time init. Manual seal: 5 unseal keys (3 needed). Auto-unseal: 5 RECOVERY keys (3 needed,
# for sensitive operations like generating a new root token). Shown ONCE, never written to disk.
# Then enable KV v2, an audit log, and a minimal snapshot-only token for backups.
source "$(dirname "$0")/lib.sh"; require_root; load_config

if docker exec openbao bao status -format=json | jq -e '.initialized' >/dev/null; then
  info "Already initialized."
else
  warn "The next output contains your 5 keys and the root token."
  warn "Copy them into your password manager NOW. They are not saved anywhere on this server."
  read -rp "Ready? Type 'yes': " a; [[ "$a" == yes ]] || die "Aborted."
  if grep -q 'seal "static"' /opt/openbao/config/openbao.hcl; then
    docker exec openbao bao operator init -recovery-shares=5 -recovery-threshold=3
  else
    docker exec openbao bao operator init -key-shares=5 -key-threshold=3
  fi
  read -rp "Saved all 5 keys and the root token? Type 'saved': " a; [[ "$a" == saved ]] || warn "Scroll up and save them!"
  clear
fi

sleep 3   # auto-unseal happens on its own right after init
while [[ "$(bao_sealed)" == true ]]; do
  read -rsp "Unseal key (input hidden): " k; echo
  docker exec openbao bao operator unseal "$k" >/dev/null || warn "Rejected key"
done
[[ "$(bao_sealed)" == false ]] || die "OpenBao is not unsealed."
ok "Unsealed"

read -rsp "Root token (input hidden): " BAO_TOKEN; echo; export BAO_TOKEN
bao secrets list -format=json | jq -e '."secret/"' >/dev/null || bao secrets enable -path=secret kv-v2
bao audit list -format=json | jq -e '."file/"' >/dev/null || bao audit enable file file_path=/openbao/logs/audit.log

bao policy write backup - <<'HCL'
path "sys/storage/raft/snapshot" { capabilities = ["read"] }
path "auth/token/renew-self"     { capabilities = ["update"] }
HCL
install -d -m 700 /etc/openbao-backup
if [[ ! -s /etc/openbao-backup/token ]]; then
  bao token create -policy=backup -period=768h -orphan -display-name=backup -field=token \
    > /etc/openbao-backup/token
  chmod 600 /etc/openbao-backup/token
fi
ok "KV v2 at secret/, file audit log on, backup token stored in /etc/openbao-backup/token."
warn "Next: create your own admin login (userpass or similar), then revoke the root token: bao token revoke -self"
