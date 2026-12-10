#!/usr/bin/env bash
# Runs every step in order. Each step can also be run on its own and re-run safely.
source "$(dirname "$0")/lib.sh"; require_root; load_config
cd "$(dirname "$0")"
for s in 00-preflight 10-base 15-bws 20-users 30-ssh 40-firewall 50-docker 60-python 70-openbao 71-openbao-init 72-vpn 73-openbao-domain 80-backup 85-notify; do
  echo; info "===== $s ====="; bash "./$s.sh"
done
echo; bash ./90-audit.sh || true
if bws_enabled && [[ "${BWS_KEEP_TOKEN:-no}" != yes ]]; then
  warn "Bitwarden SM token is still in RAM. After the Google Drive step, run: bws-forget"
  warn "and revoke the access token in Bitwarden (Machine accounts > your account > Access tokens)."
fi
if [[ -f "$SKILL_DIR/config.env" && -s /etc/vps-setup/tokens/init ]]; then
  info "All settings are now in OpenBao (vps-config show). config.env is no longer needed."
  read -rp "Delete config.env now (verified against OpenBao first)? Type 'yes': " a
  if [[ "$a" == yes ]]; then vps-config forget-file; else info "Later: vps-config forget-file"; fi
fi
# The 2-hour setup token is no longer needed.
if [[ -s "$OB_SETUP_TOKEN" ]]; then ob "$OB_SETUP_TOKEN" token revoke -self >/dev/null 2>&1 || true; rm -f "$OB_SETUP_TOKEN"; fi
warn "Reboot recommended if a kernel was updated; with manual unseal, run bao-unseal afterwards (auto-unseal needs nothing)."
