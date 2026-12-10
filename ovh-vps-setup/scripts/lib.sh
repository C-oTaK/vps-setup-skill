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
bao_sealed() {
  local out s
  out="$(docker exec openbao bao status -format=json 2>/dev/null || true)"
  s="$(jq -r '.sealed | if type == "boolean" then tostring else empty end' <<<"$out" 2>/dev/null || true)"
  [[ -n "$s" ]] || { echo "Cannot read OpenBao status (is the openbao container running?)" >&2; return 2; }
  echo "$s"
}

apt_install() { DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends "$@"; }
as_user() { local u="$1"; shift; sudo -u "$u" -H bash -lc "$*"; }
