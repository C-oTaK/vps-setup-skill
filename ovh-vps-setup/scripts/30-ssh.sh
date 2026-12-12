#!/usr/bin/env bash
# Lock SSH down and move it to SSH_PORT in two safe phases:
#   phase 1: listen on 22 AND the new port, root still allowed; you test your login from a second
#            terminal
#   phase 2: only the new port (22 closed in UFW too) and, with ADMIN_USER and ROOT_SSH_LOGIN=no,
#            no root login.
source "$(dirname "$0")/lib.sh"; require_root; load_config

homes=(/root "/home/$CLAUDE_USER"); [[ -z "$ADMIN_USER" ]] || homes+=("$(user_home "$ADMIN_USER")")
for h in "${homes[@]}"; do
  [[ -s "$h/.ssh/authorized_keys" ]] || die "$h has no authorized_keys. Run 20-users.sh first."
done

CONF=/etc/ssh/sshd_config.d/00-hardening.conf
render() { # root(yes|no) ports...
  local root="$1"; shift
  # Keep the previous file so a config sshd rejects is never left behind for the next restart.
  local bak=""
  if [[ -f "$CONF" ]]; then bak="$(mktemp)"; cp -p "$CONF" "$bak"; fi
  {
    echo "# Managed by ovh-vps-setup. 00- prefix wins over cloud-init's 50- file (first value wins)."
    for p in "$@"; do echo "Port $p"; done
    if [[ "$root" == yes ]]; then echo "PermitRootLogin prohibit-password"; else echo "PermitRootLogin no"; fi
    cat <<'C'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
PubkeyAuthentication yes
AuthenticationMethods publickey
MaxAuthTries 3
MaxSessions 5
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
X11Forwarding no
AllowAgentForwarding no
AllowTcpForwarding local
PermitTunnel no
LogLevel VERBOSE
KexAlgorithms sntrup761x25519-sha512@openssh.com,mlkem768x25519-sha256,curve25519-sha256,curve25519-sha256@libssh.org
Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com
MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com
HostKeyAlgorithms ssh-ed25519,rsa-sha2-512,rsa-sha2-256
C
    local users="$CLAUDE_USER"
    [[ -z "$ADMIN_USER" ]] || users="$ADMIN_USER $users"
    [[ "$root" == no ]] || users="root $users"
    echo "AllowUsers $users"
  } > "$CONF"
  chmod 644 "$CONF"
  sshd -t 2>/dev/null || sed -i 's/,mlkem768x25519-sha256//' "$CONF"   # mlkem needs OpenSSH 9.9+
  if ! sshd -t; then
    if [[ -n "$bak" ]]; then mv -f "$bak" "$CONF"; else rm -f "$CONF"; fi
    die "sshd config invalid; previous $CONF restored, sshd not restarted."
  fi
  [[ -z "$bak" ]] || rm -f "$bak"
}

apply() {
  # Ubuntu 24.04+ uses socket activation, which ignores Port changes until regenerated.
  # A plain ssh.service is simpler and predictable.
  if systemctl is-enabled ssh.socket &>/dev/null; then
    systemctl disable --now ssh.socket
    rm -f /etc/systemd/system/ssh.service.d/00-socket.conf
    systemctl daemon-reload
    systemctl enable ssh.service
  fi
  systemctl restart ssh.service
  sleep 1
  for p in "$@"; do ss -tlnH | grep -q ":$p " || die "sshd not listening on $p"; done
}

ufw_active() { ufw status 2>/dev/null | grep -q 'Status: active'; }

# Drop weak Diffie-Hellman moduli (< 3072 bits).
awk '$5 >= 3071' /etc/ssh/moduli > /etc/ssh/moduli.safe && mv /etc/ssh/moduli.safe /etc/ssh/moduli

ME="$(login_user)"
# Already in the final state (a re-run)? Then no need to test logins again.
final=no
if [[ -f "$CONF" ]] && [[ "$(grep -c '^Port ' "$CONF")" == 1 ]] && grep -qx "Port $SSH_PORT" "$CONF" \
   && { [[ "$ROOT_SSH_LOGIN" == yes ]] || grep -qx "PermitRootLogin no" "$CONF"; } \
   && { [[ -z "$ADMIN_USER" ]] || grep -qE "^AllowUsers .*\b$ADMIN_USER\b" "$CONF"; }; then
  final=yes
fi
if [[ "$final" == no && ( "$SSH_PORT" != 22 || "$ROOT_SSH_LOGIN" == no ) ]]; then
  ports=(22); [[ "$SSH_PORT" == 22 ]] || ports+=("$SSH_PORT")
  if [[ "$SSH_PORT" != 22 ]] && ufw_active; then ufw limit "$SSH_PORT/tcp" comment 'SSH (rate limited)'; fi
  render yes "${ports[@]}"; apply "${ports[@]}"
  warn "Phase 1: SSH listens on ${ports[*]}; root can still log in."
  [[ "$SSH_PORT" == 22 ]] || warn "If you use OVH's Edge Network Firewall, allow TCP $SSH_PORT there now."
  warn "Test fresh logins from your computer, in a NEW terminal (keep this one open):"
  warn "  ovh-vps-setup/scripts/bootstrap.sh --test-ssh <ip>    (does all of the below)"
  warn "  or by hand:  ssh -p $SSH_PORT $ME@<ip>  then  sudo -v ;  and  ssh -p $SSH_PORT $CLAUDE_USER@<ip>"
  todo=(); [[ "$SSH_PORT" == 22 ]] || todo+=("port 22 closed"); [[ "$ROOT_SSH_LOGIN" == yes ]] || todo+=("root login refused")
  # bootstrap.sh --test-ssh leaves a marker in each home after a fresh login on the new port (and
  # after sudo -v for your login); this waits for those, or for "yes" typed after a test by hand.
  marks=("$(user_home "$CLAUDE_USER")/.vps-setup-ssh-ok")
  [[ "$ME" == root ]] || marks+=("$(user_home "$ME")/.vps-setup-ssh-ok" "$(user_home "$ME")/.vps-setup-sudo-ok")
  [[ "$ME" != root ]] || marks+=(/root/.vps-setup-ssh-ok)
  rm -f "${marks[@]}"
  info "Waiting for the test ($(IFS=,; echo "${todo[*]}" | sed 's/,/, /g') after it). Or type 'yes' after testing by hand, 'no' to stop."
  while :; do
    all=yes; for m in "${marks[@]}"; do [[ -f "$m" ]] || all=no; done
    [[ $all == yes ]] && { ok "Fresh logins on port $SSH_PORT confirmed by the test."; break; }
    a=""; if [[ -t 0 ]]; then read -r -t 5 a || true; else sleep 5; fi
    [[ "$a" == yes ]] && break
    [[ "$a" == no ]] && die "Stopped in phase 1. Nothing else changed; re-run when ready."
  done
  rm -f "${marks[@]}"
fi

render "$ROOT_SSH_LOGIN" "$SSH_PORT"; apply "$SSH_PORT"
if ufw_active && [[ "$SSH_PORT" != 22 ]]; then
  ufw delete limit 22/tcp &>/dev/null || true; ufw delete allow 22/tcp &>/dev/null || true
fi
ok "SSH hardened on port $SSH_PORT. Keep this session open until one more fresh login works."
echo "Your computer's ~/.ssh/config tip:  Host vps / HostName <ip> / Port $SSH_PORT / User $ME"
