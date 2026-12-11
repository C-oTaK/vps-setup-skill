#!/usr/bin/env bash
# Your own OpenBao admin login (userpass), then the initial root token is revoked.
#   - Login name: OPENBAO_ADMIN_USER (default: ADMIN_USER, else "admin"). Its password is typed
#     twice at a hidden prompt here; save it in your password manager. It is never shown or stored
#     on the server (OpenBao keeps only a hash).
#   - Policy "admin": everything, like root, but a normal login whose tokens expire (8 h, 24 h max).
#   - The login is tested first; only then is every root token revoked. A new root token can still
#     be made with 3 of the 5 recovery (or unseal) keys: bao operator generate-root.
#   - --keep-root: create the login but keep the root token. --new-password: change the password.
# From your computer, over the VPN: bao login -method=userpass username=<name>
source "$(dirname "$0")/lib.sh"; require_root; load_config
KEEP_ROOT=no; NEW_PW=no
for a in "$@"; do
  case "$a" in --keep-root) KEEP_ROOT=yes ;; --new-password) NEW_PW=yes ;;
    *) die "Unknown argument: $a (--keep-root, --new-password)." ;; esac
done
NAME="${OPENBAO_ADMIN_USER:-${ADMIN_USER:-admin}}"
[[ "$NAME" =~ ^[a-z][a-z0-9._-]{0,63}$ ]] || die "OPENBAO_ADMIN_USER must be lowercase letters, digits, '.', '_' or '-'."
[[ "$(bao_sealed)" == false ]] || die "OpenBao is sealed: unseal it first (bao-unseal)."

# Admin token: the 2-hour setup token from 71-openbao-init.sh, else the root token typed here.
# A server where this was already done by hand has neither: an empty answer skips the step.
if [[ -s "$OB_SETUP_TOKEN" ]] && BAO_TOKEN="$(<"$OB_SETUP_TOKEN")" ob - token lookup </dev/null >/dev/null 2>&1; then
  BAO_TOKEN="$(<"$OB_SETUP_TOKEN")"
else
  info "No setup token (it lasts 2 h after 71-openbao-init.sh)."
  read -rsp "OpenBao root token (hidden; just Enter if you already have your own admin login and revoked root): " BAO_TOKEN </dev/tty
  echo >/dev/tty
  if [[ -z "$BAO_TOKEN" ]]; then ok "Skipped: your own OpenBao admin login already exists."; exit 0; fi
fi
export BAO_TOKEN
ob - token lookup </dev/null >/dev/null 2>&1 || die "That OpenBao token does not work."

# --- userpass + admin policy -------------------------------------------------------------------------
ob - auth list -format=json </dev/null | jq -e '."userpass/"' >/dev/null \
  || ob - auth enable userpass </dev/null >/dev/null
ob - policy write admin - >/dev/null <<'HCL'
# Full access for the person who runs this server (a normal login instead of the root token).
path "*" { capabilities = ["create", "read", "update", "patch", "delete", "list", "sudo"] }
HCL
exists=no; ob - read "auth/userpass/users/$NAME" </dev/null >/dev/null 2>&1 && exists=yes

ask_password() {
  local p1 p2
  while :; do
    read -rsp "New OpenBao password for '$NAME' (hidden, 16+ characters): " p1 </dev/tty; echo >/dev/tty
    read -rsp "Same password again (hidden): " p2 </dev/tty; echo >/dev/tty
    if [[ "$p1" != "$p2" ]]; then warn "The two entries differ. Again."
    elif (( ${#p1} < 16 )); then warn "Too short: use 16 characters or more (a password manager can generate one)."
    else break; fi
  done
  PW="$p1"; unset p1 p2
}
PW=""
if [[ $exists == no || $NEW_PW == yes ]]; then
  if [[ $NEW_PW == no ]] && PW="$(collected openbao_admin_password)"; then :   # from 12-collect.sh
  else ask_password; fi
  # The password goes to OpenBao on stdin ("password=-"), never on a command line.
  printf '%s' "$PW" | ob - write "auth/userpass/users/$NAME" password=- token_policies=admin \
    token_ttl=8h token_max_ttl=24h >/dev/null || die "Could not create the OpenBao login $NAME."
  ok "OpenBao login '$NAME' created with the admin policy. Save the password in your password manager."
else
  info "OpenBao login '$NAME' already exists (--new-password to change it)."
  ob - write "auth/userpass/users/$NAME" token_policies=admin token_ttl=8h token_max_ttl=24h </dev/null >/dev/null
  read -rsp "Its password, to test the login before revoking root (hidden): " PW </dev/tty; echo >/dev/tty
fi

# --- test the login --------------------------------------------------------------------------------
T="$(printf '%s' "$PW" | ob - write -field=token "auth/userpass/login/$NAME" password=-)" \
  || die "The login '$NAME' does not work with that password. Nothing revoked. Run again with --new-password."
unset PW; collect_forget openbao_admin_password
as_admin() { ( BAO_TOKEN="$T"; ob - "$@" ); }
as_admin token lookup -format=json </dev/null | jq -e '.data.policies | index("admin")' >/dev/null \
  || die "The new login has no admin policy. Nothing revoked."
as_admin policy list </dev/null >/dev/null && as_admin list auth/token/accessors </dev/null >/dev/null \
  || die "The new login cannot manage OpenBao. Nothing revoked."
ok "Login '$NAME' works and has full rights."

# --- revoke root tokens -----------------------------------------------------------------------------
if [[ $KEEP_ROOT == yes ]]; then
  warn "Root token kept (--keep-root). Revoke it later: run this step again without --keep-root."
else
  n=0
  while read -r acc; do
    [[ -n "$acc" ]] || continue
    pol="$(as_admin write -format=json auth/token/lookup-accessor accessor="$acc" </dev/null 2>/dev/null \
      | jq -r '.data.policies // [] | join(",")')" || continue
    if [[ ",$pol," == *",root,"* ]]; then
      as_admin write auth/token/revoke-accessor accessor="$acc" </dev/null >/dev/null && n=$((n+1))
    fi
  done < <(as_admin list -format=json auth/token/accessors </dev/null | jq -r '.[]')
  # The 2-hour setup token was made by root and dies with it.
  rm -f "$OB_SETUP_TOKEN"; BAO_TOKEN=""
  ok "Revoked $n root token(s). From now on use the login '$NAME'."
  info "Lost access one day? Make a new root token with 3 of the 5 keys: bao operator generate-root"
  if bws_enabled && bws_token_file >/dev/null 2>&1 && ( bws_login ); then
    bws_delete "$(bws_key openbao-root-token)" || warn "Could not delete the old root token from Bitwarden SM (it no longer works)."
  fi
fi
# Revoke this test login's token too: it was only for the checks above.
as_admin token revoke -self </dev/null >/dev/null 2>&1 || true
unset T
