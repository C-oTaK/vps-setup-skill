#!/usr/bin/env bash
# Miniforge (conda-forge only, no Anaconda licence issues) for the claude user,
# plus a default "dev" env with the latest Python on conda-forge.
source "$(dirname "$0")/lib.sh"; require_root; load_config

U="$CLAUDE_USER"
as_user "$U" '
set -euo pipefail
if [[ ! -d ~/miniforge3 ]]; then
  # Only versioned assets ship a .sha256 since 26.9.4-2, so resolve the latest tag
  # from the /releases/latest redirect, then fetch the versioned installer + checksum.
  repo="https://github.com/conda-forge/miniforge"
  v="$(curl -fsSLI -o /dev/null -w "%{url_effective}" "$repo/releases/latest")"; v="${v##*/}"
  [[ "$v" =~ ^[0-9][0-9A-Za-z.-]*$ ]] || { echo "cannot resolve the latest Miniforge release: $v" >&2; exit 1; }
  f="Miniforge3-$v-$(uname)-$(uname -m).sh"
  base="$repo/releases/download/$v"
  d="$(mktemp -d)"; trap "rm -rf -- $d" EXIT
  cd "$d"
  curl -fsSLO "$base/$f" && curl -fsSLO "$base/$f.sha256"
  sha256sum -c "$f.sha256"
  bash "$f" -b -p ~/miniforge3
fi
~/miniforge3/bin/conda init zsh bash >/dev/null
# conda init only edits ~/.zshrc / ~/.bashrc, which non-interactive shells
# (sudo -u claude -i cmd, ssh host cmd) skip: put condabin on PATH for those too.
# Cron reads neither file: cron jobs call ~/miniforge3/bin/conda by its full path.
line='\''case ":$PATH:" in *":$HOME/miniforge3/condabin:"*) ;; *) PATH="$HOME/miniforge3/condabin:$PATH" ;; esac'\''
for rc in ~/.zshenv ~/.profile; do
  grep -qF "miniforge3/condabin" "$rc" 2>/dev/null && continue
  [[ ! -s "$rc" || -z "$(tail -c1 "$rc")" ]] || echo >> "$rc"   # last line without a newline
  echo "$line" >> "$rc"
done
~/miniforge3/bin/conda config --set auto_activate_base false
~/miniforge3/bin/conda config --set channel_priority strict
~/miniforge3/bin/conda update -y -n base --all -q
~/miniforge3/bin/conda env list | grep -q "^dev " || ~/miniforge3/bin/conda create -y -q -n dev python pip
grep -q "conda activate dev" ~/.zshrc || echo "conda activate dev" >> ~/.zshrc
~/miniforge3/bin/conda clean -afy -q >/dev/null   # downloaded packages and tarballs: not needed once installed
~/miniforge3/envs/dev/bin/python --version
'
# Monthly: drop conda's package cache again (it grows with every env created or updated).
home="$(getent passwd "$U" | cut -d: -f6)"
write_file /etc/cron.monthly/conda-clean 0755 <<CONF || (( $? == 1 ))
#!/bin/sh
# Errors go to the journal: journalctl -t conda-clean
[ -x "$home/miniforge3/bin/conda" ] || exit 0
runuser -u "$U" -- "$home/miniforge3/bin/conda" clean -afy -q 2>&1 >/dev/null | logger -t conda-clean
exit 0
CONF
ok "Conda ready. New env per project:  conda create -n <proj> python=3.x"
