#!/usr/bin/env bash
# UFW (deny in by default) + fail2ban (systemd journal, sshd + recidive jails).
source "$(dirname "$0")/lib.sh"; require_root; load_config

# No `ufw reset`: it disables the firewall, and a failure before `enable` would leave the server
# open. Rules are added in place (ufw skips existing ones) and stale ones are removed explicitly.
ufw default deny incoming
ufw default allow outgoing
ufw default deny routed
ufw limit "$SSH_PORT/tcp" comment 'SSH (rate limited)'
if [[ "${OPEN_WEB_PORTS:-no}" == yes ]]; then
  ufw allow 80/tcp comment 'HTTP'; ufw allow 443/tcp comment 'HTTPS'
else
  for p in 80 443; do ufw delete allow "$p/tcp" &>/dev/null || true; done
fi
ufw logging low
ufw --force enable
ok "UFW enabled"; ufw status verbose

write_file /etc/fail2ban/jail.local 0644 <<CONF || (( $? == 1 ))
[DEFAULT]
backend   = systemd
banaction = ufw
bantime   = 1h
bantime.increment = true
bantime.maxtime   = 1w
findtime  = 10m
maxretry  = 5
ignoreip  = 127.0.0.1/8 ::1

[sshd]
enabled  = true
port     = $SSH_PORT
mode     = aggressive
maxretry = 3
bantime  = 24h

# Bans IPs that keep coming back after earlier bans, for a week.
[recidive]
enabled  = true
backend  = auto
logpath  = /var/log/fail2ban.log
bantime  = 1w
findtime = 1d
maxretry = 3
CONF
systemctl enable fail2ban
systemctl restart fail2ban
sleep 2; fail2ban-client status
ok "fail2ban running"
