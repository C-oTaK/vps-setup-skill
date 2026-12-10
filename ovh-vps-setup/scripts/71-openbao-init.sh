#!/usr/bin/env bash
# One-time init. Manual seal: 5 unseal keys (3 needed). Auto-unseal: 5 RECOVERY keys (3 needed,
# for sensitive operations like generating a new root token). Shown ONCE, never written to disk.
# Then enable KV v2, an audit log, and a minimal snapshot-only token for backups.
source "$(dirname "$0")/lib.sh"; require_root; load_config

AUTO=no; grep -q 'seal "static"' /opt/openbao/config/openbao.hcl && AUTO=yes
if [[ $AUTO == yes ]]; then INIT_ARGS=(-recovery-shares=5 -recovery-threshold=3)
else INIT_ARGS=(-key-shares=5 -key-threshold=3); fi
BAO_TOKEN=""; UNSEAL_KEYS=()

INITIALIZED="$(bao_status_field initialized)"   # stops here if OpenBao cannot be reached
if [[ "$INITIALIZED" == true ]]; then
  info "Already initialized."
elif bws_enabled; then
  # Keys and root token go straight from OpenBao to Bitwarden SM; nothing is shown or written.
  bws_login
  INIT="$(docker exec openbao bao operator init -format=json "${INIT_ARGS[@]}")"
  if [[ $AUTO == yes ]]; then KEYS_FIELD=recovery_keys_b64; KIND="recovery keys"
  else KEYS_FIELD=unseal_keys_b64; KIND="unseal keys"; fi
  store_init() {
    jq -r ".${KEYS_FIELD}[]" <<<"$INIT" | bws_put "$(bws_key "openbao-${KIND// /-}")" \
      "OpenBao $KIND, one per line (3 of 5 needed)." || return 1
    jq -r '.root_token' <<<"$INIT" | bws_put "$(bws_key openbao-root-token)" \
      "OpenBao initial root token. Revoke it once you have a personal admin login." || return 1
  }
  if ! store_init; then
    # The keys exist only in memory now: losing them would lose the vault. Show them once.
    warn "Could not store the keys in Bitwarden SM. Save these in your password manager NOW:"
    jq . <<<"$INIT"
    read -rp "Saved all 5 keys and the root token? Type 'saved': " a; [[ "$a" == saved ]] || warn "Scroll up and save them!"
  fi
  BAO_TOKEN="$(jq -r '.root_token' <<<"$INIT")"
  [[ $AUTO == yes ]] || mapfile -t UNSEAL_KEYS < <(jq -r '.unseal_keys_b64[0:3][]' <<<"$INIT")
  unset INIT
else
  warn "The next output contains your 5 keys and the root token."
  warn "Copy them into your password manager NOW. They are not saved anywhere on this server."
  read -rp "Ready? Type 'yes': " a; [[ "$a" == yes ]] || die "Aborted."
  docker exec openbao bao operator init "${INIT_ARGS[@]}"
  read -rp "Saved all 5 keys and the root token? Type 'saved': " a; [[ "$a" == saved ]] || warn "Scroll up and save them!"
  clear
fi

sleep 3   # auto-unseal happens on its own right after init
for k in "${UNSEAL_KEYS[@]}"; do   # only filled right after a Bitwarden-backed manual init
  [[ "$(bao_sealed)" == true ]] || break
  docker exec openbao bao operator unseal "$k" >/dev/null
done
unset UNSEAL_KEYS k
while [[ "$(bao_sealed)" == true ]]; do
  read -rsp "Unseal key (input hidden): " k; echo
  docker exec openbao bao operator unseal "$k" >/dev/null || warn "Rejected key"
done
[[ "$(bao_sealed)" == false ]] || die "OpenBao is not unsealed."
ok "Unsealed"

[[ -n "$BAO_TOKEN" ]] || { read -rsp "Root token (input hidden): " BAO_TOKEN; echo; }
export BAO_TOKEN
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
