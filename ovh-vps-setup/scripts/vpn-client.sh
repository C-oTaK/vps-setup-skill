#!/usr/bin/env bash
# Manage the OpenVPN PKI. Installed as /usr/local/sbin/vpn-client by 72-vpn.sh.
#   vpn-client add <name>        new device: certificate + ~<your login>/vpn-clients/<name>.ovpn
#   vpn-client renew <name>      new profile for a device whose certificate is expiring
#   vpn-client revoke <name>     cut off a lost or retired device (on its next connect)
#   vpn-client list              devices with their expiry dates
#   vpn-client renew-server      re-issue the VPN server and OpenBao TLS certificates now
#   vpn-client maintain          weekly timer: re-sign the CRL, renew server certs within 60 days of expiry
#   vpn-client backup            save the CA, tls-crypt key and server certs to Bitwarden SM
set -Eeuo pipefail
source /etc/openvpn/vpn.env   # SKILL_DIR, written by 72-vpn.sh
source "$SKILL_DIR/scripts/lib.sh"; require_root; load_config
source /etc/openvpn/vpn.env   # again: its resolved values win over config.env's defaults

export EASYRSA=/usr/share/easy-rsa EASYRSA_PKI=/etc/openvpn/pki EASYRSA_BATCH=1 \
       EASYRSA_ALGO=ec EASYRSA_CURVE=secp384r1 EASYRSA_CRL_DAYS=180 EASYRSA_CERT_EXPIRE=825
ersa() { /usr/share/easy-rsa/easyrsa "$@" >/dev/null 2>&1 || { /usr/share/easy-rsa/easyrsa "$@"; die "easyrsa $1 failed"; }; }
SRV=/etc/openvpn/server
STL=/etc/stunnel/openbao
# Profiles go to your login's home so you can scp them (root may not log in over SSH).
OWNER="$(login_user)"; OUT=/root/vpn-clients; [[ "$OWNER" == root ]] || OUT="$(user_home "$OWNER")/vpn-clients"
TMPD="$(mktemp -d)"
# The CA key lives in OpenBao (vps-setup-skill/config/vpn). It is fetched into RAM only while this
# command runs; $EASYRSA_PKI/private/ca.key is a symlink to that RAM file.
CA_RAM="$OB_RUN/vpn-ca.key"
ca_load() {
  [[ -s "$CA_RAM" ]] && return 0
  install -d -m 700 "$OB_RUN"
  ( umask 077; ob_get vpn ca_key > "$CA_RAM" ) || die "Cannot read the VPN CA key from OpenBao (is it unsealed?)."
  ob_renew vpn
}
cleanup() { rm -rf -- "$TMPD"; [[ ! -e "$CA_RAM" ]] || shred -u "$CA_RAM"; ob_cleanup; }
trap cleanup EXIT
SERVER_DAYS=90     # server + OpenBao TLS certificates: short-lived, renewed automatically
RENEW_DAYS=60      # renew when fewer days than this remain (about every 30 days)

# --- Bitwarden SM (optional) --------------------------------------------------------------------
# Unattended runs (the timer) can only save when the token is kept on the server (BWS_KEEP_TOKEN=yes).
bws_save() { # name note < value
  local name="$1" note="$2"
  if ! bws_enabled; then cat >/dev/null; return 0; fi
  if ! bws_token_file >/dev/null; then
    cat >/dev/null
    warn "Not saved to Bitwarden SM: $name (no token on this server; BWS_KEEP_TOKEN=yes saves renewals)."
    return 0
  fi
  if ! ( bws_login ) </dev/null >/dev/null; then cat >/dev/null; warn "Bitwarden SM unreachable: $name not saved."; return 0; fi
  bws_put "$(bws_key "$name")" "$note" || warn "Not saved to Bitwarden SM: $name"
}
bws_forget() { # name
  bws_enabled && bws_token_file >/dev/null || return 0
  ( bws_login ) </dev/null >/dev/null && bws_delete "$(bws_key "$1")" || warn "Bitwarden SM: could not delete $1"
}

name_ok() { [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || die "Name: letters, digits, . _ - (max 64)"; }
publish_crl() {
  ersa gen-crl
  install -m 0644 "$EASYRSA_PKI/crl.pem" "$SRV/crl.pem"   # read by openvpn after it drops to nobody
}
expires_soon() { [[ ! -s "$1" ]] || ! openssl x509 -in "$1" -noout -checkend $(( $2 * 86400 )) >/dev/null; }
enddate() { openssl x509 -in "$1" -noout -enddate | cut -d= -f2; }

# Server-type certificate signed directly by the CA (not tracked by easy-rsa, so it can be
# re-issued any time; the old one simply expires).
issue_server() { # cn san cert_dest key_dest key_group
  local cn="$1" san="$2" crt="$3" key="$4" grp="$5" d="$TMPD/$1"
  mkdir -m 700 "$d"
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:secp384r1 -out "$d/key.pem" 2>/dev/null
  openssl req -new -key "$d/key.pem" -subj "/CN=$cn" -out "$d/req.csr"
  cat > "$d/ext" <<CONF
basicConstraints = CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid,issuer
subjectAltName = $san
CONF
  openssl x509 -req -in "$d/req.csr" -CA "$EASYRSA_PKI/ca.crt" -CAkey "$EASYRSA_PKI/private/ca.key" \
    -set_serial "0x$(openssl rand -hex 16)" -days "$SERVER_DAYS" -sha384 -extfile "$d/ext" \
    -out "$d/cert.pem" 2>/dev/null
  openssl verify -CAfile "$EASYRSA_PKI/ca.crt" "$d/cert.pem" >/dev/null || die "new $cn certificate does not verify"
  install -m 0640 -g "$grp" "$d/key.pem" "$key.new" && mv -f "$key.new" "$key"
  install -m 0644 "$d/cert.pem" "$crt.new" && mv -f "$crt.new" "$crt"
  rm -rf -- "$d"
}

renew_server() { # force(yes|no)
  local force="$1"
  if [[ $force == yes ]] || expires_soon "$SRV/server.crt" "$RENEW_DAYS"; then
    issue_server server "DNS:server" "$SRV/server.crt" "$SRV/server.key" root
    chmod 600 "$SRV/server.key"
    systemctl try-restart openvpn-server@server   # connected devices reconnect on their own
    ok "VPN server certificate renewed, valid until $(enddate "$SRV/server.crt")"
    notify info "VPN server certificate renewed, valid until $(enddate "$SRV/server.crt")."
    cat "$SRV/server.crt" "$SRV/server.key" | bws_save vpn-server-cert "OpenVPN server certificate + key ($SERVER_DAYS days, auto-renewed)"
  fi
  # Once OPENBAO_DOMAIN has its Let's Encrypt certificate, certbot renews that one instead.
  if [[ "${VPN_OPENBAO:-yes}" == yes ]] && [[ -z "${OPENBAO_DOMAIN:-}" || ! -s /etc/stunnel/openbao-le/cert.pem ]] && { [[ $force == yes ]] || expires_soon "$STL/cert.pem" "$RENEW_DAYS"; }; then
    install -d -m 750 -o root -g stunnel4 "$STL"
    issue_server openbao "IP:$VPN_IP,DNS:openbao.vpn" "$STL/cert.pem" "$STL/key.pem" stunnel4
    systemctl try-restart stunnel@openbao
    ok "OpenBao TLS certificate renewed, valid until $(enddate "$STL/cert.pem")"
    notify info "OpenBao TLS certificate (VPN) renewed, valid until $(enddate "$STL/cert.pem")."
    cat "$STL/cert.pem" "$STL/key.pem" | bws_save vpn-openbao-tls "OpenBao TLS certificate + key for https://$VPN_IP:8443 ($SERVER_DAYS days, auto-renewed)"
  fi
}

add_client() { # name
  local n="$1"
  [[ "$n" != server && "$n" != openbao ]] || die "Reserved name."
  [[ ! -e "$EASYRSA_PKI/issued/$n.crt" ]] || die "$n already exists: use renew, or revoke it first."
  ersa build-client-full "$n" nopass
  install -d -m 700 -o "$OWNER" -g "$OWNER" "$OUT"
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
  chown "$OWNER:$OWNER" "$OUT/$n.ovpn"
  rm -f "$EASYRSA_PKI/private/$n.key"   # only the profile holds it now
  bws_save "vpn-client-$n.ovpn" "OpenVPN profile for device $n, valid until $(enddate "$EASYRSA_PKI/issued/$n.crt")" < "$OUT/$n.ovpn"
  echo "Profile: $OUT/$n.ovpn (valid until $(enddate "$EASYRSA_PKI/issued/$n.crt"))"
  notify info "VPN profile created for device **$n**."
  echo "Copy it to the device, then delete it here:  shred -u $OUT/$n.ovpn"
}

revoke_client() { # name
  local n="$1"
  [[ -e "$EASYRSA_PKI/issued/$n.crt" ]] || die "No device named $n."
  ersa revoke "$n"
  publish_crl
  rm -f "$OUT/$n.ovpn" "/root/vpn-clients/$n.ovpn"   # also the old place, from before ADMIN_USER
  echo "Revoked $n. Its profile no longer connects."
  notify warning "VPN device **$n** revoked: its profile no longer connects."
}

case "${1:-}" in
  add|renew|revoke|renew-server|maintain|refresh-crl|backup) ca_load ;;
esac
case "${1:-}" in
  add)    name_ok "${2:-}"; add_client "$2" ;;
  renew)  name_ok "${2:-}"; revoke_client "$2"; add_client "$2" ;;
  revoke) name_ok "${2:-}"; revoke_client "$2"; bws_forget "vpn-client-$2.ovpn" ;;
  list)
    echo "Devices:"
    awk -F'\t' '$1=="V" {sub(/.*CN=/,"",$6); print $6}' "$EASYRSA_PKI/index.txt" | grep -vxE 'server|openbao' |
      while read -r n; do printf '  %-24s valid until %s\n' "$n" "$(enddate "$EASYRSA_PKI/issued/$n.crt")"; done
    echo "Revoked:"; awk -F'\t' '$1=="R" {sub(/.*CN=/,"",$6); print "  "$6}' "$EASYRSA_PKI/index.txt"
    echo "Server certificate valid until  $(enddate "$SRV/server.crt")"
    [[ ! -s "$STL/cert.pem" ]] || echo "OpenBao TLS valid until         $(enddate "$STL/cert.pem")"
    echo "CA valid until                  $(enddate "$EASYRSA_PKI/ca.crt")"
    ;;
  renew-server) renew_server yes ;;
  maintain)     publish_crl; renew_server no ;;
  refresh-crl)  publish_crl ;;
  backup)
    cat "$EASYRSA_PKI/ca.crt" "$EASYRSA_PKI/private/ca.key" | bws_save vpn-ca \
      "VPN CA certificate + private key (10 years). Signs every VPN and OpenBao TLS certificate."
    bws_save vpn-tls-crypt-key "OpenVPN tls-crypt key (shared by the server and every profile)" < "$SRV/tls-crypt.key"
    cat "$SRV/server.crt" "$SRV/server.key" | bws_save vpn-server-cert "OpenVPN server certificate + key ($SERVER_DAYS days, auto-renewed)"
    [[ ! -s "$STL/cert.pem" ]] || cat "$STL/cert.pem" "$STL/key.pem" | \
      bws_save vpn-openbao-tls "OpenBao TLS certificate + key for https://$VPN_IP:8443 ($SERVER_DAYS days, auto-renewed)"
    ;;
  *) sed -n '2,9p' "$0"; exit 1 ;;
esac
