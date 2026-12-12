#!/usr/bin/env bash
# Last step: the clean-up that used to be done by hand, then the security audit.
#   - config.env: deleted once verified against OpenBao (vps-config forget-file).
#   - Bitwarden SM token: removed from RAM (bws-forget) unless BWS_KEEP_TOKEN=yes.
#   - The 2-hour setup token: revoked.
#   - OVH's 'ubuntu' account: deleted, but only once your own login (ADMIN_USER) is proven to work
#     over SSH and no 'ubuntu' session is still open.
#   - claude's GitHub key: checked against GitHub, shown again with where to add it if unknown.
#   - 90-audit.sh, and a reminder when a reboot is pending.
# Safe to run again: every part skips what is already done.
source "$(dirname "$0")/lib.sh"; require_root; load_config

# --- config.env -----------------------------------------------------------------------------------
if [[ -f "$SKILL_DIR/config.env" ]]; then
  if command -v vps-config >/dev/null && ob_has init; then
    vps-config forget-file || warn "config.env kept: see the message above, then run: vps-config forget-file"
  else
    warn "config.env kept: OpenBao has no copy of the settings yet (71-openbao-init.sh)."
  fi
fi

# --- Bitwarden SM token -----------------------------------------------------------------------------
if bws_enabled && [[ "${BWS_KEEP_TOKEN:-no}" != yes ]] && [[ -s "$BWS_RUN_TOKEN" ]]; then
  if command -v bws-forget >/dev/null; then bws-forget >/dev/null; else rm -f "$BWS_RUN_TOKEN"; fi
  ok "Bitwarden SM token removed from this server."
  warn "Revoke it in Bitwarden too: Machine accounts > your account > Access tokens."
fi

# --- setup token ----------------------------------------------------------------------------------
if setup_token_fresh; then
  ob "$OB_SETUP_TOKEN" token revoke -self >/dev/null 2>&1 || true
  rm -f "$OB_SETUP_TOKEN"; ok "Setup token revoked."
fi

# --- OVH's ubuntu account -------------------------------------------------------------------------
# Proof that your own login works: you run this through sudo from it, or the SSH log shows a key
# login for it since the SSH step finished.
admin_proven() {
  [[ -n "$ADMIN_USER" ]] || return 1
  [[ "${SUDO_USER:-}" == "$ADMIN_USER" ]] && return 0
  # journalctl takes "@<epoch>"; the ISO date with a "T" is not accepted by every systemd.
  local since; since="$(sed -n 's/^epoch=//p' /var/lib/vps-setup/steps/30-ssh.done 2>/dev/null)"
  [[ "$since" =~ ^[0-9]+$ ]] || return 1
  journalctl -q -u ssh -u sshd --since "@$since" 2>/dev/null | grep -q "Accepted publickey for $ADMIN_USER "
}
if id ubuntu &>/dev/null; then
  if [[ -z "$ADMIN_USER" ]]; then
    info "Account 'ubuntu' kept locked (no ADMIN_USER: root is your login)."
  elif ! admin_proven; then
    warn "Account 'ubuntu' kept (locked) until a login as $ADMIN_USER is seen. Log in as $ADMIN_USER, then: sudo vps-setup rerun 99-finish"
  elif pgrep -u ubuntu >/dev/null; then
    warn "Account 'ubuntu' still has open sessions (likely the one you started the install from)."
    warn "Log out of them, log in as $ADMIN_USER on port $SSH_PORT, then: sudo vps-setup rerun 99-finish"
  else
    deluser --remove-home ubuntu >/dev/null 2>&1 || userdel -r ubuntu 2>/dev/null || warn "Could not delete 'ubuntu' (still locked)."
    id ubuntu &>/dev/null || ok "OVH's 'ubuntu' account deleted (your login $ADMIN_USER works)."
  fi
fi

# --- secrets left from the secrets session (a step that did not run) --------------------------------
if compgen -G "$COLLECT_DIR/*" >/dev/null; then
  warn "Unused secrets from the secrets session: $(find "$COLLECT_DIR" -type f -printf '%f '). Shredding them."
  find "$COLLECT_DIR" -type f -exec shred -u {} +
fi

# --- claude's GitHub key --------------------------------------------------------------------------
# 20-users made it and printed it mid-install, easy to miss: say again whether GitHub knows it.
CK="/home/${CLAUDE_USER}/.ssh/id_ed25519_github.pub"
if [[ -s "$CK" ]]; then
  gh_out="$(as_user "$CLAUDE_USER" 'ssh -o BatchMode=yes -o ConnectTimeout=10 -T git@github.com' 2>&1 || true)"
  if grep -q "successfully authenticated" <<<"$gh_out"; then
    ok "GitHub knows $CLAUDE_USER's key: $(grep -o 'Hi [^!]*' <<<"$gh_out" | head -1)."
  else
    echo
    warn "GitHub does not know $CLAUDE_USER's key yet, so $CLAUDE_USER cannot clone your projects."
    warn "Add it on GitHub: a project repo > Settings > Deploy keys > Add (read-only, one repo; recommended),"
    warn "or your account > Settings > SSH keys (every repo you can see). The key:"
    cat "$CK"
    info "Then, as $CLAUDE_USER: sudo -iu $CLAUDE_USER, cd ~/projects && git clone git@github.com:<owner>/<repo>.git (SKILL.md section 6)."
  fi
fi

# --- audit ------------------------------------------------------------------------------------------
echo; bash "$(dirname "$0")/90-audit.sh" || true
if [[ -f /var/run/reboot-required ]]; then
  warn "A reboot is pending (updates since the start). When convenient: sudo reboot"
  [[ "${OPENBAO_AUTO_UNSEAL:-yes}" == yes ]] || warn "With manual unseal, run bao-unseal after the reboot."
fi
