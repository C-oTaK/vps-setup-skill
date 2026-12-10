#!/usr/bin/env bash
# Optional: reach OpenBao through the VPN at https://<OPENBAO_DOMAIN>:8443 with a Let's Encrypt
# certificate, instead of the VPN CA's certificate for 10.8.0.1. Skipped when OPENBAO_DOMAIN is empty.
#   - DNS: an A record OPENBAO_DOMAIN -> the VPN address (10.8.0.1), set by you at OVH. It points
#     to a private address, so the name only works on the VPN; no port is opened on the internet.
#   - Certificate: certbot with the DNS-01 challenge through the OVH API (certbot-dns-ovh), so
#     Let's Encrypt never needs to reach this server. certbot's own timer renews it; a deploy hook
#     installs it for stunnel and restarts it.
#   - The OVH API keys are typed at hidden prompts, kept in /etc/letsencrypt/ovh.ini (root, 0600)
#     and saved to Bitwarden SM when enabled.
source "$(dirname "$0")/lib.sh"; require_root; load_config
[[ -n "${OPENBAO_DOMAIN:-}" ]] || { info "OPENBAO_DOMAIN is empty: skipping."; exit 0; }
[[ "${VPN_ENABLED:-no}" == yes && "${VPN_OPENBAO:-yes}" == yes ]] \
  || die "OPENBAO_DOMAIN needs VPN_ENABLED=yes and VPN_OPENBAO=yes (OpenBao is only served on the VPN)."
[[ "$OPENBAO_DOMAIN" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]] || die "OPENBAO_DOMAIN is not a valid host name."
source /etc/openvpn/vpn.env 2>/dev/null || die "Run 72-vpn.sh first."
ZONE="${OPENBAO_DNS_ZONE:-$(awk -F. '{print $(NF-1)"."$NF}' <<<"$OPENBAO_DOMAIN")}"
ENDPOINT="${OVH_API_ENDPOINT:-ovh-eu}"
INI=/etc/letsencrypt/ovh.ini
LE_DIR=/etc/stunnel/openbao-le

apt_install certbot python3-certbot-dns-ovh

# --- DNS record check (you create it in the OVH control panel) -----------------------------------
got="$(getent ahostsv4 "$OPENBAO_DOMAIN" | awk '{print $1; exit}' || true)"
if [[ "$got" != "$VPN_IP" ]]; then
  warn "$OPENBAO_DOMAIN resolves to '${got:-nothing}', expected $VPN_IP."
  warn "OVH control panel > Domains > $ZONE > DNS zone > Add an entry > A: ${OPENBAO_DOMAIN%.$ZONE} -> $VPN_IP"
  warn "Continuing: the certificate does not depend on it, only your devices do."
fi

# --- OVH API credentials (hidden prompts, root-only file) ------------------------------------------
if [[ ! -s "$INI" ]]; then
  info "OVH API keys for the DNS challenge (see SKILL.md section 8 for the minimal rights)."
  read -rsp "OVH application key (hidden): " ak; echo
  read -rsp "OVH application secret (hidden): " as; echo
  read -rsp "OVH consumer key (hidden): " ck; echo
  [[ -n "$ak" && -n "$as" && -n "$ck" ]] || die "All three OVH keys are needed."
  install -d -m 700 /etc/letsencrypt
  ( umask 077; cat > "$INI" <<CONF
dns_ovh_endpoint = $ENDPOINT
dns_ovh_application_key = $ak
dns_ovh_application_secret = $as
dns_ovh_consumer_key = $ck
CONF
  )
  unset ak as ck
  if bws_enabled; then
    ( bws_login ) && bws_put "$(bws_key ovh-dns-api)" \
      "OVH API keys for certbot DNS-01 on $ZONE (certbot-dns-ovh ini file)" < "$INI" \
      || warn "OVH API keys not saved to Bitwarden SM."
  fi
fi
chmod 600 "$INI"

# --- Deploy hook: hand the certificate to stunnel -------------------------------------------------
write_file /usr/local/sbin/openbao-tls-deploy 0750 <<CONF || (( $? == 1 ))
#!/bin/sh
# certbot deploy hook (also run once by 73-openbao-domain.sh): install the Let's Encrypt
# certificate for $OPENBAO_DOMAIN for stunnel and restart it.
set -eu
src=/etc/letsencrypt/live/$OPENBAO_DOMAIN
install -d -m 750 -o root -g stunnel4 $LE_DIR
install -m 0644 "\$src/fullchain.pem" $LE_DIR/cert.pem
install -m 0640 -g stunnel4 "\$src/privkey.pem" $LE_DIR/key.pem
systemctl try-restart stunnel@openbao
CONF

# --- Certificate --------------------------------------------------------------------------------------
if [[ ! -s "/etc/letsencrypt/live/$OPENBAO_DOMAIN/fullchain.pem" ]]; then
  email=(--register-unsafely-without-email)
  [[ -z "${LE_EMAIL:-}" ]] || email=(-m "$LE_EMAIL")
  certbot certonly --non-interactive --agree-tos "${email[@]}" \
    --authenticator dns-ovh --dns-ovh-credentials "$INI" --dns-ovh-propagation-seconds 60 \
    --key-type ecdsa -d "$OPENBAO_DOMAIN" --deploy-hook /usr/local/sbin/openbao-tls-deploy \
    || die "certbot failed. Check the OVH API rights (SKILL.md section 8) and /var/log/letsencrypt/letsencrypt.log."
fi
/usr/local/sbin/openbao-tls-deploy
systemctl enable --now certbot.timer

# --- Point stunnel at the Let's Encrypt certificate --------------------------------------------
sed -i "s#^cert = .*#cert = $LE_DIR/cert.pem#; s#^key  = .*#key  = $LE_DIR/key.pem#" /etc/stunnel/openbao.conf
systemctl restart stunnel@openbao   # 72-vpn.sh keeps these paths on later runs
certbot renew --dry-run --cert-name "$OPENBAO_DOMAIN" >/dev/null 2>&1 \
  && ok "Renewal dry run passed" || warn "certbot renew --dry-run failed: check before the certificate expires."
ok "OpenBao on the VPN: https://$OPENBAO_DOMAIN:8443 (Let's Encrypt, renewed by certbot.timer)"
