#!/usr/bin/env bash
# Runs on YOUR COMPUTER (WSL on Windows, Linux or macOS; bash 3.2+), from your clone of this repo,
# once PREPARE.md is done. It does every step that used to be typed by hand before the install:
#   1. old host keys: after an OVH reinstall, removes the stale entries for the VPS (with your OK)
#   2. first login as ubuntu (you confirm the server's key the first time, as with any ssh)
#   3. your ~/.ssh/config: a managed block with "<name>-init" (ubuntu, port 22) and "<name>"
#      (ADMIN_USER, SSH_PORT), both with your key only. Your own entries are never touched.
#   4. on the VPS: root's read-only deploy key and /root/.ssh/config for GitHub (GitHub's host
#      key checked against its published fingerprint), added to the repo with `gh` when you
#      have it, else printed for you to add
#   5. clones the repo into /opt/vps-setup-skill at the version you run here, uploads config.env
#      (mode 600) and starts `sudo vps-setup` in this terminal
#
#   bootstrap.sh --host <ip> [--config FILE] [--tag vX.Y.Z] [--repo owner/name] [--no-run]
#   bootstrap.sh --test-ssh <ip> [--config FILE]
#       the "second terminal" test of 30-ssh: fresh logins as ADMIN_USER and claude on SSH_PORT;
#       30-ssh sees them and goes on (sudo -v is asked here, in your terminal)
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$HERE/../.." && pwd)"
CONFIG="$HERE/../config.env"; HOST=""; TAG=""; REPO=""; RUN=yes; MODE=bootstrap
while [[ $# -gt 0 ]]; do
  case "$1" in
    --host) HOST="$2"; shift 2 ;;
    --test-ssh) MODE="test"; HOST="$2"; shift 2 ;;
    --config) CONFIG="$2"; shift 2 ;;
    --tag) TAG="$2"; shift 2 ;;
    --repo) REPO="$2"; shift 2 ;;
    --no-run) RUN=no; shift ;;
    -h|--help) awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; exit 0 ;;
    *) echo "Unknown argument: $1 (see --help)" >&2; exit 2 ;;
  esac
done
if [[ -t 1 ]]; then R=$'\033[0;31m'; G=$'\033[0;32m'; Y=$'\033[1;33m'; B=$'\033[0;34m'; N=$'\033[0m'; else R=; G=; Y=; B=; N=; fi
info() { echo "${B}[INFO]${N} $*"; }
ok()   { echo "${G}[ OK ]${N} $*"; }
warn() { echo "${Y}[WARN]${N} $*"; }
die()  { echo "${R}[FAIL]${N} $*" >&2; exit 1; }
confirm() { local a; read -rp "$1 [y/N] " a </dev/tty; [[ "$a" == y || "$a" == Y || "$a" == yes ]]; }

[[ -n "$HOST" ]] || die "Give the VPS address: --host <ip> (see --help)."
[[ "$HOST" =~ ^[A-Za-z0-9.:-]+$ ]] || die "That does not look like an IP or host name: $HOST"
[[ -f "$CONFIG" ]] || die "No config at $CONFIG (PREPARE.md step 3)."
# shellcheck disable=SC1090
source "$CONFIG"
PORT="${SSH_PORT:-22}"; ADMIN="${ADMIN_USER:-root}"; CLAUDE="${CLAUDE_USER:-claude}"
NAME="${SERVER_HOSTNAME:-vps}"; NAME="${NAME%%.*}"
SSHO=(-o ConnectTimeout=15 -o StrictHostKeyChecking=yes)

# The private key that matches ADMIN_SSH_PUBKEY.
KEY=""
for pub in ~/.ssh/*.pub; do
  [[ -f "$pub" ]] || continue
  if [[ "$(awk '{print $2}' "$pub")" == "$(awk '{print $2}' <<<"${ADMIN_SSH_PUBKEY:-}")" && -f "${pub%.pub}" ]]; then
    KEY="${pub%.pub}"; break
  fi
done
[[ -n "$KEY" ]] || die "No private key in ~/.ssh matches ADMIN_SSH_PUBKEY of config.env (PREPARE.md step 2)."

# --- "second terminal" test for 30-ssh ------------------------------------------------------------
if [[ $MODE == test ]]; then
  info "Fresh logins on port $PORT, as 30-ssh asks (your first session stays open)."
  for u in "$ADMIN" "$CLAUDE"; do
    ssh "${SSHO[@]}" -o BatchMode=yes -o IdentitiesOnly=yes -i "$KEY" -p "$PORT" "$u@$HOST" \
      'touch ~/.vps-setup-ssh-ok' || die "Login as $u on port $PORT failed: do NOT confirm 30-ssh. Check OVH's Edge Network Firewall for TCP $PORT."
    ok "$u logs in on port $PORT"
  done
  if [[ "$ADMIN" != root ]]; then
    info "Now sudo for $ADMIN: type its sudo password."
    ssh "${SSHO[@]}" -t -o IdentitiesOnly=yes -i "$KEY" -p "$PORT" "$ADMIN@$HOST" 'sudo -v && touch ~/.vps-setup-sudo-ok' \
      || die "sudo did not accept the password: do NOT confirm 30-ssh."
    ok "$ADMIN has sudo"
  fi
  ok "All good: 30-ssh goes on by itself (or type yes there)."
  exit 0
fi

# --- 1. old host keys ----------------------------------------------------------------------------------
probe() { ssh "${SSHO[@]}" -o BatchMode=yes -o IdentitiesOnly=yes -i "$KEY" -p 22 "ubuntu@$HOST" true 2>&1; }
out="$(probe)"; rc=$?
if grep -q "REMOTE HOST IDENTIFICATION HAS CHANGED" <<<"$out"; then
  warn "The VPS at $HOST has a new host key. Expected after an OVH reinstall; otherwise stop here."
  confirm "Was the VPS reinstalled? Remove the old keys for $HOST and [$HOST]:$PORT" || die "Stopped."
  ssh-keygen -R "$HOST" >/dev/null 2>&1; ssh-keygen -R "[$HOST]:$PORT" >/dev/null 2>&1
  ok "Old host keys removed."; out="$(probe)"; rc=$?
fi

# --- 2. first login ------------------------------------------------------------------------------------
if (( rc != 0 )); then
  if grep -qiE "host key verification failed|no .* host key is known" <<<"$out"; then
    info "First connection to $HOST: check the fingerprint (OVH's KVM console shows it at boot) and answer yes."
    ssh -o ConnectTimeout=15 -o StrictHostKeyChecking=ask -o IdentitiesOnly=yes -i "$KEY" -p 22 "ubuntu@$HOST" true \
      || die "First login as ubuntu failed."
  else
    die "Cannot log in as ubuntu@$HOST with $KEY: $(tail -1 <<<"$out")"
  fi
fi
ok "ubuntu@$HOST answers with your key."

# --- 3. ~/.ssh/config managed block ------------------------------------------------------------------
cfg=~/.ssh/config; begin="# >>> vps-setup $NAME (managed by bootstrap.sh) >>>"; end="# <<< vps-setup $NAME <<<"
touch "$cfg"; chmod 600 "$cfg"
block="$begin
Host $NAME-init
  HostName $HOST
  User ubuntu
  Port 22
  IdentityFile $KEY
  IdentitiesOnly yes
Host $NAME
  HostName $HOST
  User $ADMIN
  Port $PORT
  IdentityFile $KEY
  IdentitiesOnly yes
$end"
tmp="$(mktemp)"
awk -v b="$begin" -v e="$end" '$0 == b {skip=1; next} $0 == e {skip=0; next} !skip' "$cfg" | sed '/./,$!d' > "$tmp"
{ printf '%s\n\n' "$block"; cat "$tmp"; } > "$cfg"   # first: ssh uses the first match
rm -f "$tmp"
ok "$cfg: 'ssh $NAME-init' (setup) and 'ssh $NAME' (after the install)."

# --- 4. deploy key on the VPS ------------------------------------------------------------------------
if [[ -z "$REPO" ]]; then
  url="$(git -C "$REPO_DIR" remote get-url origin 2>/dev/null)"
  REPO="$(sed -E 's#^(git@github\.com:|https://github\.com/|ssh://git@github\.com/)##; s#\.git$##' <<<"$url")"
fi
[[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "Cannot tell the GitHub repo; pass --repo owner/name."
if [[ -z "$TAG" ]]; then
  TAG="$(git -C "$REPO_DIR" describe --tags --exact-match 2>/dev/null || git -C "$REPO_DIR" tag --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -1)"
fi
[[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$ ]] || die "No usable release tag ('$TAG'); pass --tag vX.Y.Z."
info "Repo $REPO, version $TAG."

remote() { ssh "${SSHO[@]}" -o IdentitiesOnly=yes -i "$KEY" -p 22 "ubuntu@$HOST" "$@"; }
pubkey="$(remote 'sudo bash -s' <<'SH'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
command -v git >/dev/null || { apt-get update -q >/dev/null && apt-get install -y -q git >/dev/null; }
install -d -m 700 /root/.ssh
k=/root/.ssh/vps-setup-skill
[ -f "$k" ] || ssh-keygen -q -t ed25519 -N '' -C "root@$(hostname) vps-setup-skill" -f "$k"
if ! grep -q '^Host github-vps-setup$' /root/.ssh/config 2>/dev/null; then
  printf 'Host github-vps-setup\n  HostName github.com\n  User git\n  IdentityFile %s\n  IdentitiesOnly yes\n' "$k" >> /root/.ssh/config
fi
chmod 600 /root/.ssh/config
if ! grep -q '^github.com ssh-ed25519' /root/.ssh/known_hosts 2>/dev/null; then
  key="$(ssh-keyscan -t ed25519 github.com 2>/dev/null)"
  fp="$(ssh-keygen -lf <(echo "$key") | awk '{print $2}')"
  [ "$fp" = "SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU" ] || { echo "GitHub host key mismatch: $fp" >&2; exit 1; }
  echo "$key" >> /root/.ssh/known_hosts
fi
cat "$k.pub"
SH
)" || die "Could not prepare root's deploy key on the VPS."
pubkey="$(tail -1 <<<"$pubkey")"
title="$NAME vps-setup (read-only)"
if command -v gh >/dev/null && gh api "repos/$REPO/keys" >/dev/null 2>&1; then
  if gh api "repos/$REPO/keys" --jq '.[].key' | grep -qF "$(awk '{print $1" "$2}' <<<"$pubkey")"; then
    ok "Deploy key already on $REPO."
  else
    gh api "repos/$REPO/keys" -f title="$title" -f key="$pubkey" -F read_only=true >/dev/null \
      && ok "Deploy key added to $REPO (read-only)." || die "gh could not add the deploy key."
  fi
else
  info "Add this deploy key to GitHub: $REPO > Settings > Deploy keys > Add deploy key,"
  info "title '$title', and leave 'Allow write access' OFF:"
  echo "$pubkey"
  read -rp "Press Enter once it is added. " _ </dev/tty
fi

# --- 5. clone, config.env, start -------------------------------------------------------------------------
remote "sudo bash -s -- '$REPO' '$TAG'" <<'SH' || die "Clone or checkout failed on the VPS (deploy key added? tag exists?)."
set -euo pipefail
repo="$1"; tag="$2"; d=/opt/vps-setup-skill
if [ ! -d "$d/.git" ]; then git clone -q "git@github-vps-setup:$repo.git" "$d"; fi
git -C "$d" fetch -q --tags origin
git -C "$d" -c advice.detachedHead=false checkout -q "$tag"
echo "VPS runs $(git -C "$d" describe --tags)"
SH
remote 'sudo install -m 600 /dev/stdin /opt/vps-setup-skill/ovh-vps-setup/config.env' < "$CONFIG" \
  || die "Could not upload config.env."
ok "config.env uploaded to /opt/vps-setup-skill/ovh-vps-setup/config.env (mode 600)."

if [[ $RUN == no ]]; then
  info "Start the install when ready:  ssh -t $NAME-init sudo bash /opt/vps-setup-skill/ovh-vps-setup/scripts/vps-setup.sh"
  exit 0
fi
info "Starting the install. When 30-ssh asks for the test, run in a SECOND terminal:"
info "  $HERE/bootstrap.sh --test-ssh $HOST"
info "If the connection drops (the reboot after 10-base), go on with:  ssh -t $NAME-init sudo vps-setup"
info "After 30-ssh (port $PORT, ubuntu no longer allowed):              ssh -t $NAME sudo vps-setup"
ssh "${SSHO[@]}" -t -o IdentitiesOnly=yes -i "$KEY" -p 22 "ubuntu@$HOST" \
  'sudo bash /opt/vps-setup-skill/ovh-vps-setup/scripts/vps-setup.sh'
