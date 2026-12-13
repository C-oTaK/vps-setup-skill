#!/usr/bin/env bash
# Shared helpers. Sourced by every step script.
set -Eeuo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEMPLATES="$SKILL_DIR/templates"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info() { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()   { echo -e "${GREEN}[ OK ]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
die()  { echo -e "${RED}[FAIL]${NC} $*" >&2; exit 1; }
trap 'die "line $LINENO: $BASH_COMMAND"' ERR

# The account you SSH in as: ADMIN_USER when set, else root.
login_user() { echo "${ADMIN_USER:-root}"; }
user_home() { getent passwd "$1" | cut -d: -f6; }
require_root() { [[ $EUID -eq 0 ]] || die "Run as root (sudo -i)."; }

# Settings come from OpenBao (vps-setup-skill/config/init) once 71-openbao-init.sh imported them;
# config.env is only the first-run bootstrap and can be deleted after that (vps-config).
load_config() {
  local cfg="$SKILL_DIR/config.env" from_ob=""
  if ob_has init && command -v docker >/dev/null; then
    from_ob="$(ob_get init config_env 2>/dev/null || true)"
  elif [[ -s /etc/vps-setup/tokens/init ]] && command -v docker >/dev/null; then
    # Earlier versions: a 32-day token, until 71-openbao-init.sh moves it to a job login.
    from_ob="$(ob /etc/vps-setup/tokens/init kv get -mount="$OB_MOUNT" -field=config_env config/init 2>/dev/null || true)"
  fi
  if [[ -n "$from_ob" ]]; then
    # shellcheck disable=SC1090
    source <(printf '%s\n' "$from_ob")
    if [[ -f "$cfg" ]] && ! diff -q <(config_settings < "$cfg") <(config_settings <<<"$from_ob") >/dev/null; then
      warn "config.env differs from the settings in OpenBao, which win. To apply the file: vps-config import $cfg"
    fi
  else
    [[ -f "$cfg" ]] || die "Missing $cfg and no settings in OpenBao yet (copy config.env.example and fill it in)."
    # shellcheck disable=SC1090
    source "$cfg"
  fi
  # Empty SERVER_HOSTNAME = keep the name OVH gave the server (vps-xxxxxxxx.vps.ovh.net); the short
  # form still names Bitwarden secrets, the VPN CA and Discord titles.
  if [[ -n "${SERVER_HOSTNAME:-}" ]]; then
    HOSTNAME_FROM_CONFIG=yes
    [[ ${#SERVER_HOSTNAME} -le 253 && "$SERVER_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)*$ ]] \
      || die "SERVER_HOSTNAME must be lowercase letters, digits and hyphens (e.g. vps-claude or vps.example.com)."
  else
    HOSTNAME_FROM_CONFIG=no
    SERVER_HOSTNAME="$(hostname -s)"
  fi
  [[ "${ADMIN_SSH_PUBKEY:-}" =~ ^ssh-(ed25519|rsa)|^ecdsa- ]] || die "ADMIN_SSH_PUBKEY is not a public key."
  # Your own login (sudo with a password). Empty = log in as root, as before.
  ADMIN_USER="${ADMIN_USER:-}"; ROOT_SSH_LOGIN="${ROOT_SSH_LOGIN:-no}"
  if [[ -n "$ADMIN_USER" ]]; then
    [[ "$ADMIN_USER" =~ ^[a-z][a-z0-9-]{0,31}$ ]] || die "ADMIN_USER must be lowercase letters, digits and hyphens (e.g. otak-vps)."
    [[ "$ADMIN_USER" != root && "$ADMIN_USER" != ubuntu && "$ADMIN_USER" != "${CLAUDE_USER:-}" ]] \
      || die "ADMIN_USER must differ from root, ubuntu and CLAUDE_USER."
    # An existing account must be a regular one, not a system account such as nobody or sshd.
    local uid; uid="$(id -u "$ADMIN_USER" 2>/dev/null || true)"
    [[ -z "$uid" ]] || (( uid >= 1000 && uid < 60000 )) || die "ADMIN_USER $ADMIN_USER is a system account: pick another name."
  else
    ROOT_SSH_LOGIN=yes   # root is the only login then
  fi
  [[ "$ROOT_SSH_LOGIN" =~ ^(yes|no)$ ]] || die "ROOT_SSH_LOGIN must be yes or no."
  : "${CLAUDE_USER:?}" "${SSH_PORT:?}"
  [[ "$SSH_PORT" =~ ^[0-9]+$ ]] && (( SSH_PORT == 22 || (SSH_PORT >= 1024 && SSH_PORT <= 65535) )) \
    || die "SSH_PORT must be 22 or 1024-65535."
}

# Settings lines of a config.env (no comments, no blank lines, no secrets).
CONFIG_SECRET_KEYS='DISCORD_WEBHOOK_URL|DISCORD_INFO_WEBHOOK_URL'
config_settings() { grep -vE '^\s*(#|$)' | grep -vE "^(${CONFIG_SECRET_KEYS})=" || true; }

# config_import <file>: settings -> config/init, secrets -> their own paths. Needs an admin token.
config_import() {
  local f="$1" webhook info
  [[ -s "$f" ]] || die "No $f to import."
  config_settings < "$f" | jq -Rs '{config_env: .}' | ob_put init
  webhook="$( ( source "$f"; printf '%s' "${DISCORD_WEBHOOK_URL:-}" ) )"
  info="$( ( source "$f"; printf '%s' "${DISCORD_INFO_WEBHOOK_URL:-}" ) )"
  [[ -z "$webhook$info" ]] || jq -n --arg u "$webhook" --arg i "$info" \
    '{webhook_url: $u} + (if $i != "" then {info_webhook_url: $i} else {} end)' | ob_put alerts
  ob_job_token init
  [[ "$(ob_get init config_env | config_settings)" == "$(config_settings < "$f")" ]] \
    || die "Settings read back from OpenBao do not match $f."
  ok "Settings imported to OpenBao ($OB_MOUNT/config/init)${webhook:+, Discord webhook to config/alerts}."
}

# Write a file only if content differs.
# Returns 0 = written, 1 = unchanged, 2 = write failed. Callers that ignore "unchanged" use
# `|| (( $? == 1 ))` so a failed write still stops the script.
write_file() { # path mode content(stdin)
  local path="$1" mode="$2" tmp
  tmp="$(mktemp)" || { echo "write_file: mktemp failed for $path" >&2; return 2; }
  cat >"$tmp" || { rm -f "$tmp"; echo "write_file: cannot read content for $path" >&2; return 2; }
  if [[ -f "$path" ]] && cmp -s "$tmp" "$path"; then rm -f "$tmp"; return 1; fi
  install -D -m "$mode" "$tmp" "$path" || { rm -f "$tmp"; echo "write_file: cannot write $path" >&2; return 2; }
  rm -f "$tmp"; info "wrote $path"; return 0
}

# Prints "true" or "false". `bao status` exits 2 when sealed but still prints JSON, so its exit
# code is ignored and the JSON is checked instead; anything else (container down) is an error.
# Prints "true" or "false" for a field of `bao status` (initialized, sealed); same rules as below.
bao_status_field() {
  local out s
  out="$(docker exec openbao bao status -format=json 2>/dev/null || true)"
  s="$(jq -r --arg f "$1" '.[$f] | if type == "boolean" then tostring else empty end' <<<"$out" 2>/dev/null || true)"
  [[ -n "$s" ]] || { echo "Cannot read OpenBao status (is the openbao container running?)" >&2; return 2; }
  echo "$s"
}
bao_sealed() {
  local out s
  out="$(docker exec openbao bao status -format=json 2>/dev/null || true)"
  s="$(jq -r '.sealed | if type == "boolean" then tostring else empty end' <<<"$out" 2>/dev/null || true)"
  [[ -n "$s" ]] || { echo "Cannot read OpenBao status (is the openbao container running?)" >&2; return 2; }
  echo "$s"
}

# --- Secrets at run time from OpenBao --------------------------------------------------------------
# Layout: KV v2 mount "vps-setup-skill", one path per consumer, each read by its own job token:
#   config/init       copy of config.env (settings, no secrets)    job "init" (read), admin (write)
#   config/backup     rclone.conf (Drive token + crypt passwords)  job "backup"
#   config/alerts     Discord webhook                              job "alerts"
#   config/vpn        VPN CA private key                           job "vpn"
#   config/certbot    OVH API keys for DNS-01                      job "certbot"
#   config/bitwarden  Bitwarden SM access token (BWS_KEEP_TOKEN)   job "bitwarden"
# Job logins: one AppRole per job ("job-<consumer>"), policy limited to its path, made by
# vps-job-token.sh. On disk, root-only, only a role_id and a single-use secret_id
# (/etc/vps-setup/approle/<consumer>/); each run trades them for a token that lives 1 h at most,
# usable only from this server (127.0.0.1), revoked when the run ends (ob_cleanup).
# Fetched secrets live in memory, or in RAM under /run/vps-setup when a tool needs a file.
OB_MOUNT=vps-setup-skill
OB_CREDS=/etc/vps-setup/approle
OB_RUN=/run/vps-setup
OB_SETUP_TOKEN="$OB_RUN/setup-token"   # short-lived admin token made by 71-openbao-init.sh (2 h)

# ob <token-file|-> bao-args...: run bao inside the container with that token (by env name only).
ob() {
  local tf="$1"; shift
  (
    export BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN
    if [[ "$tf" == - ]]; then BAO_TOKEN="${BAO_TOKEN:-}"; else BAO_TOKEN="$(<"$tf")"; fi
    exec docker exec -i -e BAO_TOKEN -e BAO_ADDR openbao bao "$@"
  )
}
# ob_has <consumer>: this server has a login for that job.
ob_has() { [[ -s "$OB_CREDS/$1/secret_id" ]]; }
# ob_job <consumer>: path of a RAM file holding a token of that job for this run (logs in once
# per run; command substitutions share it, since $$ is the main script's PID there too).
ob_job() {
  local f="$OB_RUN/job-$1.$$"
  [[ -s "$f" ]] && { echo "$f"; return 0; }
  install -d -m 700 "$OB_RUN"
  ( umask 077; bash "$SKILL_DIR/scripts/vps-job-token.sh" "$1" > "$f" ) || { rm -f "$f"; return 1; }
  echo "$f"
}
# ob_get <consumer> <field>: print a field of config/<consumer> using that job's token.
ob_get() { local f; f="$(ob_job "$1")" || return 1; ob "$f" kv get -mount="$OB_MOUNT" -field="$2" "config/$1"; }

# setup_token_fresh: the 2-hour setup token exists and is under 115 minutes old. An expired one is
# deleted unused: trying it would show up as a denied request in the audit log (vps-audit-watch).
setup_token_fresh() {
  [[ -s "$OB_SETUP_TOKEN" ]] || return 1
  [[ -n "$(find "$OB_SETUP_TOKEN" -mmin -115 2>/dev/null)" ]] && return 0
  rm -f "$OB_SETUP_TOKEN"; return 1
}

# ob_admin_login: prints an admin token. Asks your OpenBao login name and password (userpass, made
# by 95-openbao-admin.sh), or a token pasted at a hidden prompt. Prompts go to the terminal.
ob_admin_login() {
  local name pw t
  read -rp "OpenBao admin login name (or just Enter to paste a token): " name </dev/tty >/dev/tty 2>&1
  if [[ -z "$name" ]]; then
    read -rsp "OpenBao admin token (hidden): " t </dev/tty; echo >/dev/tty
  else
    [[ "$name" =~ ^[a-z][a-z0-9._-]{0,63}$ ]] || { echo "Not a login name." >&2; return 1; }
    read -rsp "Password for $name (hidden): " pw </dev/tty; echo >/dev/tty
    # The password goes to OpenBao on stdin ("password=-"), never on a command line.
    t="$(printf '%s' "$pw" | ob - write -field=token "auth/userpass/login/$name" password=-)" \
      || { unset pw; echo "Login refused." >&2; return 1; }
    unset pw
  fi
  [[ -n "$t" ]] && printf '%s\n' "$t"
}

# ob_admin: make sure BAO_TOKEN holds an admin token for setup writes (setup token or prompt).
ob_admin() {
  [[ -n "${BAO_TOKEN:-}" ]] && return 0
  if setup_token_fresh; then BAO_TOKEN="$(<"$OB_SETUP_TOKEN")"
    ob - token lookup >/dev/null 2>&1 || BAO_TOKEN=""
  fi
  # From the terminal: stdin may be a pipe already read (ob_put).
  [[ -n "${BAO_TOKEN:-}" ]] || BAO_TOKEN="$(ob_admin_login)" || die "No OpenBao admin token."
  export BAO_TOKEN
  ob - token lookup >/dev/null 2>&1 || die "That OpenBao token does not work."
}

# ob_put <consumer> < JSON object: write config/<consumer> (admin). Values travel on stdin only.
ob_put() {
  # Read the JSON first: every ob call runs "docker exec -i", which would swallow stdin
  # before "kv put -" gets to it (it then fails with: invalid key/value pair "-": EOF).
  local data; data="$(cat)"
  [[ -n "$data" ]] || die "ob_put $1: no data on stdin"
  ob_admin
  ob - secrets list -format=json </dev/null | jq -e --arg m "$OB_MOUNT/" 'has($m)' >/dev/null \
    || ob - secrets enable -path="$OB_MOUNT" -version=2 kv </dev/null >/dev/null
  printf '%s' "$data" | ob - kv put -mount="$OB_MOUNT" "config/$1" - >/dev/null \
    || die "Could not write $OB_MOUNT/config/$1"
}

# ob_job_token <consumer>: policy, AppRole and a fresh single-use login for one job (admin), via
# vps-job-token.sh, which also revokes that job's 32-day token from earlier versions. Each call
# gives the job a new login and kills the previous one. Installs the helper for the timer jobs.
ob_job_token() {
  ob_admin
  install -m 0750 "$SKILL_DIR/scripts/vps-job-token.sh" /usr/local/sbin/vps-job-token
  BAO_TOKEN="$BAO_TOKEN" bash "$SKILL_DIR/scripts/vps-job-token.sh" setup "$1" >/dev/null \
    || die "Could not set up the OpenBao login for job $1."
  ok "OpenBao login for job '$1' in $OB_CREDS/$1 (1-hour tokens; reads only $OB_MOUNT/config/$1)"
}

# certbot hooks for DNS-01 with OVH (73-openbao-domain.sh): the pre hook fetches the OVH API keys
# from OpenBao into RAM with a 1-hour token of the "certbot" job, the post hook shreds them.
certbot_ovh_hooks() {
  write_file /etc/letsencrypt/renewal-hooks/pre/10-ovh-ini 0750 <<'CONF' || (( $? == 1 ))
#!/bin/sh
# Fetch the OVH API keys from OpenBao into RAM for this renewal (vps-setup-skill/config/certbot),
# with a 1-hour token of the certbot job (vps-job-token), revoked right after.
set -eu
install -d -m 700 /run/vps-setup
umask 077
BAO_TOKEN="$(/usr/local/sbin/vps-job-token certbot)" BAO_ADDR=http://127.0.0.1:8200
export BAO_TOKEN BAO_ADDR
rc=0
docker exec -e BAO_TOKEN -e BAO_ADDR openbao bao kv get -mount=vps-setup-skill -field=ovh_ini config/certbot \
  > /run/vps-setup/ovh.ini || rc=$?
docker exec -e BAO_TOKEN -e BAO_ADDR openbao bao token revoke -self >/dev/null 2>&1 || true
exit $rc
CONF
  # certbot-dns-ovh leaves its _acme-challenge TXT records behind: the post hook removes them
  # with the keys still in RAM, then shreds the keys (acme-dns-cleanup.sh).
  install -m 0750 "$SKILL_DIR/scripts/acme-dns-cleanup.sh" /usr/local/sbin/acme-dns-cleanup
  write_file /etc/letsencrypt/renewal-hooks/post/10-ovh-ini 0750 <<'CONF' || (( $? == 1 ))
#!/bin/sh
# Remove the challenge records certbot left in the OVH zones, then the OVH API keys from RAM.
[ ! -e /run/vps-setup/ovh.ini ] || /usr/local/sbin/acme-dns-cleanup /run/vps-setup/ovh.ini || true
[ ! -e /run/vps-setup/ovh.ini ] || shred -u /run/vps-setup/ovh.ini
CONF
}

# Files named <something>.<pid> in $OB_RUN (RAM) hold secrets fetched for one run.
# Job tokens of this run (job-<consumer>.<pid>) are revoked first.
ob_cleanup() {
  local f
  for f in "$OB_RUN"/job-*."$$"; do
    [[ -s "$f" ]] && ob "$f" token revoke -self </dev/null >/dev/null 2>&1 || true
  done
  rm -f "$OB_RUN"/*."$$" 2>/dev/null || true
}
trap ob_cleanup EXIT   # scripts with their own EXIT trap call ob_cleanup themselves

# --- Bitwarden Secrets Manager (optional) ------------------------------------------------------
# Secrets generated on this server are pushed to one Bitwarden SM project with the bws CLI.
# The machine-account access token is typed at a hidden prompt and kept only in RAM
# (/run/ovh-vps-setup, gone at reboot); BWS_KEEP_TOKEN=yes also keeps it in OpenBao for timer jobs.
BWS_RUN_TOKEN=/run/ovh-vps-setup/bws-token
BWS_KEPT_TOKEN=/etc/bws/token   # earlier versions kept it here; removed by 71-openbao-init.sh
BWS_PROJECT_CACHE=/run/ovh-vps-setup/bws-project-id   # resolved project UUID, not a secret

bws_enabled() { [[ "${BWS_ENABLED:-no}" == yes ]]; }

# The token is in RAM ($BWS_RUN_TOKEN). With BWS_KEEP_TOKEN=yes it is also kept in OpenBao
# (config/bitwarden) and fetched back into RAM when a job needs it.
bws_token_file() {
  [[ -s "$BWS_RUN_TOKEN" ]] && { echo "$BWS_RUN_TOKEN"; return 0; }
  local f="$OB_RUN/bws-token.$$"   # fetched for this run only; removed by ob_cleanup on exit
  [[ -s "$f" ]] && { echo "$f"; return 0; }
  if ob_has bitwarden; then
    local t; t="$(ob_get bitwarden access_token 2>/dev/null)" || return 1
    [[ -n "$t" ]] || return 1
    install -d -m 700 "$OB_RUN"
    ( umask 077; printf '%s' "$t" > "$f" ); unset t
    echo "$f"; return 0
  fi
  return 1
}

# Asks for the token once (hidden, never echoed, not in shell history) and checks it can read
# the project. Later steps reuse it from the RAM file.
bws_login() {
  bws_enabled || return 0
  command -v bws >/dev/null || die "bws is not installed. Run 15-bws.sh first."
  if ! bws_token_file >/dev/null; then
    local t
    read -rsp "Bitwarden SM access token (input hidden): " t; echo
    [[ -n "$t" ]] || die "No token entered."
    install -d -m 700 "$(dirname "$BWS_RUN_TOKEN")"
    ( umask 077; printf '%s' "$t" > "$BWS_RUN_TOKEN" )
    unset t
  fi
  [[ -n "${BWS_PROJECT_ID:-}" || ! -s "$BWS_PROJECT_CACHE" ]] || BWS_PROJECT_ID="$(<"$BWS_PROJECT_CACHE")"
  if [[ -z "${BWS_PROJECT_ID:-}" ]]; then
    # Look the project up by name; the machine account only sees the projects it was given.
    local name="${BWS_PROJECT_NAME:-vps}" list n
    list="$(bws_cli project list -o json)" || die "bws cannot list projects (wrong token or server URL?)."
    n="$(jq --arg n "$name" '[.[] | select(.name == $n)] | length' <<<"$list")"
    [[ "$n" == 1 ]] || die "Expected 1 Bitwarden SM project named '$name', found $n. Set BWS_PROJECT_ID."
    BWS_PROJECT_ID="$(jq -r --arg n "$name" '.[] | select(.name == $n) | .id' <<<"$list")"
  fi
  install -d -m 700 "$(dirname "$BWS_PROJECT_CACHE")"
  printf '%s\n' "$BWS_PROJECT_ID" > "$BWS_PROJECT_CACHE"
  [[ "$BWS_PROJECT_ID" =~ ^[0-9a-f-]{36}$ ]] || die "BWS_PROJECT_ID must be a project UUID."
  bws_cli project get "$BWS_PROJECT_ID" -o none \
    || die "bws cannot read project $BWS_PROJECT_ID (wrong token, server or project access)."
}

# Runs bws with the token in its environment only (never on the command line).
bws_cli() {
  local f; f="$(bws_token_file)" || die "No Bitwarden SM token; run bws_login first."
  (
    export BWS_ACCESS_TOKEN; BWS_ACCESS_TOKEN="$(<"$f")"
    [[ -z "${BWS_SERVER_URL:-}" ]] || export BWS_SERVER_URL
    exec bws --color no "$@"
  )
}

# bws_put KEY [NOTE] < value
# Creates or updates secret KEY in the project. The value comes from stdin and is never printed.
# bws only takes the value as an argument, so it is in that process's command line for the
# second the call lasts; see "Security notes" in SKILL.md.
bws_put() {
  local key="$1" val id note=()
  [[ -n "${BWS_PROJECT_ID:-}" || ! -s "$BWS_PROJECT_CACHE" ]] || BWS_PROJECT_ID="$(<"$BWS_PROJECT_CACHE")"
  [[ -n "${BWS_PROJECT_ID:-}" ]] || { warn "bws_put: no project; run bws_login first."; return 1; }
  [[ -z "${2:-}" ]] || note=(--note "$2")
  # Explicit returns: callers may run this where set -e is off (if/||) and must see a failure.
  val="$(cat)" || return 1
  [[ -n "$val" ]] || { warn "bws_put $key: empty value."; return 1; }
  id="$(bws_cli secret list "$BWS_PROJECT_ID" -o json)" || { warn "bws: cannot list the project."; return 1; }
  id="$(jq -r --arg k "$key" '[.[] | select(.key == $k)][0].id // empty' <<<"$id")" || return 1
  # "--value=" and "--" keep a value that starts with "-" (an SSH key) from being read as an option.
  if [[ -n "$id" ]]; then
    bws_cli secret edit -o none "--value=$val" "${note[@]}" -- "$id" || { warn "bws: cannot update $key."; return 1; }
  else
    bws_cli secret create -o none "${note[@]}" -- "$key" "$val" "$BWS_PROJECT_ID" || { warn "bws: cannot create $key."; return 1; }
  fi
  unset val
  ok "Stored in Bitwarden SM: $key"
}

# bws_delete KEY: removes secret KEY from the project if it exists.
bws_delete() {
  local key="$1" list id
  [[ -n "${BWS_PROJECT_ID:-}" || ! -s "$BWS_PROJECT_CACHE" ]] || BWS_PROJECT_ID="$(<"$BWS_PROJECT_CACHE")"
  list="$(bws_cli secret list "$BWS_PROJECT_ID" -o json)" || return 1
  id="$(jq -r --arg k "$key" '[.[] | select(.key == $k)][0].id // empty' <<<"$list")" || return 1
  [[ -z "$id" ]] || { bws_cli secret delete -o none -- "$id" && ok "Deleted from Bitwarden SM: $key"; }
}

# Name of a secret in Bitwarden: "<hostname>/<name>", so several servers can share a project.
bws_key() { echo "${SERVER_HOSTNAME:-vps}/$1"; }

# notify <info|warning|error> <message>: Discord alert if 85-notify.sh set it up; never fails the caller.
notify() { command -v vps-notify >/dev/null 2>&1 && vps-notify "$@" >/dev/null 2>&1 || true; }

apt_install() { DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "$@"; }
as_user() { local u="$1"; shift; sudo -u "$u" -H bash -lc "$*"; }

# --- Secrets collected up front (12-collect.sh) -------------------------------------------------
# The person types every secret once, at hidden prompts, right after the reboot; each is kept in
# RAM (/run/vps-setup/collect, root only, gone at reboot) until the step that needs it uses it
# and shreds it. A step that finds nothing there (run on its own) asks as before.
COLLECT_DIR="$OB_RUN/collect"
collected() { [[ -s "$COLLECT_DIR/$1" ]] && cat "$COLLECT_DIR/$1"; }   # collected <name>
collect_put() { # collect_put <name> < value
  install -d -m 700 "$COLLECT_DIR"
  ( umask 077; cat > "$COLLECT_DIR/$1" )
}
collect_forget() { local f; for f in "$@"; do [[ ! -e "$COLLECT_DIR/$f" ]] || shred -u "$COLLECT_DIR/$f"; done; }

# --- OVH API (DNS record for OPENBAO_DOMAIN) -----------------------------------------------------
# ovh_api <METHOD> <path> [json body]: signed call with OVH_AK/OVH_AS/OVH_CK set by the caller.
# Keys and signature go to curl in a RAM config file, never on its command line.
# Prints the response body; returns non-zero on an HTTP error.
ovh_host() { [[ "${OVH_API_ENDPOINT:-ovh-eu}" == ovh-ca ]] && echo ca.api.ovh.com || echo eu.api.ovh.com; }
ovh_api() {
  local m="$1" url ts sig cfg out body="${3:-}" code data=()
  url="https://$(ovh_host)/1.0$2"
  ts="$(curl -fsS --max-time 20 "https://$(ovh_host)/1.0/auth/time")" || { echo "OVH time call failed" >&2; return 1; }
  sig="\$1\$$(printf '%s+%s+%s+%s+%s+%s' "$OVH_AS" "$OVH_CK" "$m" "$url" "$body" "$ts" | sha1sum | awk '{print $1}')"
  install -d -m 700 "$OB_RUN"; cfg="$OB_RUN/ovh-curl.$$"; out="$OB_RUN/ovh-out.$$"
  ( umask 077
    printf 'url = "%s"\nheader = "X-Ovh-Application: %s"\nheader = "X-Ovh-Consumer: %s"\n' "$url" "$OVH_AK" "$OVH_CK"
    printf 'header = "X-Ovh-Timestamp: %s"\nheader = "X-Ovh-Signature: %s"\nheader = "Content-Type: application/json"\n' "$ts" "$sig"
  ) > "$cfg"
  [[ -z "$body" ]] || data=(--data-binary "$body")
  code="$(curl -sS --max-time 30 -K "$cfg" -X "$m" "${data[@]}" -o "$out" -w '%{http_code}')" || code=000
  shred -u "$cfg"; cat "$out" 2>/dev/null || true; shred -u "$out" 2>/dev/null || true
  [[ "$code" == 2?? ]]
}
# ovh_keys_from_ini < ovh.ini: sets OVH_AK/OVH_AS/OVH_CK from a certbot-dns-ovh ini file.
ovh_keys_from_ini() {
  local k v
  while IFS=' =' read -r k v; do
    case "$k" in
      dns_ovh_application_key) OVH_AK="$v" ;; dns_ovh_application_secret) OVH_AS="$v" ;;
      dns_ovh_consumer_key) OVH_CK="$v" ;;
    esac
  done
  [[ -n "${OVH_AK:-}" && -n "${OVH_AS:-}" && -n "${OVH_CK:-}" ]]
}
# ovh_missing_rights <zone>: prints the rights the keys lack, one per line (nothing = all there).
ovh_missing_rights() {
  local cred z="$1" m p rm rp ok
  if ! cred="$(ovh_api GET /auth/currentCredential)"; then
    local msg; msg="$(jq -r '.message // "no answer"' <<<"$cred" 2>/dev/null || echo "no answer")"
    # Keys without GET /auth/currentCredential cannot show their rights: test the read ones
    # instead (the write ones are used, and so tested, by 73-openbao-domain and certbot).
    if [[ "$msg" == *"not been granted"* ]]; then
      ovh_api GET /domain/zone/ >/dev/null || echo "GET /domain/zone/"
      ovh_api GET "/domain/zone/$z" >/dev/null || echo "GET /domain/zone/$z/*"
      return 0
    fi
    echo "(OVH refused the keys: $msg)"; return 0
  fi
  while read -r m p; do
    ok=no
    while IFS=$'\t' read -r rm rp; do
      # shellcheck disable=SC2053  # the rule's path is a glob on purpose
      [[ "$rm" == "$m" && "$p" == $rp ]] && { ok=yes; break; }
    done < <(jq -r '.rules[] | [.method, .path] | @tsv' <<<"$cred")
    [[ $ok == yes ]] || echo "$m $p"
  done <<RIGHTS
GET /domain/zone/
GET /domain/zone/$z/*
POST /domain/zone/$z/*
PUT /domain/zone/$z/*
DELETE /domain/zone/$z/*
RIGHTS
}
# ovh_zone <domain>: the DNS zone (OPENBAO_DNS_ZONE, else the last two labels).
ovh_zone() { echo "${OPENBAO_DNS_ZONE:-$(awk -F. '{print $(NF-1)"."$NF}' <<<"$1")}"; }
