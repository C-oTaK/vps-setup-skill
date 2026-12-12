#!/usr/bin/env bash
# The one secrets session: every secret the install needs, typed once at hidden prompts, right
# after the reboot. Each is checked on the spot (OVH rights, Drive, Discord), kept in RAM only
# (/run/vps-setup/collect, root only, gone at reboot), and used and shredded by its step later.
# After this, the rest of the install needs no secret from you.
#   - your sudo password (20-users)          - Bitwarden SM token (15-bws, with BWS_ENABLED)
#   - OpenBao admin password (95)            - OVH API keys (73, with OPENBAO_DOMAIN)
#   - Discord webhooks (85, with NOTIFY)     - Google OAuth client + rclone token (80, with Drive)
# For Drive it also builds the rclone config itself (the Drive remote and the crypt remote over
# it) and generates the two crypt passwords, which are never typed. Without Bitwarden SM they are
# shown once here, for your password manager: a backup on Drive cannot be read without them.
# Re-running asks only for what is still missing. Must run in your own terminal, not through Claude.
source "$(dirname "$0")/lib.sh"; require_root; load_config
[[ -t 0 && -t 1 ]] || die "This step asks for secrets: run it in your own terminal (sudo vps-setup)."

ask() { # ask VAR "prompt": hidden, from the terminal
  local v=""; IFS= read -rsp "$2 (hidden): " v </dev/tty; echo >/dev/tty; printf -v "$1" '%s' "$v"
}
ask_twice() { # ask_twice VAR "what" minlen
  local a b
  while :; do
    ask a "$2"; ask b "Same again"
    if [[ "$a" != "$b" ]]; then warn "The two entries differ. Again."
    elif (( ${#a} < $3 )); then warn "Use $3 characters or more (your password manager can generate one)."
    else break; fi
  done
  printf -v "$1" '%s' "$a"
}
have() { [[ -s "$COLLECT_DIR/$1" ]]; }
section() { echo; info "--- $* ---"; }
install -d -m 700 "$OB_RUN"
pw=""; gid=""; gsec=""; gtok=""; u=""; t=""
info "Secrets session: what you type here is kept in RAM until its step uses it. Nothing is shown."

# --- sudo password for ADMIN_USER ----------------------------------------------------------------
if [[ -n "$ADMIN_USER" ]] && ! have admin_password \
   && [[ "$(passwd -S "$ADMIN_USER" 2>/dev/null | awk '{print $2}')" != P ]]; then
  section "Your sudo password ($ADMIN_USER)"
  ask_twice pw "Choose the sudo password for $ADMIN_USER" 12
  printf '%s' "$pw" | collect_put admin_password; unset pw
  ok "Kept for 20-users. Save it in your password manager."
fi

# --- Bitwarden SM token ---------------------------------------------------------------------------
if bws_enabled && [[ ! -s "$BWS_RUN_TOKEN" ]]; then
  section "Bitwarden Secrets Manager"
  ask t "Bitwarden SM access token"
  [[ -n "$t" ]] || die "No token entered."
  install -d -m 700 "$(dirname "$BWS_RUN_TOKEN")"
  ( umask 077; printf '%s' "$t" > "$BWS_RUN_TOKEN" ); unset t
  ok "Kept in RAM; 15-bws checks it can reach the project."
fi

# --- OpenBao admin password -----------------------------------------------------------------------
if [[ ! -f /var/lib/vps-setup/steps/95-openbao-admin.done ]] && ! have openbao_admin_password; then
  section "Your OpenBao admin login (${OPENBAO_ADMIN_USER:-${ADMIN_USER:-admin}})"
  ask_twice pw "Choose the OpenBao password" 16
  printf '%s' "$pw" | collect_put openbao_admin_password; unset pw
  ok "Kept for 95-openbao-admin. Save it in your password manager."
fi

# --- OVH API keys ---------------------------------------------------------------------------------
if [[ -n "${OPENBAO_DOMAIN:-}" ]] && ! have ovh_ini \
   && ! { ob_has certbot && ob_get certbot ovh_ini >/dev/null 2>&1; }; then
  section "OVH API keys (domain $OPENBAO_DOMAIN)"
  ZONE="$(ovh_zone "$OPENBAO_DOMAIN")"
  while :; do
    ask OVH_AK "OVH application key"; ask OVH_AS "OVH application secret"; ask OVH_CK "OVH consumer key"
    missing="$(ovh_missing_rights "$ZONE")"
    if [[ -z "$missing" ]] && ovh_api GET "/domain/zone/$ZONE" >/dev/null; then break; fi
    warn "These keys cannot be used:"; [[ -z "$missing" ]] && warn "  zone $ZONE is not in this OVH account" \
      || while read -r l; do warn "  missing: $l"; done <<<"$missing"
    warn "Make new keys (PREPARE.md step 6), then type them here."
    # A way out: 73-openbao-domain asks for the keys again if none were kept here.
    read -rp "Enter = type keys again, 'skip' = go on without them for now: " a </dev/tty
    if [[ "$a" == skip ]]; then warn "OVH keys skipped: 73-openbao-domain will ask for them."; SKIP_OVH=yes; break; fi
  done
  if [[ "${SKIP_OVH:-}" != yes ]]; then
    printf 'dns_ovh_endpoint = %s\ndns_ovh_application_key = %s\ndns_ovh_application_secret = %s\ndns_ovh_consumer_key = %s\n' \
      "${OVH_API_ENDPOINT:-ovh-eu}" "$OVH_AK" "$OVH_AS" "$OVH_CK" | collect_put ovh_ini
    ok "Keys checked (rights and zone). Kept for 73-openbao-domain."
  fi
  unset OVH_AK OVH_AS OVH_CK
fi

# --- Discord webhooks -----------------------------------------------------------------------------
hook_ok() { # webhook URL exists (GET, nothing posted); URL passed in a RAM curl config
  local cfg="$OB_RUN/hook-curl.$$" r=1
  [[ "$1" =~ ^https://(discord|discordapp)\.com/api/webhooks/[0-9]+/[A-Za-z0-9_-]+$ ]] || return 1
  ( umask 077; printf 'url = "%s"\n' "$1" > "$cfg" )
  curl -fsS --max-time 20 -K "$cfg" 2>/dev/null | jq -e '.id' >/dev/null && r=0
  shred -u "$cfg"; return $r
}
if [[ "${NOTIFY_ENABLED:-no}" == yes && -z "${DISCORD_WEBHOOK_URL:-}" ]] && ! have discord_webhook \
   && ! { ob_has alerts && ob_get alerts webhook_url >/dev/null 2>&1; }; then
  section "Discord alerts"
  until ask u "Webhook URL for errors and warnings"; hook_ok "$u"; do warn "Not a working Discord webhook. Again."; done
  printf '%s' "$u" | collect_put discord_webhook
  while :; do
    ask u "Webhook URL for successes (optional, another channel; Enter to skip)"
    [[ -z "$u" ]] && break
    hook_ok "$u" && { printf '%s' "$u" | collect_put discord_info_webhook; break; }
    warn "Not a working Discord webhook. Again."
  done
  unset u; ok "Webhooks checked. Kept for 85-notify."
fi

# --- Google Drive: rclone config built here -----------------------------------------------------------
RCONF="$OB_RUN/rclone.conf"
if [[ -n "${BACKUP_RCLONE_REMOTE:-}" && ! -s "$RCONF" ]] \
   && ! { ob_has backup && ob_get backup rclone_conf >/dev/null 2>&1; }; then
  section "Google Drive (encrypted offsite backups)"
  command -v rclone >/dev/null || die "rclone is missing: run 10-base first."
  crypt="${BACKUP_RCLONE_REMOTE%%:*}"; drive=gdrive; [[ "$crypt" != gdrive ]] || drive=gdrive-raw
  while :; do
    read -rp "Google OAuth client ID (…apps.googleusercontent.com): " gid </dev/tty
    ask gsec "Google OAuth client secret"
    ask gtok "Token from: rclone authorize \"drive\" \"<client id>\" \"<client secret>\" (the {...} line)"
    if [[ "$gid" != *.apps.googleusercontent.com || -z "$gsec" || "$gtok" != \{*refresh_token*\} ]]; then
      warn "Client ID, secret or token not in the expected form (PREPARE.md step 7). Again."; continue
    fi
    tmp="$OB_RUN/rclone-test.$$"
    ( umask 077; printf '[%s]\ntype = drive\nscope = drive.file\nclient_id = %s\nclient_secret = %s\ntoken = %s\n' \
        "$drive" "$gid" "$gsec" "$gtok" > "$tmp" )
    if out="$(rclone --config "$tmp" lsjson --max-depth 1 "$drive:" 2>&1)"; then shred -u "$tmp"; break; fi
    shred -u "$tmp"; warn "Drive refused: $(tail -1 <<<"$out")"; warn "Check the values, or run rclone authorize again."
  done
  # Two crypt passwords, random, never typed. rclone keeps them obscured (reversible) in its config.
  p1="$(openssl rand -base64 33 | tr -d '\n')"; p2="$(openssl rand -base64 33 | tr -d '\n')"
  {
    printf '[%s]\ntype = drive\nscope = drive.file\nclient_id = %s\nclient_secret = %s\ntoken = %s\n\n' "$drive" "$gid" "$gsec" "$gtok"
    printf '[%s]\ntype = crypt\nremote = %s:vps-backups\nfilename_encryption = standard\ndirectory_name_encryption = true\n' "$crypt" "$drive"
    printf 'password = %s\npassword2 = %s\n' "$(rclone obscure - <<<"$p1")" "$(rclone obscure - <<<"$p2")"
  } | ( umask 077; cat > "$RCONF" )
  unset gsec gtok
  if bws_enabled; then
    ok "rclone config built; 80-backup stores it in OpenBao and Bitwarden SM (crypt passwords included)."
  else
    echo
    warn "Save these two crypt passwords in your password manager NOW (\"$crypt\" password and salt)."
    warn "Without them, the backups on Google Drive cannot be decrypted. They are not shown again."
    printf '  password : %s\n  password2: %s\n' "$p1" "$p2"
    until read -rp "Saved both? Type 'saved': " a </dev/tty; [[ "$a" == saved ]]; do :; done
    clear 2>/dev/null || true
  fi
  unset p1 p2
  ok "rclone config ready in RAM; 80-backup moves it into OpenBao."
fi

echo; ok "Secrets session done. The next steps run without asking for secrets."
