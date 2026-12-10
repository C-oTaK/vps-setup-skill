#!/usr/bin/env bash
# Manage OpenVPN client profiles. Installed as /usr/local/sbin/vpn-client by 72-vpn.sh.
#   vpn-client add <name>      new certificate + /root/vpn-clients/<name>.ovpn (one per device)
#   vpn-client revoke <name>   revoke a lost or retired device (takes effect on its next connect)
#   vpn-client list            issued and revoked clients
#   vpn-client refresh-crl     re-sign the revocation list (monthly timer)
set -Eeuo pipefail
source /etc/openvpn/vpn.env   # VPN_PUBLIC_HOST VPN_PORT VPN_PROTO
export EASYRSA=/usr/share/easy-rsa EASYRSA_PKI=/etc/openvpn/pki EASYRSA_BATCH=1 \
       EASYRSA_ALGO=ec EASYRSA_CURVE=secp384r1 EASYRSA_CRL_DAYS=180 EASYRSA_CERT_EXPIRE=825
ersa() { /usr/share/easy-rsa/easyrsa "$@" >/dev/null 2>&1 || { /usr/share/easy-rsa/easyrsa "$@"; exit 1; }; }
SRV=/etc/openvpn/server
OUT=/root/vpn-clients

publish_crl() {
  ersa gen-crl
  install -m 0644 "$EASYRSA_PKI/crl.pem" "$SRV/crl.pem"   # read by openvpn after it drops to nobody
}

name_ok() { [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || { echo "Name: letters, digits, . _ - (max 64)" >&2; exit 1; }; }

case "${1:-}" in
  add)
    name_ok "${2:-}"; n="$2"
    [[ ! -e "$EASYRSA_PKI/issued/$n.crt" ]] || { echo "$n already exists (revoke it first, or pick another name)." >&2; exit 1; }
    [[ "$n" != server && "$n" != openbao ]] || { echo "Reserved name." >&2; exit 1; }
    ersa build-client-full "$n" nopass
    install -d -m 700 "$OUT"
    ( umask 077
      cat <<CONF > "$OUT/$n.ovpn"
# OpenVPN profile "$n" for $VPN_PUBLIC_HOST. Contains this device's private key: keep it secret.
client
dev tun
proto $VPN_PROTO
remote $VPN_PUBLIC_HOST $VPN_PORT
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
verify-x509-name server name
tls-version-min 1.2
data-ciphers AES-256-GCM:CHACHA20-POLY1305
verb 3
<ca>
$(cat "$EASYRSA_PKI/ca.crt")
</ca>
<cert>
$(openssl x509 -in "$EASYRSA_PKI/issued/$n.crt")
</cert>
<key>
$(cat "$EASYRSA_PKI/private/$n.key")
</key>
<tls-crypt>
$(cat "$SRV/tls-crypt.key")
</tls-crypt>
CONF
    )
    rm -f "$EASYRSA_PKI/private/$n.key"   # only the profile holds it now
    echo "Profile: $OUT/$n.ovpn"
    echo "Copy it to the device, then delete it here:  shred -u $OUT/$n.ovpn"
    ;;
  revoke)
    name_ok "${2:-}"; n="$2"
    [[ -e "$EASYRSA_PKI/issued/$n.crt" ]] || { echo "No client $n." >&2; exit 1; }
    ersa revoke "$n"
    publish_crl
    rm -f "$OUT/$n.ovpn"
    echo "Revoked $n. Its profile no longer connects."
    ;;
  list)
    echo "Valid:";   awk -F'\t' '$1=="V" && $6!~/CN=(server|openbao)$/ {sub(/.*CN=/,"",$6); print "  "$6}' "$EASYRSA_PKI/index.txt"
    echo "Revoked:"; awk -F'\t' '$1=="R" {sub(/.*CN=/,"",$6); print "  "$6}' "$EASYRSA_PKI/index.txt"
    ;;
  refresh-crl) publish_crl ;;
  *) sed -n '2,6p' "$0"; exit 1 ;;
esac
