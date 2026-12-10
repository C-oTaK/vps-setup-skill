#!/usr/bin/env bash
# Read-only security audit. Safe to run any time.
source "$(dirname "$0")/lib.sh"; require_root; load_config
trap - ERR; set +e
pass=0; fail=0
chk() { if eval "$2" &>/dev/null; then ok "$1"; ((pass++)); else echo -e "${RED}[FAIL]${NC} $1"; ((fail++)); fi; }
sshv() { sshd -T 2>/dev/null | grep -qi "^$1 $2$"; }

[[ "$HOSTNAME_FROM_CONFIG" == no ]] || chk "Hostname is $SERVER_HOSTNAME (kept across reboots)" \
    "[ \"$(hostnamectl --static 2>/dev/null || hostname)\" = \"$SERVER_HOSTNAME\" ] && { [ ! -d /etc/cloud/cloud.cfg.d ] || grep -qs '^preserve_hostname: true' /etc/cloud/cloud.cfg.d/99-vps-setup-hostname.cfg; }"
if [[ "$ROOT_SSH_LOGIN" == no ]]; then
  chk "SSH: root login refused"      "sshv permitrootlogin no"
else
  chk "SSH: root key-only"           "sshv permitrootlogin without-password || sshv permitrootlogin prohibit-password"
fi
if [[ -n "$ADMIN_USER" ]]; then
  chk "$ADMIN_USER has sudo with a password" "id -nG $ADMIN_USER | grep -qw sudo && [ \"\$(passwd -S $ADMIN_USER | awk '{print \$2}')\" = P ]"
  chk "SSH: $ADMIN_USER allowed"     "sshd -T | grep -i '^allowusers' | grep -qw $ADMIN_USER"
fi
chk "SSH: passwords disabled"        "sshv passwordauthentication no"
chk "SSH: AllowUsers set"            "sshd -T | grep -qi '^allowusers'"
chk "SSH: on port $SSH_PORT only"     "[ \"$(sshd -T | awk '/^port /{print $2}' | xargs)\" = \"$SSH_PORT\" ]"
chk "UFW: port 22 closed (if moved)" "[ $SSH_PORT = 22 ] || ! ufw status | grep -qE '^22/tcp'"
chk "UFW active"                     "ufw status | grep -q 'Status: active'"
chk "UFW default deny incoming"      "ufw status verbose | grep -q 'deny (incoming)'"
chk "fail2ban sshd jail"             "fail2ban-client status sshd"
chk "fail2ban recidive jail"         "fail2ban-client status recidive"
chk "Unattended upgrades enabled"    "systemctl is-enabled unattended-upgrades"
chk "No passwordless sudo"           "! grep -rqs NOPASSWD /etc/sudoers /etc/sudoers.d"
chk "$CLAUDE_USER has no sudo"       "! id -nG $CLAUDE_USER | grep -qw sudo"
chk "Docker default bind 127.0.0.1"  "jq -e '.ip==\"127.0.0.1\"' /etc/docker/daemon.json"
chk "No container published on 0.0.0.0 (except 80/443)" \
    "! docker ps --format '{{.Ports}}' | tr ',' '\n' | grep -E '(^|[[:space:]])(0\.0\.0\.0:|\[::\]:|:::)' | grep -vE ':(80|443)->'"
chk "OpenBao running"                "docker ps --format '{{.Names}}' | grep -qx openbao"
chk "OpenBao unsealed"               "docker exec openbao bao status -format=json | jq -e '.sealed==false'"
chk "Seal key is mode 400 (auto)"    "! ls /opt/openbao/seal/*.key 2>/dev/null | grep -q . || [ \"$(stat -c %a /opt/openbao/seal/*.key | sort -u)\" = 400 ]"
chk "OpenBao only on localhost"      "! ss -tlnH | awk '{print \$4}' | grep -E ':8200$' | grep -vE '^127\.0\.0\.1:'"
if [[ "${VPN_ENABLED:-no}" == yes ]]; then
  chk "OpenVPN running"                "systemctl is-active openvpn-server@server"
  chk "VPN revocation list valid 30+ days" "[ \$(date -d \"\$(openssl crl -in /etc/openvpn/server/crl.pem -noout -nextupdate | cut -d= -f2)\" +%s) -gt \$(date -d '+30 days' +%s) ]"
  chk "No routing/NAT through the VPN" "ufw status verbose | grep -q 'deny (routed)'"
  chk "VPN maintenance timer active"   "systemctl is-active vpn-maintain.timer"
  # Server + OpenBao certs live 90 days and renew at 60: under 21 left means renewal is failing.
  chk "VPN server/OpenBao certs valid 21+ days (auto-renewal working)" \
      "for c in /etc/openvpn/server/server.crt \$( [ \"${VPN_OPENBAO:-yes}\" = yes ] && echo /etc/stunnel/openbao$( [[ -n "${OPENBAO_DOMAIN:-}" ]] && echo -le )/cert.pem ); do openssl x509 -in \$c -noout -checkend 1814400 || exit 1; done"
  chk "VPN CA and device certs valid 60+ days (else: vpn-client renew <name>)" \
      "for c in /etc/openvpn/pki/ca.crt /etc/openvpn/pki/issued/*.crt; do openssl x509 -in \$c -noout -checkend 5184000 || { echo \$c; exit 1; }; done"
  if [[ "${VPN_OPENBAO:-yes}" == yes ]]; then
    chk "OpenBao TLS front running"    "systemctl is-active stunnel@openbao"
    [[ -z "${OPENBAO_DOMAIN:-}" ]] || chk "certbot renewal timer active" "systemctl is-active certbot.timer"
    chk "Port 8443 open on tun0 only"  "ufw status | grep -q '8443/tcp on tun0' && ! ufw status | grep 8443 | grep -v 'on tun0'"
  fi
fi
# Secrets come from OpenBao at run time: none should be left in files.
chk "No secret files left (tokens, rclone, OVH, Bitwarden)" \
    "! ls /etc/openbao-backup/token /etc/openbao-backup/rclone.conf /etc/letsencrypt/ovh.ini /etc/bws/token 2>/dev/null | grep -q ."
chk "VPN CA key not on disk"         "[ ! -d /etc/openvpn/pki ] || [ -L /etc/openvpn/pki/private/ca.key ]"
chk "Job tokens valid"               "for t in /etc/vps-setup/tokens/*; do [ -e \$t ] || continue; BAO_TOKEN=\$(cat \$t) BAO_ADDR=http://127.0.0.1:8200 docker exec -e BAO_TOKEN -e BAO_ADDR openbao bao token lookup >/dev/null || { echo \$t; exit 1; }; done"
[[ ! -s /etc/vps-setup/tokens/init ]] || \
chk "config.env deleted (settings in OpenBao; vps-config forget-file)" "[ ! -f $SKILL_DIR/config.env ]"
chk "Backup timer active"            "systemctl is-active openbao-backup.timer"
chk "Backup less than 2 days old"    "find $BACKUP_DIR -name '*.snap' -mtime -2 | grep -q ."
chk "Reboot not pending"             "[ ! -f /var/run/reboot-required ]"

echo; info "Listening sockets:"; ss -tlnH | awk '{print "  "$4}' | sort -u
echo; echo "Passed: $pass  Failed: $fail"; ((fail==0))
