#!/usr/bin/env bash
# Optional: reach OpenBao through the VPN at https://<OPENBAO_DOMAIN>:8443 with a Let's Encrypt
# certificate, instead of the VPN CA's certificate for 10.8.0.1. Skipped when OPENBAO_DOMAIN is empty.
#   - DNS: an A record OPENBAO_DOMAIN -> the VPN address (10.8.0.1), created or corrected here
#     through the OVH API (the same keys). It points to a private address, so the name only works
#     on the VPN; no port is opened on the internet.
#   - Certificate: certbot with the DNS-01 challenge through the OVH API (certbot-dns-ovh), so
#     Let's Encrypt never needs to reach this server. certbot's own timer renews it; a deploy hook
#     installs it for stunnel and restarts it.
#   - The OVH API keys come from the secrets session (12-collect.sh) or hidden prompts here; kept in OpenBao (vps-setup-skill/config/certbot),
#     plus Bitwarden SM when enabled. certbot gets them as a RAM-only file (/run/vps-setup/ovh.ini)
#     that a pre-hook writes and a post-hook shreds around each renewal.
#   - Wrong or too narrow keys (certbot: 403 Forbidden): make new ones, then run this script with
#     --new-keys to type them again; that replaces the stored ones.
source "$(dirname "$0")/lib.sh"; require_root; load_config
NEW_KEYS=no
case "${1:-}" in --new-keys) NEW_KEYS=yes ;; "") ;; *) die "Unknown argument: $1 (only --new-keys)." ;; esac
[[ -n "${OPENBAO_DOMAIN:-}" ]] || { info "OPENBAO_DOMAIN is empty: skipping."; exit 0; }
[[ "${VPN_ENABLED:-no}" == yes && "${VPN_OPENBAO:-yes}" == yes ]] \
  || die "OPENBAO_DOMAIN needs VPN_ENABLED=yes and VPN_OPENBAO=yes (OpenBao is only served on the VPN)."
[[ "$OPENBAO_DOMAIN" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]] || die "OPENBAO_DOMAIN is not a valid host name."
source /etc/openvpn/vpn.env 2>/dev/null || die "Run 72-vpn.sh first."
ZONE="${OPENBAO_DNS_ZONE:-$(awk -F. '{print $(NF-1)"."$NF}' <<<"$OPENBAO_DOMAIN")}"
ENDPOINT="${OVH_API_ENDPOINT:-ovh-eu}"
INI="$OB_RUN/ovh.ini"
LE_DIR=/etc/stunnel/openbao-le

apt_install certbot python3-certbot-dns-ovh

# --- OVH API credentials: hidden prompts -> OpenBao (config/certbot) -------------------------------
ob_job_token certbot
OLD=/etc/letsencrypt/ovh.ini   # earlier versions kept the keys here
if [[ -s "$OLD" ]] && ! ob_get certbot ovh_ini >/dev/null 2>&1; then
  jq -Rs '{ovh_ini: .}' < "$OLD" | ob_put certbot
fi
if [[ $NEW_KEYS == no ]] && ini="$(collected ovh_ini)"; then   # typed and checked in 12-collect.sh
  jq -Rs '{ovh_ini: .}' <<<"$ini" | ob_put certbot; unset ini
  ok "OVH API keys stored in OpenBao ($OB_MOUNT/config/certbot)."
  if bws_enabled; then
    ( bws_login ) && ob_get certbot ovh_ini | bws_put "$(bws_key ovh-dns-api)" \
      "OVH API keys for certbot DNS-01 on $ZONE (certbot-dns-ovh ini file)" \
      || warn "OVH API keys not saved to Bitwarden SM."
  fi
elif [[ $NEW_KEYS == yes ]] || ! ob_get certbot ovh_ini >/dev/null 2>&1; then
  info "OVH API keys for the DNS challenge (see SKILL.md section 8 for the minimal rights)."
  read -rsp "OVH application key (hidden): " ak; echo
  read -rsp "OVH application secret (hidden): " as; echo
  read -rsp "OVH consumer key (hidden): " ck; echo
  [[ -n "$ak" && -n "$as" && -n "$ck" ]] || die "All three OVH keys are needed."
  printf 'dns_ovh_endpoint = %s\ndns_ovh_application_key = %s\ndns_ovh_application_secret = %s\ndns_ovh_consumer_key = %s\n' \
    "$ENDPOINT" "$ak" "$as" "$ck" | jq -Rs '{ovh_ini: .}' | ob_put certbot
  unset ak as ck
  ok "OVH API keys stored in OpenBao ($OB_MOUNT/config/certbot)."
  if bws_enabled; then
    ( bws_login ) && ob_get certbot ovh_ini | bws_put "$(bws_key ovh-dns-api)" \
      "OVH API keys for certbot DNS-01 on $ZONE (certbot-dns-ovh ini file)" \
      || warn "OVH API keys not saved to Bitwarden SM."
  fi
fi
[[ ! -e "$OLD" ]] || shred -u "$OLD"
collect_forget ovh_ini

# --- DNS record OPENBAO_DOMAIN -> VPN_IP, through the OVH API -------------------------------------
# Only the record named by OPENBAO_DOMAIN is created or corrected; nothing else in the zone changes.
SUB="${OPENBAO_DOMAIN%.$ZONE}"
ovh_keys_from_ini <<<"$(ob_get certbot ovh_ini)" || die "Cannot read the OVH keys back from OpenBao."
if ! ids="$(ovh_api GET "/domain/zone/$ZONE/record?fieldType=A&subDomain=$SUB")"; then
  warn "OVH API refused to list the zone's records: $(jq -r '.message // empty' <<<"$ids" 2>/dev/null)"
  warn "Set it by hand: OVH control panel > $ZONE > DNS zone > A: sub-domain '$SUB' (only that), target $VPN_IP"
else
  changed=no; n="$(jq 'length' <<<"$ids")"
  if (( n == 0 )); then
    ovh_api POST "/domain/zone/$ZONE/record" \
      "$(jq -cn --arg s "$SUB" --arg t "$VPN_IP" '{fieldType: "A", subDomain: $s, target: $t, ttl: 300}')" >/dev/null \
      || die "Could not create the A record $OPENBAO_DOMAIN at OVH."
    changed=yes; ok "DNS: created $OPENBAO_DOMAIN -> $VPN_IP"
  else
    for id in $(jq -r '.[]' <<<"$ids"); do
      tgt="$(ovh_api GET "/domain/zone/$ZONE/record/$id" | jq -r '.target')"
      if [[ "$tgt" != "$VPN_IP" ]]; then
        ovh_api PUT "/domain/zone/$ZONE/record/$id" "$(jq -cn --arg t "$VPN_IP" '{target: $t}')" >/dev/null \
          || die "Could not correct the A record $OPENBAO_DOMAIN ($tgt) at OVH."
        changed=yes; ok "DNS: corrected $OPENBAO_DOMAIN: $tgt -> $VPN_IP"
      fi
    done
    [[ $changed == yes ]] || ok "DNS: $OPENBAO_DOMAIN -> $VPN_IP already set"
  fi
  [[ $changed == no ]] || ovh_api POST "/domain/zone/$ZONE/refresh" >/dev/null || warn "OVH zone refresh failed; it applies at the next refresh."
  # The mistake of the first install: the full name typed as sub-domain ("vault.example.com.example.com").
  if dbl="$(ovh_api GET "/domain/zone/$ZONE/record?subDomain=$OPENBAO_DOMAIN")" && [[ "$(jq 'length' <<<"$dbl")" != 0 ]]; then
    warn "A stray record $OPENBAO_DOMAIN.$ZONE exists (sub-domain typed with the domain). Delete it in the OVH control panel."
  fi
fi
unset OVH_AK OVH_AS OVH_CK

# certbot hooks: the key file exists in RAM only while certbot renews.
write_file /etc/letsencrypt/renewal-hooks/pre/10-ovh-ini 0750 <<'CONF' || (( $? == 1 ))
#!/bin/sh
# Fetch the OVH API keys from OpenBao into RAM for this renewal (vps-setup-skill/config/certbot).
set -eu
install -d -m 700 /run/vps-setup
umask 077
BAO_TOKEN="$(cat /etc/vps-setup/tokens/certbot)" BAO_ADDR=http://127.0.0.1:8200
export BAO_TOKEN BAO_ADDR
docker exec -e BAO_TOKEN -e BAO_ADDR openbao bao kv get -mount=vps-setup-skill -field=ovh_ini config/certbot \
  > /run/vps-setup/ovh.ini
docker exec -e BAO_TOKEN -e BAO_ADDR openbao bao token renew >/dev/null 2>&1 || true
CONF
write_file /etc/letsencrypt/renewal-hooks/post/10-ovh-ini 0750 <<'CONF' || (( $? == 1 ))
#!/bin/sh
# Remove the OVH API keys from RAM after the renewal.
[ ! -e /run/vps-setup/ovh.ini ] || shred -u /run/vps-setup/ovh.ini
CONF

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
end="\$(openssl x509 -in $LE_DIR/cert.pem -noout -enddate | cut -d= -f2)"
command -v vps-notify >/dev/null 2>&1 && vps-notify info "Let's Encrypt certificate for $OPENBAO_DOMAIN renewed, valid until \$end." >/dev/null 2>&1 || true
CONF

# --- Certificate --------------------------------------------------------------------------------------
if [[ ! -s "/etc/letsencrypt/live/$OPENBAO_DOMAIN/fullchain.pem" ]]; then
  /etc/letsencrypt/renewal-hooks/pre/10-ovh-ini
  # No account email: Let's Encrypt stopped expiry mails in June 2025; with Discord alerts on,
  # vps-notify reports renewals and certbot failures. A LE_EMAIL in an older config.env is ignored.
  certbot certonly --non-interactive --agree-tos --register-unsafely-without-email \
    --authenticator dns-ovh --dns-ovh-credentials "$INI" --dns-ovh-propagation-seconds 60 \
    --key-type ecdsa -d "$OPENBAO_DOMAIN" --deploy-hook /usr/local/sbin/openbao-tls-deploy \
    || { /etc/letsencrypt/renewal-hooks/post/10-ovh-ini; die "certbot failed. On '403 Forbidden': the OVH keys lack a right (SKILL.md section 8, GET /domain/zone/ included); make new keys and rerun: $0 --new-keys. Log: /var/log/letsencrypt/letsencrypt.log"; }
  /etc/letsencrypt/renewal-hooks/post/10-ovh-ini
fi
# Older certificates of this skill pointed at /etc/letsencrypt/ovh.ini: use the RAM path.
sed -i "s#^dns_ovh_credentials = .*#dns_ovh_credentials = $INI#" "/etc/letsencrypt/renewal/$OPENBAO_DOMAIN.conf" 2>/dev/null || true
/usr/local/sbin/openbao-tls-deploy
systemctl enable --now certbot.timer

# --- Point stunnel at the Let's Encrypt certificate --------------------------------------------
sed -i "s#^cert = .*#cert = $LE_DIR/cert.pem#; s#^key  = .*#key  = $LE_DIR/key.pem#" /etc/stunnel/openbao.conf
systemctl restart stunnel@openbao   # 72-vpn.sh keeps these paths on later runs
/etc/letsencrypt/renewal-hooks/pre/10-ovh-ini
certbot renew --dry-run --cert-name "$OPENBAO_DOMAIN" >/dev/null 2>&1 \
  && ok "Renewal dry run passed" || {
    # With --new-keys this dry run is the only test of the new keys when a certificate exists.
    [[ $NEW_KEYS == yes ]] && { /etc/letsencrypt/renewal-hooks/post/10-ovh-ini; die "certbot renew --dry-run failed with the new OVH keys: check their rights (SKILL.md section 8) and rerun with --new-keys. Log: /var/log/letsencrypt/letsencrypt.log"; }
    warn "certbot renew --dry-run failed: check before the certificate expires."; }
/etc/letsencrypt/renewal-hooks/post/10-ovh-ini
ok "OpenBao on the VPN: https://$OPENBAO_DOMAIN:8443 (Let's Encrypt, renewed by certbot.timer)"
