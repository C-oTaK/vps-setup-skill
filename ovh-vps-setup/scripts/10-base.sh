#!/usr/bin/env bash
# System update, base packages, hostname/timezone, swap, automatic security updates, sysctl.
source "$(dirname "$0")/lib.sh"; require_root; load_config

info "Updating system"
apt-get update -q
DEBIAN_FRONTEND=noninteractive apt-get -y -q -o Dpkg::Options::=--force-confold full-upgrade
apt_install ca-certificates curl wget gnupg git zsh tmux htop jq unzip rsync openssl \
  ufw fail2ban python3-systemd unattended-upgrades apt-listchanges needrestart \
  rclone acl lsof

hostnamectl set-hostname "$SERVER_HOSTNAME"
timedatectl set-timezone "$TIMEZONE"
timedatectl set-ntp true

# Swap
if [[ -n "${SWAP_SIZE:-}" ]] && ! swapon --show | grep -q /swapfile; then
  info "Creating ${SWAP_SIZE} swap"
  # One command per line: inside an && chain a failure would not stop the script (set -e).
  fallocate -l "$SWAP_SIZE" /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# Automatic security updates. Auto-reboot stays OFF so a reboot never surprises a running project.
write_file /etc/apt/apt.conf.d/20auto-upgrades 0644 <<'CONF' || (( $? == 1 ))
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
CONF
write_file /etc/apt/apt.conf.d/52unattended-local 0644 <<'CONF' || (( $? == 1 ))
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "false";
CONF
systemctl enable --now unattended-upgrades

# Kernel / network hardening. ip_forward stays as Docker sets it.
write_file /etc/sysctl.d/90-hardening.conf 0644 <<'CONF' || (( $? == 1 ))
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv4.conf.all.log_martians = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.tcp_syncookies = 1
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.yama.ptrace_scope = 1
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.suid_dumpable = 0
vm.swappiness = 10
CONF
sysctl --system >/dev/null
ok "Base system ready"
