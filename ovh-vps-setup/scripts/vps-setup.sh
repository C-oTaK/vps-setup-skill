#!/usr/bin/env bash
# One command for the whole install. Remembers which steps finished, so a re-run (after a reboot,
# a fix or a lost connection) picks up where it stopped. Installed as /usr/local/sbin/vps-setup.
#
#   vps-setup [run]           run every step not done yet, in order (reboots once after 10-base
#                             when the new kernel needs it; run it again after the reboot)
#   vps-setup status          which steps are done, which are next
#   vps-setup check [flags]   the read-only prepare check (prepare-check.sh) on this server
#   vps-setup rerun <step>    run one step again (e.g. after changing a setting), even if done
#   vps-setup skip <step>     mark a step done without running it (steps you did by hand);
#                             "skip all" for a server installed by hand before vps-setup existed
#   vps-setup reset <step>    forget that a step is done, so the next run does it again
#
#   --no-reboot               stop instead of rebooting when 10-base needs a reboot
#
# Steps are the NN-*.sh scripts; each is idempotent and can still be run on its own.
set -Eeuo pipefail
SELF="$(readlink -f "$0")"
SCRIPTS="$(dirname "$SELF")"
# shellcheck source=lib.sh
source "$SCRIPTS/lib.sh"

STEPS=(00-preflight 10-base 12-collect 15-bws 20-users 30-ssh 40-firewall 50-docker 60-python 70-openbao
       71-openbao-init 72-vpn 73-openbao-domain 80-backup 85-notify 95-openbao-admin 99-finish)
STATE=/var/lib/vps-setup/steps
RUNS=/var/lib/vps-setup/runs   # "start end step" per step run (epoch seconds), read by vps-audit-watch
MOTD=/etc/update-motd.d/99-vps-setup

step_ok()   { [[ " ${STEPS[*]} " == *" $1 "* ]] || die "Unknown step '$1'. Steps: ${STEPS[*]}"; }
is_done()   { [[ -f "$STATE/$1.done" ]]; }
mark_done() { # step [how]
  install -d -m 755 "$STATE"   # not secret: lets status run without sudo
  printf 'done=%s\nepoch=%s\nhow=%s\nversion=%s\n' "$(date -Is)" "$(date +%s)" "${2:-run}" \
    "$(git -C "$SKILL_DIR" describe --tags --always 2>/dev/null || echo unknown)" > "$STATE/$1.done"
}
next_step() { local s; for s in "${STEPS[@]}"; do is_done "$s" || { echo "$s"; return 0; }; done; return 1; }

# Login banner while the install is unfinished (motd runs for every SSH login, whatever the shell).
motd_on() {
  write_file "$MOTD" 0755 <<'SH' || (( $? == 1 ))
#!/bin/sh
# vps-setup: shown at login until the install is finished.
echo
echo "  vps-setup is not finished. Continue with:  sudo vps-setup"
echo
SH
}
motd_off() { rm -f "$MOTD"; }

install_cmd() {
  [[ "$(readlink -f /usr/local/sbin/vps-setup 2>/dev/null)" == "$SELF" ]] \
    || ln -sfn "$SELF" /usr/local/sbin/vps-setup
}

run_step() { # step
  local s="$1"
  echo; info "===== $s ====="
  # Each step runs in its own bash, from the scripts folder, with the terminal for its prompts.
  # Its time window is logged: vps-audit-watch does not report the root/admin changes a step makes.
  local t0; t0="$(date +%s)"
  install -d -m 755 "$(dirname "$RUNS")"
  echo "$t0 - $s" >> "$RUNS"   # end time added below; "-" = still running
  run_end() { sed -i "s/^$t0 - $s\$/$t0 $(date +%s) $s/" "$RUNS" 2>/dev/null || true; }
  ( cd "$SCRIPTS" && bash "./$s.sh" ) || {
    run_end
    warn "Step $s stopped. Fix what it says, then run:  sudo vps-setup"
    notify error "vps-setup: step **$s** stopped on $(hostname -s)."
    exit 1
  }
  run_end
  mark_done "$s"
}

cmd_status() {
  local s n; n="$(next_step || true)"
  for s in "${STEPS[@]}"; do
    if is_done "$s"; then
      printf '  %b  %-18s %s\n' "${GREEN}done${NC}" "$s" "$(sed -n 's/^done=//p' "$STATE/$s.done")$(grep -q '^how=skip' "$STATE/$s.done" && echo ' (skipped)')"
    elif [[ "$s" == "$n" ]]; then printf '  %b  %s\n' "${YELLOW}next${NC}" "$s"
    else printf '  %s  %s\n' "    " "$s"; fi
  done
  [[ ! -f /var/run/reboot-required ]] || warn "A reboot is pending (kernel or library update)."
  [[ -n "$n" ]] && info "Continue with:  sudo vps-setup" || ok "The install is finished."
}

cmd_run() {
  local reboot=yes s
  [[ "${1:-}" != --no-reboot ]] || reboot=no
  load_config
  install_cmd
  if ! next_step >/dev/null; then ok "Every step is done. 'vps-setup status' lists them."; return 0; fi
  # A finished install that a newer version added steps to: run them only on request.
  if is_done 99-finish; then
    ok "The install is finished. Steps added since: $(for s in "${STEPS[@]}"; do is_done "$s" || printf '%s ' "$s"; done)"
    info "Run one with 'sudo vps-setup rerun <step>', or mark them done with 'sudo vps-setup skip all'."
    return 0
  fi
  motd_on
  for s in "${STEPS[@]}"; do
    is_done "$s" && continue
    run_step "$s"
    # A new kernel from 10-base: reboot now, before SSH moves port and before any secret is typed
    # (secrets kept in RAM would be lost at the reboot).
    if [[ "$s" == 10-base && -f /var/run/reboot-required ]]; then
      if [[ $reboot == yes ]]; then
        warn "10-base installed updates that need a reboot. Rebooting in 15 s (Ctrl-C to stop)."
        warn "Then log in again the same way and run:  sudo vps-setup"
        sleep 15; systemctl reboot; exit 0
      fi
      warn "A reboot is needed: run  sudo reboot , log in again, then  sudo vps-setup"
      exit 0
    fi
  done
  motd_off
  ok "Install finished. 'vps-setup status' lists the steps."
}

[[ "${1:-run}" == status || "${1:-run}" == -h || "${1:-run}" == --help ]] || require_root
case "${1:-run}" in
  run|--no-reboot) [[ "${1:-}" == run ]] && shift; cmd_run "$@" ;;
  status) cmd_status ;;
  check)  shift; exec bash "$SCRIPTS/prepare-check.sh" --config "$SKILL_DIR/config.env" "$@" ;;
  rerun)  step_ok "${2:-}"; load_config; run_step "$2" ;;
  skip)
    if [[ "${2:-}" == all ]]; then   # a server installed by hand, before vps-setup existed
      for s in "${STEPS[@]}"; do is_done "$s" || mark_done "$s" skip; done
      install_cmd; motd_off; ok "Every step marked done (skipped). 'sudo vps-setup rerun <step>' still runs one."
    else step_ok "${2:-}"; mark_done "$2" skip; ok "$2 marked done (skipped)."; fi ;;
  reset)  step_ok "${2:-}"; rm -f "$STATE/$2.done"; ok "$2 will run again at the next 'vps-setup'." ;;
  -h|--help) awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$SELF" ;;
  *) die "Unknown command '$1' (see: vps-setup --help)" ;;
esac
