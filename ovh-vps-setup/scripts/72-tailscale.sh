#!/usr/bin/env bash
# Optional: join this server to your Tailscale network (tailnet). With TAILSCALE_OPENBAO=yes,
# OpenBao becomes reachable from the tailnet only, at https://<name>.<tailnet>.ts.net:<port>, with a
# certificate Tailscale provisions. OpenBao itself stays bound to 127.0.0.1: `tailscale serve`
# terminates TLS and proxies to it. Never exposed to the internet (Funnel is kept off).
# Skipped when TAILSCALE_ENABLED is not "yes".
source "$(dirname "$0")/lib.sh"; require_root; load_config
[[ "${TAILSCALE_ENABLED:-no}" == yes ]] || { info "TAILSCALE_ENABLED is not yes: skipping."; exit 0; }

PORT="${TAILSCALE_OPENBAO_PORT:-8200}"
[[ "$PORT" =~ ^[0-9]+$ ]] || die "TAILSCALE_OPENBAO_PORT must be a number."

# --- Install from Tailscale's apt repository ---------------------------------------------------
if ! command -v tailscale >/dev/null; then
  . /etc/os-release
  repo="https://pkgs.tailscale.com/stable/ubuntu"
  codename="$VERSION_CODENAME"
  if ! curl -fsSLI "$repo/$codename.tailscale-keyring.list" >/dev/null 2>&1; then
    warn "No Tailscale packages for Ubuntu $codename yet; using noble (24.04)."
    codename=noble
  fi
  install -d -m 0755 /usr/share/keyrings
  curl -fsSL "$repo/$codename.noarmor.gpg" -o /usr/share/keyrings/tailscale-archive-keyring.gpg
  curl -fsSL "$repo/$codename.tailscale-keyring.list" -o /etc/apt/sources.list.d/tailscale.list
  apt-get update -q
  apt_install tailscale
fi
systemctl enable --now tailscaled

# --- Log in (interactive URL: no auth key to handle or store) ------------------------------------
if ! tailscale status --json 2>/dev/null | jq -e '.BackendState == "Running"' >/dev/null; then
  warn "Open the login URL printed below in your browser and approve this server in your tailnet."
  tailscale up --hostname="${TAILSCALE_HOSTNAME:-$SERVER_HOSTNAME}"
fi
DNS="$(tailscale status --json | jq -r '.Self.DNSName' | sed 's/\.$//')"
ok "On the tailnet as $DNS ($(tailscale ip -4))"

# Direct peer-to-peer connections instead of relays (WireGuard, encrypted; not a service port).
ufw allow 41641/udp comment 'Tailscale'

# --- OpenBao over the tailnet -----------------------------------------------------------------------
tailscale funnel --https="$PORT" off >/dev/null 2>&1 || true   # never public
if [[ "${TAILSCALE_OPENBAO:-yes}" == yes ]]; then
  tailscale serve --bg --yes --https="$PORT" http://127.0.0.1:8200 \
    || die "tailscale serve failed. Enable MagicDNS and HTTPS Certificates in the Tailscale admin console (DNS page), then re-run."
  ok "OpenBao on the tailnet: https://$DNS:$PORT  (UI: /ui)"
  info "From a tailnet device: BAO_ADDR=https://$DNS:$PORT bao status"
else
  tailscale serve --https="$PORT" off >/dev/null 2>&1 || true
  info "TAILSCALE_OPENBAO=no: OpenBao stays local only."
fi
tailscale serve status
