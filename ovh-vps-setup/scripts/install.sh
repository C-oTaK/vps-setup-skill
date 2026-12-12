#!/usr/bin/env bash
# Kept for older instructions: the install is now `vps-setup` (scripts/vps-setup.sh), which
# remembers finished steps and continues after a reboot. Same arguments.
exec bash "$(dirname "$0")/vps-setup.sh" "$@"
