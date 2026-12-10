#!/usr/bin/env bash
# Optional: Bitwarden Secrets Manager CLI (bws), so later steps store the secrets they generate
# in your Bitwarden SM project instead of printing them. Skipped when BWS_ENABLED is not "yes".
source "$(dirname "$0")/lib.sh"; require_root; load_config
bws_enabled || { info "BWS_ENABLED is not yes: secrets will be printed once for you to save."; exit 0; }

BWS_VERSION="2.1.0"   # pinned; bump on purpose (https://github.com/bitwarden/sdk-sm/releases)
case "$(uname -m)" in
  x86_64)  target="x86_64-unknown-linux-gnu" ;;
  aarch64) target="aarch64-unknown-linux-gnu" ;;
  *) die "No bws build for $(uname -m)" ;;
esac

if [[ "$(bws --version 2>/dev/null)" != "bws $BWS_VERSION" ]]; then
  base="https://github.com/bitwarden/sdk-sm/releases/download/bws-v$BWS_VERSION"
  zip="bws-$target-$BWS_VERSION.zip"
  d="$(mktemp -d)"; trap 'rm -rf -- "$d"' EXIT
  curl -fsSL -o "$d/$zip" "$base/$zip"
  curl -fsSL -o "$d/sums.txt" "$base/bws-sha256-checksums-$BWS_VERSION.txt"
  ( cd "$d" && grep " $zip\$" sums.txt | sha256sum -c - ) || die "bws checksum mismatch"
  unzip -q -o "$d/$zip" -d "$d"
  install -m 0755 "$d/bws" /usr/local/bin/bws
  ok "Installed $(bws --version)"
fi

# Root-only config dir for bws's own state (auth cache).
install -d -m 700 /root/.config/bws

bws_login
if [[ "${BWS_KEEP_TOKEN:-no}" == yes ]]; then
  if [[ ! -s "$BWS_KEPT_TOKEN" ]]; then
    install -d -m 700 "$(dirname "$BWS_KEPT_TOKEN")"
    install -m 600 "$BWS_RUN_TOKEN" "$BWS_KEPT_TOKEN"
  fi
  ok "Token kept in $BWS_KEPT_TOKEN (root only)."
else
  ok "Token kept in RAM only ($BWS_RUN_TOKEN) until reboot or bws-forget."
fi
write_file /usr/local/sbin/bws-forget 0750 <<'CONF' || (( $? == 1 ))
#!/bin/sh
# Remove the Bitwarden SM access token from this server. Revoke it in Bitwarden too.
rm -f /run/ovh-vps-setup/bws-token /run/ovh-vps-setup/bws-project-id /etc/bws/token
rm -rf /root/.config/bws/state
echo "Bitwarden SM token removed from this server. Revoke it in Bitwarden: Machine accounts > Access tokens."
CONF
ok "Bitwarden SM ready: secrets go to project $BWS_PROJECT_ID as '$(bws_key '<name>')'."
