#!/usr/bin/env bash
# Removes the DNS-01 challenge records (_acme-challenge TXT) that certbot leaves in the OVH zones.
# Installed as /usr/local/sbin/acme-dns-cleanup by certbot_ovh_hooks (lib.sh) and run by the
# certbot post hook (/etc/letsencrypt/renewal-hooks/post/10-ovh-ini), after every certbot run
# and before the OVH keys are shredded:
#   acme-dns-cleanup /run/vps-setup/ovh.ini
#
# Why: certbot-dns-ovh's cleanup (lexicon) does not find the TXT record it created
# ("delete_records: []") and still reports success, so every issuance or renewal leaves one
# record per name behind. They are harmless but pile up. This deletes every TXT record whose
# sub-domain is _acme-challenge or _acme-challenge.<name>, in each zone the keys can manage, then
# refreshes those zones. certbot holds its lock while the post hook runs, so no challenge of this
# server is in progress. Do not use other ACME clients on these zones at the same time.
#
# The keys go to curl in a RAM config file, never on a command line. A failure is reported
# through vps-notify (warning) and never fails the certbot run.
set -Euo pipefail
umask 077
ini="${1:-/run/vps-setup/ovh.ini}"
[[ -s "$ini" ]] || { echo "acme-dns-cleanup: no OVH keys at $ini, nothing done"; exit 0; }

ak="" as="" ck="" ep="ovh-eu"
while IFS=' =' read -r k v; do
  case "$k" in
    dns_ovh_endpoint) ep="$v" ;; dns_ovh_application_key) ak="$v" ;;
    dns_ovh_application_secret) as="$v" ;; dns_ovh_consumer_key) ck="$v" ;;
  esac
done < "$ini"
[[ -n "$ak" && -n "$as" && -n "$ck" ]] || { echo "acme-dns-cleanup: incomplete keys in $ini" >&2; exit 0; }
case "$ep" in ovh-ca) host=ca.api.ovh.com ;; *) host=eu.api.ovh.com ;; esac

tmp="$(mktemp -d /run/vps-setup/acme-cleanup.XXXXXX)"
trap 'rm -rf -- "$tmp"' EXIT
# api <METHOD> <path>: signed OVH call; prints the body, fails on an HTTP error.
api() {
  local m="$1" url="https://$host/1.0$2" ts sig code
  ts="$(curl -fsS --max-time 20 "https://$host/1.0/auth/time")" || return 1
  sig="\$1\$$(printf '%s+%s+%s+%s+%s+%s' "$as" "$ck" "$m" "$url" "" "$ts" | sha1sum | awk '{print $1}')"
  printf 'url = "%s"\nheader = "X-Ovh-Application: %s"\nheader = "X-Ovh-Consumer: %s"\nheader = "X-Ovh-Timestamp: %s"\nheader = "X-Ovh-Signature: %s"\n' \
    "$url" "$ak" "$ck" "$ts" "$sig" > "$tmp/curl"
  code="$(curl -sS --max-time 30 -K "$tmp/curl" -X "$m" -o "$tmp/out" -w '%{http_code}')" || code=000
  rm -f -- "$tmp/curl"
  cat "$tmp/out" 2>/dev/null; rm -f -- "$tmp/out"
  [[ "$code" == 2?? ]]
}

deleted=0 failed=()
zones="$(api GET /domain/zone/ | jq -r '.[]?' 2>/dev/null)" || zones=""
for z in $zones; do
  [[ "$z" =~ ^[a-z0-9.-]+$ ]] || continue
  # Zones the keys have no rights on answer 403: skip them quietly.
  ids="$(api GET "/domain/zone/$z/record?fieldType=TXT" 2>/dev/null | jq -r '.[]?' 2>/dev/null)" || continue
  changed=no
  for id in $ids; do
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    sub="$(api GET "/domain/zone/$z/record/$id" | jq -r '.subDomain // empty' 2>/dev/null)" || continue
    [[ "$sub" == _acme-challenge || "$sub" == _acme-challenge.* ]] || continue
    if api DELETE "/domain/zone/$z/record/$id" >/dev/null; then
      deleted=$((deleted + 1)); changed=yes
    else
      failed+=("$sub.$z")
    fi
  done
  [[ "$changed" == no ]] || api POST "/domain/zone/$z/refresh" >/dev/null || failed+=("refresh of $z")
done

echo "acme-dns-cleanup: $deleted challenge record(s) removed"
if (( ${#failed[@]} )); then
  msg="certbot cleanup: could not remove ${failed[*]} from OVH DNS (DELETE right on /domain/zone/<zone>/* missing?). Harmless, but remove them by hand in the OVH zone."
  echo "acme-dns-cleanup: $msg" >&2
  command -v vps-notify >/dev/null && vps-notify warning "$msg" >/dev/null 2>&1 || true
fi
exit 0
