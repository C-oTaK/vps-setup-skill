#!/usr/bin/env bash
# Runs every step in order. Each step can also be run on its own and re-run safely.
source "$(dirname "$0")/lib.sh"; require_root; load_config
cd "$(dirname "$0")"
for s in 00-preflight 10-base 15-bws 20-users 30-ssh 40-firewall 50-docker 60-python 70-openbao 71-openbao-init 72-vpn 73-openbao-domain 80-backup; do
  echo; info "===== $s ====="; bash "./$s.sh"
done
echo; bash ./90-audit.sh || true
if bws_enabled && [[ "${BWS_KEEP_TOKEN:-no}" != yes ]]; then
  warn "Bitwarden SM token is still in RAM. After the Google Drive step, run: bws-forget"
  warn "and revoke the access token in Bitwarden (Machine accounts > your account > Access tokens)."
fi
warn "Reboot recommended if a kernel was updated; with manual unseal, run bao-unseal afterwards (auto-unseal needs nothing)."
