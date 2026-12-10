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

require_root() { [[ $EUID -eq 0 ]] || die "Run as root (sudo -i)."; }

load_config() {
  local cfg="$SKILL_DIR/config.env"
  [[ -f "$cfg" ]] || die "Missing $cfg (copy config.env.example and fill it in)."
  # shellcheck disable=SC1090
  source "$cfg"
  [[ "${ADMIN_SSH_PUBKEY:-}" =~ ^ssh-(ed25519|rsa)|^ecdsa- ]] || die "ADMIN_SSH_PUBKEY is not a public key."
  : "${CLAUDE_USER:?}" "${SSH_PORT:?}"
  [[ "$SSH_PORT" =~ ^[0-9]+$ ]] && (( SSH_PORT == 22 || (SSH_PORT >= 1024 && SSH_PORT <= 65535) )) \
    || die "SSH_PORT must be 22 or 1024-65535."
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

# --- Bitwarden Secrets Manager (optional) ------------------------------------------------------
# Secrets generated on this server are pushed to one Bitwarden SM project with the bws CLI.
# The machine-account access token is typed at a hidden prompt and kept only in RAM
# (/run/ovh-vps-setup, gone at reboot) unless BWS_KEEP_TOKEN=yes keeps it in /etc/bws/token (0600).
BWS_RUN_TOKEN=/run/ovh-vps-setup/bws-token
BWS_KEPT_TOKEN=/etc/bws/token
BWS_PROJECT_CACHE=/run/ovh-vps-setup/bws-project-id   # resolved project UUID, not a secret

bws_enabled() { [[ "${BWS_ENABLED:-no}" == yes ]]; }

bws_token_file() {
  local f
  for f in "$BWS_KEPT_TOKEN" "$BWS_RUN_TOKEN"; do [[ -s "$f" ]] && { echo "$f"; return 0; }; done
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

apt_install() { DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "$@"; }
as_user() { local u="$1"; shift; sudo -u "$u" -H bash -lc "$*"; }
