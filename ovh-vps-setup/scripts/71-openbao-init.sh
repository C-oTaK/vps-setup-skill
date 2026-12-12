#!/usr/bin/env bash
# One-time init. Manual seal: 5 unseal keys (3 needed). Auto-unseal: 5 RECOVERY keys (3 needed,
# for sensitive operations like generating a new root token). Shown ONCE, never written to disk.
# Then enable KV v2, an audit log, and the job logins (vps-job-token.sh). Re-running it on a set-up
# server asks for your admin login and moves old 32-day job tokens to job logins.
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

# Re-run on a set-up server: your admin login (or the 2-hour setup token), not the root token.
[[ -n "$BAO_TOKEN" ]] || ob_admin
export BAO_TOKEN
bao secrets list -format=json | jq -e '."secret/"' >/dev/null || bao secrets enable -path=secret kv-v2
# The audit device is declared in openbao.hcl (OpenBao >= 2.4 refuses to create one through the API).
# OpenBao applies it on unseal; a SIGHUP picks it up if the config was updated while OpenBao ran.
# audit_on: 0 = file/ is on, 1 = no such device; any other error from bao stops the script.
audit_on() {
  local out
  out="$(bao audit list -format=json 2>&1)" || true   # exits non-zero when no device is enabled
  jq -e '."file/"' <<<"$out" >/dev/null 2>&1 && return 0
  jq -e 'type == "object"' <<<"$out" >/dev/null 2>&1 && return 1
  grep -qi "no audit devices" <<<"$out" && return 1
  die "bao audit list failed: $out"
}
if ! audit_on; then
  docker kill -s HUP openbao >/dev/null
  for _ in {1..15}; do   # the reload is asynchronous: give it up to 30 s
    sleep 2; audit_on && break
  done
  audit_on \
    || die "Audit log not on: check the audit \"file\" block in /opt/openbao/config/openbao.hcl (rerun 70-openbao.sh) and: docker logs openbao"
fi

# --- Server settings and job tokens (vps-setup-skill/config/...) -----------------------------------
install -d -m 700 /etc/vps-setup
write_file /etc/vps-setup/skill.env 0600 <<CONF || (( $? == 1 ))
SKILL_DIR="$SKILL_DIR"
CONF
install -m 0750 "$SKILL_DIR/scripts/vps-config.sh" /usr/local/sbin/vps-config
# Job logins (AppRole, 1-hour tokens, single-use secret_id; see vps-job-token.sh).
# Backup job: raft snapshots + its own config/backup (write too, to keep rclone's refreshed Drive token).
ob_job_token backup
rm -f /etc/openbao-backup/token   # from earlier versions of this skill
# Earlier versions gave each job a 32-day token in /etc/vps-setup/tokens: move every job to a login
# (the old token is revoked), and point the certbot hook at the new login.
for t in /etc/vps-setup/tokens/*; do
  [[ -e "$t" ]] && ob_job_token "$(basename "$t")"
done
rmdir /etc/vps-setup/tokens 2>/dev/null || true
[[ ! -e /etc/letsencrypt/renewal-hooks/pre/10-ovh-ini ]] || certbot_ovh_hooks
[[ ! -f "$SKILL_DIR/config.env" ]] || config_import "$SKILL_DIR/config.env"

# Bitwarden token for unattended jobs (BWS_KEEP_TOKEN=yes): kept in OpenBao, not in a file.
if bws_enabled && [[ "${BWS_KEEP_TOKEN:-no}" == yes ]] && bws_token_file >/dev/null; then
  jq -Rs '{access_token: .}' < "$(bws_token_file)" | ob_put bitwarden
  ob_job_token bitwarden
  rm -f "$BWS_KEPT_TOKEN"
  ok "Bitwarden SM token stored in OpenBao (config/bitwarden)."
fi

# Short-lived admin token (2 h, RAM only) so the next setup steps do not ask again.
install -d -m 700 "$OB_RUN"
( umask 077; bao token create -ttl=2h -display-name=setup -field=token > "$OB_SETUP_TOKEN" )

ok "KV v2 at secret/ for projects, $OB_MOUNT/ for this server's own settings, audit log on."
warn "Next: create your own admin login (userpass or similar), then revoke the root token: bao token revoke -self"
