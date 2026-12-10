#!/usr/bin/env bash
# Miniforge (conda-forge only, no Anaconda licence issues) for the claude user,
# plus a default "dev" env with the latest Python on conda-forge.
source "$(dirname "$0")/lib.sh"; require_root; load_config

U="$CLAUDE_USER"
as_user "$U" '
set -euo pipefail
if [[ ! -d ~/miniforge3 ]]; then
  f="Miniforge3-$(uname)-$(uname -m).sh"
  base="https://github.com/conda-forge/miniforge/releases/latest/download"
  d="$(mktemp -d)"; trap "rm -rf -- $d" EXIT
  cd "$d"
  curl -fsSLO "$base/$f" && curl -fsSLO "$base/$f.sha256"
  sha256sum -c "$f.sha256"
  bash "$f" -b -p ~/miniforge3
fi
~/miniforge3/bin/conda init zsh bash >/dev/null
~/miniforge3/bin/conda config --set auto_activate_base false
~/miniforge3/bin/conda config --set channel_priority strict
~/miniforge3/bin/conda update -y -n base --all -q
~/miniforge3/bin/conda env list | grep -q "^dev " || ~/miniforge3/bin/conda create -y -q -n dev python pip
grep -q "conda activate dev" ~/.zshrc || echo "conda activate dev" >> ~/.zshrc
~/miniforge3/envs/dev/bin/python --version
'
ok "Conda ready. New env per project:  conda create -n <proj> python=3.x"
