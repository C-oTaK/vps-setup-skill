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

# --- PKI (created once) --------------------------------------------------------------------------
if [[ ! -s "$EASYRSA_PKI/ca.crt" ]]; then
  ersa init-pki
  ersa --req-cn="$SERVER_HOSTNAME VPN CA" build-ca nopass
  ok "VPN CA created (key stays in $EASYRSA_PKI/private, root only)."
fi
chmod 700 "$EASYRSA_PKI"
[[ -s "$EASYRSA_PKI/issued/server.crt" ]] || ersa build-server-full server nopass
[[ -s "$EASYRSA_PKI/issued/openbao.crt" ]] || \
  ersa --subject-alt-name="IP:$VPN_IP,DNS:openbao.vpn" build-server-full openbao nopass
install -d -m 755 "$SRV"
install -m 0644 "$EASYRSA_PKI/ca.crt"              "$SRV/ca.crt"
install -m 0644 "$EASYRSA_PKI/issued/server.crt"   "$SRV/server.crt"
install -m 0600 "$EASYRSA_PKI/private/server.key"  "$SRV/server.key"
[[ -s "$SRV/tls-crypt.key" ]] || { openvpn --genkey secret "$SRV/tls-crypt.key"; chmod 600 "$SRV/tls-crypt.key"; }
[[ -s "$EASYRSA_PKI/crl.pem" ]] || ersa gen-crl
install -m 0644 "$EASYRSA_PKI/crl.pem" "$SRV/crl.pem"

write_file /etc/openvpn/vpn.env 0600 <<CONF || (( $? == 1 ))
VPN_PUBLIC_HOST="$VPN_PUBLIC_HOST"
VPN_PORT="$VPN_PORT"
VPN_PROTO="$VPN_PROTO"
CONF
install -m 0750 "$SKILL_DIR/scripts/vpn-client.sh" /usr/local/sbin/vpn-client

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

# Keep the revocation list fresh (it expires after EASYRSA_CRL_DAYS).
write_file /etc/systemd/system/vpn-crl.service 0644 <<'CONF' || (( $? == 1 ))
[Unit]
Description=Re-sign the OpenVPN revocation list
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vpn-client refresh-crl
CONF
write_file /etc/systemd/system/vpn-crl.timer 0644 <<'CONF' || (( $? == 1 ))
[Unit]
Description=Monthly OpenVPN CRL refresh
[Timer]
OnCalendar=monthly
Persistent=true
[Install]
WantedBy=timers.target
CONF
systemctl daemon-reload
systemctl enable --now vpn-crl.timer

# --- OpenBao over the tunnel (TLS by stunnel) ---------------------------------------------------
if [[ "${VPN_OPENBAO:-yes}" == yes ]]; then
  install -d -m 750 -o root -g stunnel4 /etc/stunnel/openbao
  install -m 0644 "$EASYRSA_PKI/issued/openbao.crt" /etc/stunnel/openbao/cert.pem
  install -m 0640 -g stunnel4 "$EASYRSA_PKI/private/openbao.key" /etc/stunnel/openbao/key.pem
  write_file /etc/stunnel/openbao.conf 0644 <<'CONF' && CHANGED=1 || (( $? == 1 ))
; Managed by ovh-vps-setup (72-vpn.sh). TLS front for OpenBao, reachable through the VPN only
; (UFW opens 8443 on tun0 only).
foreground = yes
setuid = stunnel4
setgid = stunnel4
pid =
[openbao]
accept  = 8443
connect = 127.0.0.1:8200
cert = /etc/stunnel/openbao/cert.pem
key  = /etc/stunnel/openbao/key.pem
sslVersionMin = TLSv1.2
CONF
  systemctl enable stunnel@openbao
  systemctl restart stunnel@openbao
  ufw allow in on tun0 to any port 8443 proto tcp comment 'OpenBao via VPN'
  ok "OpenBao via VPN: https://$VPN_IP:8443 (CA: $SRV/ca.crt)"
else
  systemctl disable --now stunnel@openbao 2>/dev/null || true
  ufw delete allow in on tun0 to any port 8443 proto tcp >/dev/null 2>&1 || true
fi

# SSH over the tunnel uses the existing SSH_PORT rule. Nothing else is open on tun0 (deny in).
ufw allow "$VPN_PORT/$VPN_PROTO" comment 'OpenVPN'

if ! awk -F'\t' '$1=="V" && $6!~/CN=(server|openbao)$/' "$EASYRSA_PKI/index.txt" | grep -q .; then
  info "No device yet. Create one profile per device:  vpn-client add laptop"
fi
