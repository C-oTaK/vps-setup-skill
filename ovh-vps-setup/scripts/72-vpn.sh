#!/usr/bin/env bash
# Optional: self-hosted OpenVPN, so your devices reach OpenBao (and SSH) through an encrypted
# tunnel without any third-party account. Skipped when VPN_ENABLED is not "yes".
#   - own PKI (easy-rsa, ECDSA P-384) in /etc/openvpn/pki, root only; one certificate per device
#   - tls-crypt, TLS 1.2+, AES-256-GCM / ChaCha20; revocation list checked on every connect
#   - split tunnel: only the VPN subnet goes through it; no routing/NAT, the server is the only peer
#   - OpenBao stays on 127.0.0.1:8200; stunnel serves it with TLS at https://<VPN server IP>:8443,
#     a port UFW opens on the tunnel interface only, with a certificate from the same CA
source "$(dirname "$0")/lib.sh"; require_root; load_config
[[ "${VPN_ENABLED:-no}" == yes ]] || { info "VPN_ENABLED is not yes: skipping."; exit 0; }

VPN_PORT="${VPN_PORT:-1194}"; VPN_PROTO="${VPN_PROTO:-udp}"; VPN_SUBNET="${VPN_SUBNET:-10.8.0.0}"
[[ "$VPN_PORT" =~ ^[0-9]+$ ]] || die "VPN_PORT must be a number."
[[ "$VPN_PROTO" =~ ^(udp|tcp)$ ]] || die "VPN_PROTO must be udp or tcp."
[[ "$VPN_SUBNET" =~ ^10\.[0-9]+\.[0-9]+\.0$ ]] || die "VPN_SUBNET must look like 10.x.y.0 (a /24)."
VPN_IP="${VPN_SUBNET%.0}.1"
VPN_PUBLIC_HOST="${VPN_PUBLIC_HOST:-$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<NF;i++) if($i=="src") print $(i+1)}')}"
[[ -n "$VPN_PUBLIC_HOST" ]] || die "Cannot detect the public IP; set VPN_PUBLIC_HOST."

apt_install openvpn easy-rsa stunnel4

export EASYRSA=/usr/share/easy-rsa EASYRSA_PKI=/etc/openvpn/pki EASYRSA_BATCH=1 \
       EASYRSA_ALGO=ec EASYRSA_CURVE=secp384r1 EASYRSA_CRL_DAYS=180 EASYRSA_CERT_EXPIRE=825
ersa() { /usr/share/easy-rsa/easyrsa "$@" >/dev/null 2>&1 || { /usr/share/easy-rsa/easyrsa "$@"; die "easyrsa $1 failed"; }; }
SRV=/etc/openvpn/server

# --- PKI ----------------------------------------------------------------------------------------------
# CA (10 years, no passphrase so renewals run unattended; root only) and device certificates
# are managed by easy-rsa; the CA key itself is kept in OpenBao, not on disk. The server and OpenBao TLS certificates are short-lived (90 days) and
# re-issued by `vpn-client maintain` from a weekly timer.
NEW_CA=0
if [[ ! -s "$EASYRSA_PKI/ca.crt" ]]; then
  ersa init-pki
  ersa --req-cn="$SERVER_HOSTNAME VPN CA" build-ca nopass
  NEW_CA=1
  ok "VPN CA created (key stays in $EASYRSA_PKI/private, root only)."
fi
chmod 700 "$EASYRSA_PKI"
# The CA key moves into OpenBao (config/vpn); vpn-client fetches it into RAM only while signing.
ob_job_token vpn
CAKEY="$EASYRSA_PKI/private/ca.key"
if [[ -f "$CAKEY" && ! -L "$CAKEY" ]]; then
  jq -Rs '{ca_key: .}' < "$CAKEY" | ob_put vpn
  [[ "$(ob_get vpn ca_key)" == "$(<"$CAKEY")" ]] || die "CA key read back from OpenBao differs; file kept."
  shred -u "$CAKEY"
  ok "VPN CA key stored in OpenBao ($OB_MOUNT/config/vpn) and removed from disk."
fi
ln -sfn "$OB_RUN/vpn-ca.key" "$CAKEY"
install -d -m 755 "$SRV"
install -m 0644 "$EASYRSA_PKI/ca.crt" "$SRV/ca.crt"
[[ -s "$SRV/tls-crypt.key" ]] || { openvpn --genkey secret "$SRV/tls-crypt.key"; chmod 600 "$SRV/tls-crypt.key"; }

write_file /etc/openvpn/vpn.env 0600 <<CONF || (( $? == 1 ))
SKILL_DIR="$SKILL_DIR"
VPN_PUBLIC_HOST="$VPN_PUBLIC_HOST"
VPN_PORT="$VPN_PORT"
VPN_PROTO="$VPN_PROTO"
VPN_IP="$VPN_IP"
VPN_OPENBAO="${VPN_OPENBAO:-yes}"
CONF
install -m 0750 "$SKILL_DIR/scripts/vpn-client.sh" /usr/local/sbin/vpn-client
/usr/local/sbin/vpn-client maintain   # CRL + server/OpenBao certificates (issued if missing)
(( NEW_CA == 0 )) || /usr/local/sbin/vpn-client backup   # to Bitwarden SM when enabled

# --- Server ------------------------------------------------------------------------------------------
CHANGED=0
write_file "$SRV/server.conf" 0644 <<CONF && CHANGED=1 || (( $? == 1 ))
# Managed by ovh-vps-setup (72-vpn.sh)
port $VPN_PORT
proto $VPN_PROTO
dev tun0
topology subnet
server $VPN_SUBNET 255.255.255.0
ca ca.crt
cert server.crt
key server.key
dh none
tls-crypt tls-crypt.key
crl-verify crl.pem
remote-cert-tls client
tls-version-min 1.2
data-ciphers AES-256-GCM:CHACHA20-POLY1305
keepalive 10 60
user nobody
group nogroup
persist-key
persist-tun
verb 3
$( [[ $VPN_PROTO == udp ]] && echo "explicit-exit-notify 1" || true )
CONF
systemctl enable openvpn-server@server
if (( CHANGED )) || ! systemctl is-active --quiet openvpn-server@server; then
  systemctl restart openvpn-server@server
fi
sleep 2; systemctl is-active --quiet openvpn-server@server || die "OpenVPN did not start: journalctl -u openvpn-server@server"
ok "OpenVPN listening on $VPN_PROTO/$VPN_PORT, server address $VPN_IP"

# Weekly: re-sign the revocation list (valid 180 days) and renew the 90-day server and OpenBao
# certificates once fewer than 60 days remain, i.e. about every 30 days. A renewal restarts
# OpenVPN; connected devices reconnect by themselves within seconds.
write_file /etc/systemd/system/vpn-maintain.service 0644 <<'CONF' || (( $? == 1 ))
[Unit]
Description=OpenVPN PKI maintenance (CRL, server and OpenBao TLS certificates)
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vpn-client maintain
CONF
write_file /etc/systemd/system/vpn-maintain.timer 0644 <<'CONF' || (( $? == 1 ))
[Unit]
Description=Weekly OpenVPN PKI maintenance
[Timer]
OnCalendar=Sun *-*-* 04:30:00
RandomizedDelaySec=30m
Persistent=true
[Install]
WantedBy=timers.target
CONF
systemctl daemon-reload
systemctl enable --now vpn-maintain.timer

# --- OpenBao over the tunnel (TLS by stunnel) ---------------------------------------------------
if [[ "${VPN_OPENBAO:-yes}" == yes ]]; then
  # Domain mode (73-openbao-domain.sh) swaps in the Let's Encrypt certificate once it exists.
  CERT_DIR=/etc/stunnel/openbao
  [[ -z "${OPENBAO_DOMAIN:-}" || ! -s /etc/stunnel/openbao-le/cert.pem ]] || CERT_DIR=/etc/stunnel/openbao-le
  write_file /etc/stunnel/openbao.conf 0644 <<CONF && CHANGED=1 || (( $? == 1 ))
; Managed by ovh-vps-setup (72-vpn.sh). TLS front for OpenBao, reachable through the VPN only
; (UFW opens 8443 on tun0 only).
foreground = yes
setuid = stunnel4
setgid = stunnel4
pid =
[openbao]
accept  = 8443
connect = 127.0.0.1:8200
cert = $CERT_DIR/cert.pem
key  = $CERT_DIR/key.pem
sslVersionMin = TLSv1.2
CONF
  systemctl enable stunnel@openbao
  systemctl restart stunnel@openbao
  ufw allow in on tun0 to any port 8443 proto tcp comment 'OpenBao via VPN'
  if [[ $CERT_DIR == /etc/stunnel/openbao-le ]]; then ok "OpenBao via VPN: https://$OPENBAO_DOMAIN:8443"
  else ok "OpenBao via VPN: https://$VPN_IP:8443 (CA: $SRV/ca.crt)"; fi
else
  systemctl disable --now stunnel@openbao 2>/dev/null || true
  ufw delete allow in on tun0 to any port 8443 proto tcp >/dev/null 2>&1 || true
fi

# SSH over the tunnel uses the existing SSH_PORT rule. Nothing else is open on tun0 (deny in).
ufw allow "$VPN_PORT/$VPN_PROTO" comment 'OpenVPN'

if ! awk -F'\t' '$1=="V"' "$EASYRSA_PKI/index.txt" | grep -q .; then
  info "No device yet. Create one profile per device:  vpn-client add laptop"
fi
