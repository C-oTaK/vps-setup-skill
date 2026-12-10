#!/usr/bin/env bash
# Settings of this server, kept in OpenBao (vps-setup-skill/config/init). Installed as
# /usr/local/sbin/vps-config by 71-openbao-init.sh.
#   vps-config show              print the settings the scripts use
#   vps-config export > file     write them out as a config.env (to edit, then import)
#   vps-config import <file>     store a config.env in OpenBao (asks for an admin token)
#   vps-config forget-file       verify the import, then shred the local config.env
set -Eeuo pipefail
source /etc/vps-setup/skill.env   # SKILL_DIR
source "$SKILL_DIR/scripts/lib.sh"; require_root
cfg="$SKILL_DIR/config.env"
case "${1:-}" in
  show|export) ob_get init config_env ;;
  import)      [[ -n "${2:-}" ]] || die "usage: vps-config import <file>"; config_import "$2" ;;
  forget-file)
    [[ -f "$cfg" ]] || { info "No $cfg: nothing to delete."; exit 0; }
    [[ "$(ob_get init config_env | config_settings)" == "$(config_settings < "$cfg")" ]] \
      || die "$cfg differs from OpenBao: run 'vps-config import $cfg' first."
    if grep -qE "^(${CONFIG_SECRET_KEYS})=..+" "$cfg"; then
      ob_get alerts webhook_url >/dev/null 2>&1 || die "The Discord webhook in $cfg is not in OpenBao yet (run 85-notify.sh)."
    fi
    shred -u "$cfg"; ok "Deleted $cfg. Settings now come from OpenBao only (vps-config show)."
    ;;
  *) sed -n '2,8p' "$0"; exit 1 ;;
esac
