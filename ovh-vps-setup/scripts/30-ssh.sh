#!/usr/bin/env bash
# Lock SSH down and move it to SSH_PORT in two safe phases:
#   phase 1: listen on 22 AND the new port, you test the new port from a second terminal
#   phase 2: only the new port. Port 22 is closed in UFW too.
source "$(dirname "$0")/lib.sh"; require_root; load_config

for h in /root "/home/$CLAUDE_USER"; do
  [[ -s "$h/.ssh/authorized_keys" ]] || die "$h has no authorized_keys. Run 20-users.sh first."
done

CONF=/etc/ssh/sshd_config.d/00-hardening.conf
render() { # ports...
  # Keep the previous file so a config sshd rejects is never left behind for the next restart.
  local bak=""
  if [[ -f "$CONF" ]]; then bak="$(mktemp)"; cp -p "$CONF" "$bak"; fi
  {
    echo "# Managed by ovh-vps-setup. 00- prefix wins over cloud-init's 50- file (first value wins)."
    for p in "$@"; do echo "Port $p"; done
    cat <<'C'
PermitRootLogin prohibit-password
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
    echo "AllowUsers root $CLAUDE_USER"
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

if [[ "$SSH_PORT" != 22 ]]; then
  ufw_active && ufw limit "$SSH_PORT/tcp" comment 'SSH (rate limited)'
  render 22 "$SSH_PORT"; apply 22 "$SSH_PORT"
  warn "Phase 1: SSH now listens on 22 AND $SSH_PORT."
  warn "If you use OVH's Edge Network Firewall, allow TCP $SSH_PORT there now."
  warn "In a NEW terminal run:  ssh -p $SSH_PORT root@<ip>   and also   ssh -p $SSH_PORT $CLAUDE_USER@<ip>"
  read -rp "Both worked? Type 'yes' to close port 22: " a
  [[ "$a" == yes ]] || die "Stopped in phase 1. Port 22 still open; re-run when ready."
fi

render "$SSH_PORT"; apply "$SSH_PORT"
if ufw_active && [[ "$SSH_PORT" != 22 ]]; then
  ufw delete limit 22/tcp &>/dev/null || true; ufw delete allow 22/tcp &>/dev/null || true
fi
ok "SSH hardened on port $SSH_PORT. Keep this session open until one more fresh login works."
echo "Laptop ~/.ssh/config tip:  Host vps / HostName <ip> / Port $SSH_PORT / User root"
