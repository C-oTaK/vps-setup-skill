#!/usr/bin/env bash
# Short-lived OpenBao tokens for this server's jobs (backup, alerts, certbot, vpn, init, bitwarden).
# Installed as /usr/local/sbin/vps-job-token by 71-openbao-init.sh.
#
#   vps-job-token <job>            print a new token for <job> (valid 1 h at most) on stdout
#   vps-job-token setup <job>      (admin) create or update the job's policy and AppRole and give it
#                                  a new login; every older login of that job stops working
#   vps-job-token reset <job>|all  same as setup: use it when a job says its login was refused, or
#                                  "all" after restoring a snapshot (RESTORE.md, A5)
#   vps-job-token migrate          (admin) move every old 32-day job token in /etc/vps-setup/tokens
#                                  to an AppRole login, then revoke the old token
#   vps-job-token status           which jobs have a login on this server
#
# How it works: each job is an AppRole "job-<job>" whose token can read only config/<job> (plus a
# few extras, see job_policy). On disk, root-only, there is a role_id and ONE single-use secret_id
# in /etc/vps-setup/approle/<job>/. Each run:
#   1. logs in with them (the secret_id is used up by that login) and gets a token that lives 1 h
#      at most; the caller revokes it when it ends;
#   2. makes the next secret_id, saves it, and destroys any other secret_id of that role.
# So a copy of the file works once at most: if someone else uses it first, the job's next login is
# refused and the job fails with a Discord alert; if the job runs first, the copy is dead. Any extra
# secret_id minted with a stolen login is destroyed by the job's next run.
# Honest limit: root on this server can read the current file at any time, or wait for the job.
# This limits what a one-time copy (an old backup of /etc, a leaked file, a short intrusion) can do,
# and makes its use visible; it does not stop an attacker who keeps root.
set -Eeuo pipefail
umask 077
CREDS=/etc/vps-setup/approle
OLD_TOKENS=/etc/vps-setup/tokens   # periodic tokens of earlier versions
MOUNT=vps-setup-skill
JOBS_RE='^[a-z][a-z0-9-]{0,31}$'

die() { echo "vps-job-token: $*" >&2; exit 1; }
# bx [token|-] bao-args...: bao inside the OpenBao container. The token travels by env name only;
# "-" = no token (login). Secrets go on stdin ("-" arguments), never on a command line.
bx() {
  local t="$1"; shift
  if [[ "$t" == - ]]; then
    docker exec -i -e BAO_ADDR=http://127.0.0.1:8200 openbao bao "$@"
  else
    BAO_TOKEN="$t" BAO_ADDR=http://127.0.0.1:8200 docker exec -i -e BAO_TOKEN -e BAO_ADDR openbao bao "$@"
  fi
}
job_ok() { [[ "${1:-}" =~ $JOBS_RE ]] || die "job name must be lowercase letters, digits and '-' (got '${1:-}')."; }

# Policy of a job: read its own path (backup: also write it, and take snapshots), rotate its own login.
job_policy() {
  local j="$1"
  if [[ "$j" == backup ]]; then
    # Also writes back rclone's refreshed Drive token, and takes raft snapshots.
    echo "path \"$MOUNT/data/config/$j\" { capabilities = [\"read\", \"create\", \"update\"] }"
    echo 'path "sys/storage/raft/snapshot" { capabilities = ["read"] }'
  else
    echo "path \"$MOUNT/data/config/$j\" { capabilities = [\"read\"] }"
  fi
  cat <<HCL
# Rotate its own single-use login (make the next secret_id, list and destroy the others).
# Fixed settings only: a stolen login cannot ask for a reusable or longer-lived secret_id.
path "auth/approle/role/job-$j/secret-id" {
  capabilities = ["update", "list"]
  denied_parameters = {
    "num_uses"          = []
    "ttl"               = []
    "cidr_list"         = []
    "token_bound_cidrs" = []
    "metadata"          = []
  }
}
path "auth/approle/role/job-$j/secret-id-accessor/destroy" { capabilities = ["update"] }
HCL
}

# save_sid <job> <secret_id>: atomic write, so a crash never leaves half a file.
save_sid() {
  local d="$CREDS/$1" tmp
  tmp="$(mktemp "$d/.secret_id.XXXXXX")"
  printf '%s\n' "$2" > "$tmp" && mv -f "$tmp" "$d/secret_id" || { rm -f "$tmp"; return 1; }
}

# new_sid <token> <job>: make the next secret_id with <token>, save it, destroy every other one.
new_sid() {
  local t="$1" j="$2" out sid acc a
  out="$(bx "$t" write -format=json -f "auth/approle/role/job-$j/secret-id" </dev/null)" || return 1
  sid="$(jq -r '.data.secret_id // empty' <<<"$out")"; acc="$(jq -r '.data.secret_id_accessor // empty' <<<"$out")"
  unset out
  [[ -n "$sid" && -n "$acc" ]] || return 1
  save_sid "$j" "$sid" || return 1
  unset sid
  # Any other secret_id of this role was not made by this run: destroy it.
  while read -r a; do
    [[ -n "$a" && "$a" != "$acc" ]] || continue
    bx "$t" write "auth/approle/role/job-$j/secret-id-accessor/destroy" secret_id_accessor="$a" </dev/null >/dev/null \
      || echo "vps-job-token: could not destroy an extra login of job $j (accessor $a)" >&2
  done < <(bx "$t" list -format=json "auth/approle/role/job-$j/secret-id" </dev/null 2>/dev/null | jq -r '.[]?' 2>/dev/null)
}

# --- a job's token ---------------------------------------------------------------------------------
cmd_token() {
  local j="$1" d out t rid sid
  job_ok "$j"; d="$CREDS/$j"
  [[ -s "$d/role_id" && -s "$d/secret_id" ]] || die "no login for job '$j' on this server (sudo vps-job-token setup $j, with an admin token)."
  # One run at a time per job: the secret_id works only once.
  install -d -m 755 /run/lock
  exec 9>"/run/lock/vps-job-token.$j.lock"
  flock -w 120 9 || die "another run of job '$j' holds its login for over 2 minutes."
  rid="$(<"$d/role_id")"; sid="$(<"$d/secret_id")"
  out="$(jq -cn --arg r "$rid" --arg s "$sid" '{role_id: $r, secret_id: $s}' | bx - write -format=json auth/approle/login - 2>&1)" || {
    unset sid
    if grep -qiE 'invalid (role or )?secret id|invalid secret_id|failed to validate' <<<"$out"; then
      die "OpenBao refused the login of job '$j': its one-time secret_id was already used or destroyed. If no other run of this job was interrupted, someone else may have used a copy of $d/secret_id. Check the OpenBao audit log, then: sudo vps-job-token reset $j"
    fi
    die "login of job '$j' failed: $(head -c 300 <<<"$out")"
  }
  unset sid
  t="$(jq -r '.auth.client_token // empty' <<<"$out")"; unset out
  [[ -n "$t" ]] || die "login of job '$j' returned no token."
  # The old secret_id is used up now: save the next one before anything else.
  if ! new_sid "$t" "$j"; then
    bx "$t" token revoke -self </dev/null >/dev/null 2>&1 || true
    die "job '$j' logged in but could not save its next login: run sudo vps-job-token reset $j"
  fi
  printf '%s\n' "$t"
}

# --- admin: setup / reset / migrate ----------------------------------------------------------------
ADMIN=""
admin_token() {
  [[ -n "$ADMIN" ]] && return 0
  if [[ -n "${BAO_TOKEN:-}" ]]; then ADMIN="$BAO_TOKEN"
  elif [[ -n "$(find /run/vps-setup/setup-token -mmin -115 2>/dev/null)" ]] && bx "$(</run/vps-setup/setup-token)" token lookup </dev/null >/dev/null 2>&1; then
    ADMIN="$(</run/vps-setup/setup-token)"
  else
    local name pw
    read -rp "OpenBao admin login name (or just Enter to paste a token): " name </dev/tty >/dev/tty 2>&1
    if [[ -z "$name" ]]; then
      read -rsp "OpenBao admin token (hidden): " ADMIN </dev/tty; echo >/dev/tty
    else
      [[ "$name" =~ ^[a-z][a-z0-9._-]{0,63}$ ]] || die "not a login name."
      read -rsp "Password for $name (hidden): " pw </dev/tty; echo >/dev/tty
      # The password goes to OpenBao on stdin ("password=-"), never on a command line.
      ADMIN="$(printf '%s' "$pw" | bx - write -field=token "auth/userpass/login/$name" password=-)" || { unset pw; die "login refused."; }
      unset pw
      # This login's token is only for this command: revoked when it ends.
      trap 'bx "$ADMIN" token revoke -self </dev/null >/dev/null 2>&1 || true' EXIT
    fi
  fi
  bx "$ADMIN" token lookup </dev/null >/dev/null 2>&1 || die "that OpenBao admin token does not work."
}

cmd_setup() {
  local j="$1" d rid sid out
  job_ok "$j"; admin_token; d="$CREDS/$j"
  bx "$ADMIN" auth list -format=json </dev/null | jq -e '."approle/"' >/dev/null \
    || bx "$ADMIN" auth enable approle </dev/null >/dev/null || die "could not enable the AppRole login method."
  job_policy "$j" | bx "$ADMIN" policy write "job-$j" - >/dev/null || die "could not write policy job-$j."
  # Tokens: 1 h at most, usable only from 127.0.0.1 (inside the OpenBao container, where every job
  # runs its bao calls). secret_id: one use, same address only, no expiry (some jobs run every few
  # weeks only, e.g. certificate renewal).
  bx "$ADMIN" write "auth/approle/role/job-$j" token_policies="job-$j" token_type=service \
    token_ttl=1h token_max_ttl=1h token_bound_cidrs=127.0.0.1/32 \
    secret_id_num_uses=1 secret_id_ttl=0 secret_id_bound_cidrs=127.0.0.1/32 </dev/null >/dev/null \
    || die "could not write AppRole job-$j."
  rid="$(bx "$ADMIN" read -field=role_id "auth/approle/role/job-$j/role-id" </dev/null)" || die "could not read the role_id of job-$j."
  install -d -m 700 "$CREDS" "$d"
  printf '%s\n' "$rid" > "$d/role_id"
  # A fresh secret_id, made with the admin token; then every other one of this role is destroyed.
  exec 9>"/run/lock/vps-job-token.$j.lock"; flock -w 120 9 || die "job '$j' is running: try again in a minute."
  new_sid "$ADMIN" "$j" || die "could not make a login for job $j."
  # The old periodic token of this job, if any: revoked (it revokes itself) and deleted.
  if [[ -s "$OLD_TOKENS/$j" ]]; then
    bx "$(<"$OLD_TOKENS/$j")" token revoke -self </dev/null >/dev/null 2>&1 || true
    shred -u "$OLD_TOKENS/$j" 2>/dev/null || rm -f "$OLD_TOKENS/$j"
    echo "Old 32-day token of job '$j' revoked and deleted."
  fi
  rmdir "$OLD_TOKENS" 2>/dev/null || true
  echo "Job '$j': AppRole login ready (tokens of 1 h, single-use secret_id in $d)."
}

cmd_migrate() {
  local f n=0
  admin_token
  [[ "$(readlink -f "$0")" == /usr/local/sbin/vps-job-token ]] || install -m 0750 "$0" /usr/local/sbin/vps-job-token
  for f in "$OLD_TOKENS"/*; do
    [[ -e "$f" ]] || continue
    local j; j="$(basename "$f")"
    [[ "$j" =~ $JOBS_RE ]] || { echo "skipped $f (not a job name)" >&2; continue; }
    cmd_setup "$j"; n=$((n + 1))
  done
  echo "Migrated $n job(s). Old tokens left in $OLD_TOKENS: $(ls -A "$OLD_TOKENS" 2>/dev/null | wc -l)."
}

cmd_status() {
  local d
  for d in "$CREDS"/*/; do
    [[ -d "$d" ]] || continue
    if [[ -s "$d/role_id" && -s "$d/secret_id" ]]; then echo "ok        $(basename "$d")"
    else echo "MISSING   $(basename "$d") (sudo vps-job-token reset $(basename "$d"))"; fi
  done
  for d in "$OLD_TOKENS"/*; do [[ -e "$d" ]] && echo "OLD TOKEN $(basename "$d") (sudo vps-job-token migrate)"; done
  return 0
}

[[ $EUID -eq 0 ]] || die "run as root."
case "${1:-}" in
  setup|reset)
    [[ -n "${2:-}" ]] || die "usage: vps-job-token $1 <job>|all"
    if [[ "$2" == all ]]; then
      n=0
      for d in "$CREDS"/*/; do [[ -d "$d" ]] && { cmd_setup "$(basename "$d")"; n=$((n + 1)); }; done
      echo "$n job(s) have a new login."
    else
      cmd_setup "$2"
    fi ;;
  migrate)     cmd_migrate ;;
  status)      cmd_status ;;
  ""|-h|--help) sed -n '2,14p' "$0"; exit 2 ;;
  *)           cmd_token "$1" ;;
esac
