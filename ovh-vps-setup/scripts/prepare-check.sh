#!/usr/bin/env bash
# Checks that everything the install needs is ready, before anything changes on the server.
# Runs on your computer (Linux, WSL on Windows, or macOS; bash 3.2+) or on the VPS. Read-only: it never writes to
# OVH, Google, Discord or Bitwarden, and it never prints a secret.
#
#   prepare-check.sh [--config FILE] [--host IP] [--user ubuntu] [--ubuntu 26.04] [--arch x86_64]
#                    [--ovh] [--google] [--discord] [--bws] [--all]
#
# Without flags it checks config.env, the download sources the install uses and the DNS record.
# Each secret flag asks for that secret at a hidden prompt and tests it against the real service:
#   --ovh      OVH API keys: rights read back from OVH, zone reachable
#   --google   your Google OAuth client + `rclone authorize` token: Drive answers (needs rclone)
#   --discord  Discord webhook URL(s): the webhook exists
#   --bws      Bitwarden SM access token: the project is visible (needs bws)
#   --all      all four (each skipped when its feature is off in config.env)
# --host checks that the new VPS answers on SSH with your key and that the login has sudo.
# Exit code: 0 when nothing failed (warnings allowed), 1 otherwise. See PREPARE.md.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CONFIG="$HERE/../config.env"; HOST=""; HOST_USER="ubuntu"; UBUNTU=""; ARCH=""
DO_OVH=no; DO_GOOGLE=no; DO_DISCORD=no; DO_BWS=no
while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) CONFIG="$2"; shift 2 ;;
    --host)   HOST="$2"; shift 2 ;;
    --user)   HOST_USER="$2"; shift 2 ;;
    --ubuntu) UBUNTU="$2"; shift 2 ;;
    --arch)   ARCH="$2"; shift 2 ;;
    --ovh) DO_OVH=yes; shift ;;
    --google) DO_GOOGLE=yes; shift ;;
    --discord) DO_DISCORD=yes; shift ;;
    --bws) DO_BWS=yes; shift ;;
    --all) DO_OVH=yes; DO_GOOGLE=yes; DO_DISCORD=yes; DO_BWS=yes; shift ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "Unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
done

if [[ -t 1 ]]; then R=$'\033[0;31m'; G=$'\033[0;32m'; Y=$'\033[1;33m'; B=$'\033[0;34m'; N=$'\033[0m'; else R=; G=; Y=; B=; N=; fi
NPASS=0; NWARN=0; NFAIL=0
pass()    { echo "${G}[PASS]${N} $*"; NPASS=$((NPASS+1)); }
warn()    { echo "${Y}[WARN]${N} $*"; NWARN=$((NWARN+1)); }
fail()    { echo "${R}[FAIL]${N} $*"; NFAIL=$((NFAIL+1)); }
info()    { echo "${B}[INFO]${N} $*"; }
section() { echo; echo "${B}== $* ==${N}"; }
have()    { command -v "$1" >/dev/null 2>&1; }

# Secrets live in shell variables and in files under a private temp dir, removed on exit.
TMP="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/prepare-check.XXXXXX")" || { echo "mktemp failed" >&2; exit 1; }
cleanup() {
  if have shred; then find "$TMP" -type f -exec shred -u {} + 2>/dev/null; fi
  rm -rf "$TMP"
}
trap cleanup EXIT
# Ctrl+C stops the check at once (a trap that only cleaned up would let it carry on).
trap 'echo; echo "Stopped." >&2; exit 130' INT TERM

ask_secret() { # ask_secret VAR "prompt": hidden, from the terminal, never echoed
  local v=""
  IFS= read -rsp "$2 (hidden): " v </dev/tty; echo >/dev/tty
  printf -v "$1" '%s' "$v"
}
# curl whose URL and headers stay out of the process list (a webhook URL is a secret).
# curl_k <file-with-curl-config-lines> [extra curl args]
curl_k() { local f="$1"; shift; curl -sS --max-time 20 -K "$f" "$@"; }
kv_line() { # curl config line, quoting " and \ for the config syntax
  local v="$2"; v="${v//\\/\\\\}"; v="${v//\"/\\\"}"; printf '%s = "%s"\n' "$1" "$v"
}

# --- config.env ----------------------------------------------------------------------------------
section "config.env"
if [[ ! -f "$CONFIG" ]]; then
  fail "No config file at $CONFIG. Copy config.env.example to config.env (or pass --config FILE)."
  echo; echo "${R}Stopped: nothing else can be checked without config.env.${N}"; exit 1
fi
CONFIG="$(cd "$(dirname "$CONFIG")" && pwd)/$(basename "$CONFIG")"
info "Using $CONFIG"
perm="$(stat -c %a "$CONFIG" 2>/dev/null || stat -f %Lp "$CONFIG" 2>/dev/null || echo '?')"
[[ "$perm" == 600 || "$perm" == 400 ]] && pass "config.env is private (mode $perm)" \
  || warn "config.env has mode $perm: run  chmod 600 '$CONFIG'"
if ! bash -n "$CONFIG" 2>"$TMP/syntax"; then
  fail "config.env has a syntax error: $(head -1 "$TMP/syntax")"; exit 1
fi
set -a
# shellcheck disable=SC1090
source "$CONFIG"
set +a

yesno() { # yesno NAME default
  local v; eval "v=\${$1:-$2}"
  [[ "$v" == yes || "$v" == no ]] || { fail "$1 must be yes or no (is '$v')."; return; }
  eval "$1=\$v"
}
for k in OPENBAO_AUTO_UNSEAL:yes VPN_ENABLED:no VPN_OPENBAO:yes BWS_ENABLED:no NOTIFY_ENABLED:no \
         OPEN_WEB_PORTS:no ROOT_SSH_LOGIN:no BWS_KEEP_TOKEN:no TRIM_SERVICES:yes; do
  yesno "${k%%:*}" "${k#*:}"
done

if [[ -n "${SERVER_HOSTNAME:-}" ]]; then
  [[ "$SERVER_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]] \
    && pass "SERVER_HOSTNAME=$SERVER_HOSTNAME" || fail "SERVER_HOSTNAME must be lowercase letters, digits, hyphens and dots."
else
  info "SERVER_HOSTNAME is empty: the server keeps OVH's vps-xxxxxxxx name."
fi

pk="${ADMIN_SSH_PUBKEY:-}"
if [[ ! "$pk" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp[0-9]+)\ AAAA ]]; then
  fail "ADMIN_SSH_PUBKEY is not a public key. Paste the whole line of  cat ~/.ssh/id_ed25519.pub"
elif [[ "$pk" == *"BEGIN"* || "$pk" == *PRIVATE* ]]; then
  fail "ADMIN_SSH_PUBKEY looks like a PRIVATE key. Remove it from the file now; use the .pub file."
elif have ssh-keygen; then
  printf '%s\n' "$pk" > "$TMP/pub"
  if fp="$(ssh-keygen -lf "$TMP/pub" 2>/dev/null)"; then pass "ADMIN_SSH_PUBKEY: $fp"
  else fail "ADMIN_SSH_PUBKEY does not parse as a key (cut while copying?)."; fi
  for f in ~/.ssh/id_ed25519.pub ~/.ssh/id_ecdsa.pub ~/.ssh/id_rsa.pub; do
    [[ -f "$f" ]] || continue
    if [[ "$(awk '{print $2}' "$f")" == "$(awk '{print $2}' "$TMP/pub")" ]]; then
      pass "It matches this computer's key $f"; break
    fi
  done
else
  pass "ADMIN_SSH_PUBKEY looks like a public key"
fi

if [[ -n "${ADMIN_USER:-}" ]]; then
  if [[ ! "$ADMIN_USER" =~ ^[a-z][a-z0-9-]{0,31}$ ]]; then fail "ADMIN_USER must be lowercase letters, digits and hyphens."
  elif [[ "$ADMIN_USER" == root || "$ADMIN_USER" == ubuntu || "$ADMIN_USER" == "${CLAUDE_USER:-claude}" ]]; then
    fail "ADMIN_USER must differ from root, ubuntu and CLAUDE_USER."
  else pass "ADMIN_USER=$ADMIN_USER"; fi
else
  warn "ADMIN_USER is empty: you would log in as root. A personal login is recommended."
fi

p="${SSH_PORT:-}"
if [[ ! "$p" =~ ^[0-9]+$ ]] || ! (( p == 22 || (p >= 1024 && p <= 65535) )); then
  fail "SSH_PORT must be 22 or 1024-65535 (is '$p')."
elif [[ "$p" == 22 || "$p" == 2222 || "$p" == 2022 || "$p" == 8022 ]]; then
  warn "SSH_PORT=$p is a port scanners try first. Pick another high port."
else
  pass "SSH_PORT=$p"
fi

VPN_IP=""
if [[ "$VPN_ENABLED" == yes ]]; then
  if [[ "${VPN_SUBNET:-10.8.0.0}" =~ ^10\.[0-9]+\.[0-9]+\.0$ ]]; then
    VPN_IP="${VPN_SUBNET:-10.8.0.0}"; VPN_IP="${VPN_IP%.0}.1"; pass "VPN on, server address $VPN_IP"
  else fail "VPN_SUBNET must look like 10.x.y.0."; fi
  [[ "${VPN_PROTO:-udp}" == udp || "${VPN_PROTO:-udp}" == tcp ]] || fail "VPN_PROTO must be udp or tcp."
fi

DOMAIN="${OPENBAO_DOMAIN:-}"; ZONE=""
if [[ -n "$DOMAIN" ]]; then
  ZONE="${OPENBAO_DNS_ZONE:-$(awk -F. '{print $(NF-1)"."$NF}' <<<"$DOMAIN")}"
  if [[ ! "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]]; then
    fail "OPENBAO_DOMAIN '$DOMAIN' is not a valid host name (lowercase, no https://, no trailing dot)."
  elif [[ "$DOMAIN" == "$ZONE" ]]; then
    fail "OPENBAO_DOMAIN is the bare zone $ZONE. Use a sub-domain, e.g. vault.$ZONE"
  elif [[ "${DOMAIN%.$ZONE}" == "$ZONE" || "${DOMAIN%.$ZONE}" == *".$ZONE" ]]; then
    fail "OPENBAO_DOMAIN '$DOMAIN' repeats the domain. It should be like vault.$ZONE"
  elif [[ "$DOMAIN" != *".$ZONE" ]]; then
    fail "OPENBAO_DOMAIN '$DOMAIN' is not inside OPENBAO_DNS_ZONE '$ZONE'."
  else
    pass "OPENBAO_DOMAIN=$DOMAIN (zone $ZONE, record name '${DOMAIN%.$ZONE}')"
  fi
  if [[ -z "${OPENBAO_DNS_ZONE:-}" && "$ZONE" =~ ^(co|com|org|net|ac|gov|edu)\.[a-z]{2}$ ]]; then
    warn "The zone was guessed as $ZONE, which looks like a public suffix. Set OPENBAO_DNS_ZONE."
  fi
  [[ "$VPN_ENABLED" == yes && "$VPN_OPENBAO" == yes ]] \
    || fail "OPENBAO_DOMAIN needs VPN_ENABLED=yes and VPN_OPENBAO=yes (OpenBao is only served on the VPN)."
  [[ "${OVH_API_ENDPOINT:-ovh-eu}" == ovh-eu || "${OVH_API_ENDPOINT:-ovh-eu}" == ovh-ca ]] \
    || fail "OVH_API_ENDPOINT must be ovh-eu or ovh-ca."
fi

if [[ "$NOTIFY_ENABLED" == yes ]]; then
  pass "Discord alerts on (webhooks are typed at a hidden prompt or kept in config.env part 2)"
fi
[[ "${OPENBAO_VERSION:-latest}" == latest ]] && warn "OPENBAO_VERSION=latest: pin a version so a restore uses the same one."
if [[ -n "${BACKUP_RCLONE_REMOTE:-}" ]]; then
  [[ "$BACKUP_RCLONE_REMOTE" == *:* ]] && pass "Offsite backup to $BACKUP_RCLONE_REMOTE" \
    || fail "BACKUP_RCLONE_REMOTE must be <remote>:<folder>, e.g. gdrive-crypt:openbao"
else
  warn "BACKUP_RCLONE_REMOTE is empty: backups stay on the server only."
fi

# --- download sources ------------------------------------------------------------------------------
section "Download sources the install uses"
CODENAME=""
# On the VPS (the skill lives in /opt/vps-setup-skill) check its own release; elsewhere --ubuntu.
if [[ -z "$UBUNTU" && "$HERE" == /opt/vps-setup-skill/* && -r /etc/os-release ]]; then
  CODENAME="$(. /etc/os-release; echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")"; ARCH="${ARCH:-$(uname -m)}"
else
  case "${UBUNTU:-26.04}" in 24.04) CODENAME=noble ;; 26.04) CODENAME=resolute ;;
    *) warn "Unknown Ubuntu version '$UBUNTU': Docker repo not checked." ;; esac
fi
ARCH="${ARCH:-x86_64}"
head_ok() { curl -fsSIL --max-time 20 -o /dev/null "$1"; }
if ! have curl; then
  fail "curl is missing: cannot check downloads."
else
  if [[ -n "$CODENAME" ]]; then
    head_ok "https://download.docker.com/linux/ubuntu/dists/$CODENAME/Release" \
      && pass "Docker has packages for Ubuntu $CODENAME" \
      || fail "Docker has no packages for Ubuntu $CODENAME yet: order the VPS with Ubuntu 24.04."
  fi
  repo="https://github.com/conda-forge/miniforge"
  v="$(curl -fsSLI --max-time 20 -o /dev/null -w '%{url_effective}' "$repo/releases/latest" 2>/dev/null)"; v="${v##*/}"
  if [[ "$v" =~ ^[0-9][0-9A-Za-z.-]*$ ]]; then
    f="Miniforge3-$v-Linux-$ARCH.sh"
    if head_ok "$repo/releases/download/$v/$f" && head_ok "$repo/releases/download/$v/$f.sha256"; then
      pass "Miniforge $v installer and checksum for $ARCH"
    else fail "Miniforge $v: installer or .sha256 missing for $ARCH."; fi
  else
    fail "Cannot resolve the latest Miniforge release from GitHub."
  fi
  ov="${OPENBAO_VERSION:-latest}"
  if have jq; then
    if curl -fsS --max-time 20 "https://hub.docker.com/v2/repositories/openbao/openbao/tags/$ov" 2>/dev/null | jq -e '.name' >/dev/null 2>&1; then
      pass "OpenBao image openbao/openbao:$ov exists"
    else fail "OpenBao image openbao/openbao:$ov not found on Docker Hub (check OPENBAO_VERSION)."; fi
  else
    info "jq missing: OpenBao image tag not checked."
  fi
  if [[ "$BWS_ENABLED" == yes ]]; then
    bv="$(sed -n 's/^BWS_VERSION="\([^"]*\)".*/\1/p' "$HERE/15-bws.sh" 2>/dev/null)"
    [[ -z "$bv" ]] || { head_ok "https://github.com/bitwarden/sdk-sm/releases/download/bws-v$bv/bws-sha256-checksums-$bv.txt" \
      && pass "bws $bv release found" || fail "bws $bv release not found on GitHub."; }
  fi
fi

# --- DNS -----------------------------------------------------------------------------------------
if [[ -n "$DOMAIN" && -n "$ZONE" ]]; then
  section "DNS for $DOMAIN"
  if ! have dig; then
    warn "dig is missing (Linux: apt install dnsutils): DNS not checked."
  else
    ns="$(dig +short NS "$ZONE" 2>/dev/null | head -1)"
    if [[ -z "$ns" ]]; then
      fail "No name servers found for zone $ZONE. Is the domain registered, and the zone right?"
    else
      auth="$(dig +short A "$DOMAIN" @"$ns" 2>/dev/null | tail -1)"
      want="${VPN_IP:-10.8.0.1}"
      if [[ -z "$auth" ]]; then
        warn "No A record for $DOMAIN yet on $ns. At OVH: zone $ZONE > Add an entry > A, sub-domain '${DOMAIN%.$ZONE}' (only that part), target $want."
      elif [[ "$auth" == "$want" ]]; then
        pass "$DOMAIN -> $auth on the zone's own server ($ns)"
      else
        fail "$DOMAIN -> $auth on $ns, expected $want (the VPN address, not the VPS public IP)."
      fi
      dbl="$(dig +short A "$DOMAIN.$ZONE" @"$ns" 2>/dev/null | tail -1)"
      [[ -z "$dbl" ]] || warn "A stray record $DOMAIN.$ZONE exists (sub-domain typed with the domain). Delete it at OVH."
      loc="$(dig +short A "$DOMAIN" 2>/dev/null | tail -1)"
      if [[ -n "$auth" && "$loc" != "$auth" ]]; then
        warn "Your resolver still answers '${loc:-nothing}' (cached, or hides private addresses). It clears with time; the install does not depend on it."
      fi
    fi
  fi
fi

# --- OVH API keys --------------------------------------------------------------------------------
ovh_host() { [[ "${OVH_API_ENDPOINT:-ovh-eu}" == ovh-ca ]] && echo ca.api.ovh.com || echo eu.api.ovh.com; }
ovh_rights() { # the rights the install needs, one "METHOD PATH" per line
  echo "GET /domain/zone/"
  for m in GET POST PUT DELETE; do echo "$m /domain/zone/$ZONE/*"; done
}
ovh_token_url() {
  # Plus GET /auth/currentCredential, so these checks can read the keys' rights back.
  local q="GET=/auth/currentCredential" m pth
  while read -r m pth; do q="$q&$m=$pth"; done < <(ovh_rights)
  echo "https://$(ovh_host)/createToken/?$q"
}
sha1hex() { if have openssl; then openssl dgst -sha1 | awk '{print $NF}'; else shasum -a 1 | awk '{print $1}'; fi; }
ovh_get() { # ovh_get PATH -> body on stdout, HTTP code in $TMP/ovh.code. Keys in AK/AS/CK.
  local url ts sig cfg="$TMP/ovh.curl"
  url="https://$(ovh_host)/1.0$1"
  rm -f "$TMP/ovh.code" "$TMP/ovh.body"   # a failed call must not leave the previous answer
  ts="$(curl -fsS --max-time 20 "https://$(ovh_host)/1.0/auth/time")" || return 1
  sig="\$1\$$(printf '%s+%s+GET+%s++%s' "$AS" "$CK" "$url" "$ts" | sha1hex)"
  { kv_line url "$url"
    kv_line header "X-Ovh-Application: $AK"; kv_line header "X-Ovh-Consumer: $CK"
    kv_line header "X-Ovh-Timestamp: $ts";   kv_line header "X-Ovh-Signature: $sig"
  } > "$cfg"
  curl_k "$cfg" -o "$TMP/ovh.body" -w '%{http_code}' > "$TMP/ovh.code"; local rc=$?
  : > "$cfg"; cat "$TMP/ovh.body" 2>/dev/null; return $rc
}
if [[ $DO_OVH == yes ]]; then
  section "OVH API keys"
  if [[ -z "$DOMAIN" ]]; then info "OPENBAO_DOMAIN is empty: no OVH keys needed."
  elif ! have jq; then fail "jq is needed to check the OVH keys (macOS: brew install jq; Linux: apt install jq)."
  else
    info "Create the keys here if not done yet (rights already filled in): $(ovh_token_url)"
    ask_secret AK "OVH application key"; ask_secret AS "OVH application secret"; ask_secret CK "OVH consumer key"
    if [[ -z "$AK" || -z "$AS" || -z "$CK" ]]; then fail "All three OVH keys are needed."
    else
      cred="$(ovh_get /auth/currentCredential)"; code="$(cat "$TMP/ovh.code" 2>/dev/null)"
      msg="$(jq -r '.message // empty' <<<"$cred" 2>/dev/null)"
      if [[ "$code" == 403 && "$msg" == *"not been granted"* ]]; then
        # Keys made without GET /auth/currentCredential (earlier links, or by hand): valid, but their
        # rights cannot be read back. Test what can be tested without changing anything.
        ovh_get /domain/zone/ >/dev/null; c1="$(cat "$TMP/ovh.code" 2>/dev/null)"
        ovh_get "/domain/zone/$ZONE" >/dev/null; c2="$(cat "$TMP/ovh.code" 2>/dev/null)"
        if [[ "$c1" == 200 && "$c2" == 200 ]]; then
          pass "Keys work: they list your zones and read zone $ZONE"
          warn "These keys cannot show their own rights, so POST/PUT/DELETE on /domain/zone/$ZONE/* are not checked here; the install's DNS step and certbot use them. Keys from the link above can be checked fully."
        elif [[ "$c1" == 403 && "$c2" == 403 ]]; then
          # Every call refused, even ones inside the listed rights: the keys (or the OVH account) are
          # limited to other IP addresses, typically the VPS's. The install checks them from there.
          warn "OVH refuses every call from this computer (HTTP 403 \"not been granted\"), even ones the keys have rights for: they are most likely limited to the VPS's IP, and this check runs on your computer, not on the VPS. That is fine: the install's secrets session checks them again from the VPS. If they are not IP-limited, make new ones at the link above."
        else
          fail "Keys refused: GET /domain/zone/ answered HTTP $c1, GET /domain/zone/$ZONE answered HTTP $c2. They need: $(ovh_rights | tr '\n' ';' | sed 's/;$//'). Make new ones at the link above."
        fi
      elif [[ "$code" == 403 && "$msg" =~ [Ii][Pp] ]]; then
        # Keys limited to the VPS's IP (allowed IPs at creation): OVH refuses them from this computer.
        warn "OVH refused the keys from this computer (HTTP 403: $msg). If you limited them to the VPS's IP, that is expected: the install checks them again from the VPS. Otherwise check the three values."
      elif [[ "$code" != 200 ]]; then
        fail "OVH refused the keys (HTTP ${code:-none}: ${msg:-no message}). Check the three values; keys that expired or were deleted at OVH need new ones (link above)."
      else
        st="$(jq -r '.status' <<<"$cred")"; exp="$(jq -r '.expiration // "never"' <<<"$cred")"
        [[ "$st" == validated ]] && pass "Keys are validated (expire: $exp)" || fail "Key status is '$st', not validated: open the validation link OVH gave you."
        missing=""
        while read -r m pth; do
          ok=no
          while IFS=$'\t' read -r rm rp; do
            # shellcheck disable=SC2053  # the rule's path is a glob on purpose
            [[ "$rm" == "$m" && "$pth" == $rp ]] && { ok=yes; break; }
          done < <(jq -r '.rules[] | [.method, .path] | @tsv' <<<"$cred")
          [[ $ok == yes ]] || missing="$missing $m $pth;"
        done < <(ovh_rights)
        if [[ -z "$missing" ]]; then pass "Keys have every right the install needs"
        else
          fail "Keys lack:${missing%;}. OVH cannot add rights to existing keys: make new ones at the link above."
        fi
        ovh_get "/domain/zone/$ZONE" >/dev/null; code="$(cat "$TMP/ovh.code")"
        [[ "$code" == 200 ]] && pass "Zone $ZONE is in this OVH account" \
          || fail "Zone $ZONE not readable with these keys (HTTP $code): wrong zone, or another OVH account."
      fi
    fi
    unset AK AS CK
  fi
elif [[ -n "$DOMAIN" ]]; then
  info "OVH keys not checked (add --ovh). Creation link with the rights filled in: $(ovh_token_url)"
fi

# --- Google Drive (rclone) -----------------------------------------------------------------------
if [[ $DO_GOOGLE == yes ]]; then
  section "Google Drive (rclone)"
  if [[ -z "${BACKUP_RCLONE_REMOTE:-}" ]]; then info "BACKUP_RCLONE_REMOTE is empty: no Drive needed."
  elif ! have rclone; then fail "rclone is not installed on this computer (https://rclone.org/install/)."
  else
    read -rp "Google OAuth client ID (ends with .apps.googleusercontent.com): " GID </dev/tty
    ask_secret GSECRET "Google OAuth client secret"
    ask_secret GTOKEN "Token printed by  rclone authorize \"drive\" <client id> <client secret>  (the {...} line)"
    if [[ "$GID" != *.apps.googleusercontent.com ]]; then
      fail "That client ID does not end with .apps.googleusercontent.com. Without your own client, rclone uses a shared one that hits Google's rate limit."
    elif [[ -z "$GSECRET" || "$GTOKEN" != \{*\} ]]; then
      fail "Client secret empty, or the token is not the {...} JSON line rclone printed."
    else
      rc="$TMP/rclone.conf"
      { echo "[gdrive]"; echo "type = drive"; echo "scope = drive.file"
        echo "client_id = $GID"; echo "client_secret = $GSECRET"; echo "token = $GTOKEN"; } > "$rc"
      if out="$(rclone --config "$rc" lsjson --max-depth 1 gdrive: 2>&1)"; then
        pass "Drive answers with your own OAuth client (drive.file scope)"
      else
        fail "Drive refused: $(tail -1 <<<"$out")"
      fi
      if grep -q '"refresh_token"' <<<"$GTOKEN"; then pass "The token has a refresh token"
      else fail "The token has no refresh_token: run rclone authorize again."; fi
      info "If the OAuth app is still in 'Testing', Google expires this token after 7 days: publish it (PREPARE.md)."
    fi
    unset GSECRET GTOKEN
  fi
fi

# --- Discord ---------------------------------------------------------------------------------------
check_hook() { # check_hook "label"
  local url cfg="$TMP/hook.curl" body
  ask_secret url "$1 webhook URL"
  [[ -n "$url" ]] || { info "$1: none entered, skipped."; return; }
  [[ "$url" =~ ^https://(canary\.|ptb\.)?(discord\.com|discordapp\.com)/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$ ]] \
    || { fail "$1: not a Discord webhook URL."; return; }
  kv_line url "$url" > "$cfg"; unset url
  body="$(curl_k "$cfg" -f 2>/dev/null)"; : > "$cfg"
  if [[ -n "$body" ]] && jq -e '.id' >/dev/null 2>&1 <<<"$body"; then
    pass "$1 webhook works (channel $(jq -r '.channel_id' <<<"$body"), name '$(jq -r '.name' <<<"$body")')"
  else fail "$1 webhook does not exist or was deleted."; fi
}
if [[ $DO_DISCORD == yes ]]; then
  section "Discord"
  if [[ "$NOTIFY_ENABLED" != yes ]]; then info "NOTIFY_ENABLED=no: no webhook needed."
  elif ! have jq; then fail "jq is needed to check webhooks."
  else check_hook "Alerts (errors and warnings)"; check_hook "Info (successes, optional; Enter to skip)"; fi
fi

# --- Bitwarden Secrets Manager -------------------------------------------------------------------
if [[ $DO_BWS == yes ]]; then
  section "Bitwarden Secrets Manager"
  if [[ "$BWS_ENABLED" != yes ]]; then info "BWS_ENABLED=no: no token needed."
  elif ! have bws; then warn "bws is not installed here: the token is checked on the VPS by 15-bws.sh instead."
  elif ! have jq; then fail "jq is needed to check the Bitwarden project."
  else
    ask_secret BWS_ACCESS_TOKEN "Bitwarden SM access token"
    export BWS_ACCESS_TOKEN; [[ -z "${BWS_SERVER_URL:-}" ]] || export BWS_SERVER_URL
    if list="$(bws project list -o json 2>/dev/null)"; then
      n="$(jq --arg n "${BWS_PROJECT_NAME:-vps}" '[.[] | select(.name == $n)] | length' <<<"$list")"
      [[ "$n" == 1 ]] && pass "Token works and sees project '${BWS_PROJECT_NAME:-vps}'" \
        || fail "Token works but sees $n projects named '${BWS_PROJECT_NAME:-vps}' (expected 1)."
    else
      fail "bws rejected the token (wrong token, expired, or BWS_SERVER_URL for the EU cloud missing)."
    fi
    unset BWS_ACCESS_TOKEN
  fi
fi

# --- The VPS -----------------------------------------------------------------------------------------
if [[ -n "$HOST" ]]; then
  section "VPS $HOST_USER@$HOST"
  # The host key must already be known: a first, interactive ssh by the person accepts it, so a
  # spoofed address is not trusted silently.
  # The private key that matches ADMIN_SSH_PUBKEY, used explicitly (-i + IdentitiesOnly): a key
  # with a custom name is not tried by ssh on its own, and WSL often has no ssh-agent.
  KEY=""; IDOPT=()
  for pub in ~/.ssh/*.pub; do
    [[ -f "$pub" ]] || continue
    if [[ "$(awk '{print $2}' "$pub")" == "$(awk '{print $2}' <<<"${ADMIN_SSH_PUBKEY:-}")" && -f "${pub%.pub}" ]]; then
      KEY="${pub%.pub}"; break
    fi
  done
  if [[ -n "$KEY" ]]; then IDOPT=(-o IdentitiesOnly=yes -i "$KEY"); info "SSH key: $KEY (matches ADMIN_SSH_PUBKEY)"
  else warn "No private key in ~/.ssh matches ADMIN_SSH_PUBKEY: ssh tries its default keys and agent. bootstrap.sh needs the matching key in ~/.ssh."; fi
  if out="$(ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=yes ${IDOPT[@]+"${IDOPT[@]}"} \
        "$HOST_USER@$HOST" '. /etc/os-release; echo "$PRETTY_NAME"; uname -m; sudo -n true 2>/dev/null && echo SUDO_OK' 2>&1)"; then
    pass "SSH with your key works: $(sed -n 1p <<<"$out") ($(sed -n 2p <<<"$out"))"
    grep -q SUDO_OK <<<"$out" && pass "$HOST_USER has sudo without a password (OVH default)" \
      || fail "$HOST_USER has no password-less sudo: the install runs as root, log in as a sudoer."
    grep -qE 'Ubuntu (24|26)\.04' <<<"$out" || warn "Not Ubuntu 24.04 or 26.04: untested."
  else
    fail "Cannot SSH to $HOST_USER@$HOST with ${KEY:-your key}: $(tail -1 <<<"$out")"
    grep -qi 'permission denied' <<<"$out" \
      && info "Permission denied: the VPS does not have this key. In OVH's reinstall, paste the .pub line that matches ADMIN_SSH_PUBKEY (cat ${KEY:-~/.ssh/<key>}.pub)."
    grep -qiE 'host key verification failed|no .* host key is known' <<<"$out" \
      && info "New server: run  ssh ${KEY:+-i $KEY }$HOST_USER@$HOST  once in your terminal, accept its key (compare the fingerprint with the one in OVH's KVM console if you can), then run this again."
  fi
fi

echo
echo "Summary: ${G}$NPASS passed${N}, ${Y}$NWARN warnings${N}, ${R}$NFAIL failed${N}."
if (( NFAIL )); then echo "${R}Fix the failures above, then run this again.${N}"; exit 1; fi
echo "${G}Ready.${N}"
