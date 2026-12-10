#!/usr/bin/env bash
# Check the server before changing anything.
source "$(dirname "$0")/lib.sh"; require_root; load_config

. /etc/os-release
info "OS: $PRETTY_NAME"
[[ "$ID" == "ubuntu" ]] || die "Ubuntu only."
case "$VERSION_ID" in 24.04|26.04) ok "Supported Ubuntu LTS";; *) warn "Untested Ubuntu $VERSION_ID";; esac
[[ "$(uname -m)" =~ ^(x86_64|aarch64)$ ]] || die "Unsupported arch $(uname -m)"

info "Resources:"; free -h | sed -n 1,2p; df -h / | tail -1; nproc
mem_mb=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
(( mem_mb >= 1800 )) || warn "Less than 2 GB RAM: keep SWAP_SIZE set."

ss -tlnp | grep -q ":$SSH_PORT " || warn "Nothing listening on SSH port $SSH_PORT yet."
ok "Preflight done"
