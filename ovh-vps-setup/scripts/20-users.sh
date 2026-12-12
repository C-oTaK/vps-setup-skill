#!/usr/bin/env bash
# Your login (ADMIN_USER: sudo with a password; or root when empty), root, and claude (no sudo,
# docker group added in 50-docker.sh). zsh + oh-my-zsh + agnoster for each. GitHub SSH key for claude.
source "$(dirname "$0")/lib.sh"; require_root; load_config

GITHUB_ED25519_FP="SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU"  # published by GitHub

add_key() { # home owner
  install -d -m 700 -o "$2" -g "$2" "$1/.ssh"
  local ak="$1/.ssh/authorized_keys"
  touch "$ak"; grep -qxF "$ADMIN_SSH_PUBKEY" "$ak" || echo "$ADMIN_SSH_PUBKEY" >> "$ak"
  chown "$2:$2" "$ak"; chmod 600 "$ak"
}

# root: key-only when ROOT_SSH_LOGIN=yes; with ADMIN_USER and ROOT_SSH_LOGIN=no, 30-ssh.sh refuses
# root logins and the key only serves until then.
add_key /root root
chsh -s /usr/bin/zsh root

# Your own login, with sudo. sudo asks for this account's password (never passwordless): you set
# it at a hidden prompt the first time. SSH itself stays key-only.
if [[ -n "$ADMIN_USER" ]]; then
  if ! id "$ADMIN_USER" &>/dev/null; then
    adduser --disabled-password --gecos "" --shell /usr/bin/zsh "$ADMIN_USER"; ok "created $ADMIN_USER"
  fi
  chsh -s /usr/bin/zsh "$ADMIN_USER"
  AH="$(user_home "$ADMIN_USER")"
  add_key "$AH" "$ADMIN_USER"
  chmod 750 "$AH"
  usermod -aG sudo "$ADMIN_USER"
  if [[ "$(passwd -S "$ADMIN_USER" | awk '{print $2}')" != P ]]; then
    if pw="$(collected admin_password)"; then   # typed in 12-collect.sh
      printf '%s:%s\n' "$ADMIN_USER" "$pw" | chpasswd || die "Could not set the password of $ADMIN_USER."
      unset pw; ok "Sudo password of $ADMIN_USER set (from the secrets session)."
    else
      info "Choose the sudo password for $ADMIN_USER (save it in your password manager)."
      until passwd "$ADMIN_USER"; do warn "Try again."; done
    fi
  fi
  collect_forget admin_password
fi

# claude: no password, no sudo.
if ! id "$CLAUDE_USER" &>/dev/null; then
  adduser --disabled-password --gecos "" --shell /usr/bin/zsh "$CLAUDE_USER"; ok "created $CLAUDE_USER"
fi
chsh -s /usr/bin/zsh "$CLAUDE_USER"
add_key "/home/$CLAUDE_USER" "$CLAUDE_USER"
chmod 750 "/home/$CLAUDE_USER"
gpasswd -d "$CLAUDE_USER" sudo &>/dev/null || true
rm -f "/etc/sudoers.d/$CLAUDE_USER"

# OVH's default 'ubuntu' user: remove its passwordless sudo and lock it. Delete it once your
# login works:  deluser --remove-home ubuntu
rm -f /etc/sudoers.d/90-cloud-init-users
id ubuntu &>/dev/null && usermod -L ubuntu

install_omz() { # user home
  local u="$1" h="$2"
  if [[ ! -d "$h/.oh-my-zsh" ]]; then
    as_user "$u" 'tmp=$(mktemp) && curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh -o "$tmp" && RUNZSH=no CHSH=no sh "$tmp" --unattended && rm -f "$tmp"'
  fi
  # zsh-autosuggestions: shows the last matching command in grey as you type (right arrow takes
  # it). Not bundled with oh-my-zsh, so cloned once into its custom plugins folder.
  local as="$h/.oh-my-zsh/custom/plugins/zsh-autosuggestions"
  if [[ ! -d "$as" ]]; then
    as_user "$u" "git clone -q --depth 1 https://github.com/zsh-users/zsh-autosuggestions '$as'" \
      || die "Could not download zsh-autosuggestions for $u."
  fi
  local rc="$h/.zshrc"
  sed -i 's/^ZSH_THEME=.*/ZSH_THEME="agnoster"/' "$rc"
  # history-substring-search (bundled): type part of a command, then up/down arrows go through
  # the earlier commands that contain it.
  sed -i 's/^plugins=(.*)/plugins=(git docker docker-compose sudo history z zsh-autosuggestions history-substring-search)/' "$rc"
  grep -q '^DEFAULT_USER=' "$rc" || echo "DEFAULT_USER=\"$u\"  # hides user@host in agnoster" >> "$rc"
  # clear keeps the scrollback (only the screen is cleared).
  grep -qxF "alias clear='clear -x'" "$rc" || echo "alias clear='clear -x'" >> "$rc"
  chown "$u:$u" "$rc"
}
install_omz root /root
[[ -z "$ADMIN_USER" ]] || install_omz "$ADMIN_USER" "$(user_home "$ADMIN_USER")"
install_omz "$CLAUDE_USER" "/home/$CLAUDE_USER"

# GitHub key for claude
CH="/home/$CLAUDE_USER"
if [[ ! -f "$CH/.ssh/id_ed25519_github" ]]; then
  as_user "$CLAUDE_USER" "ssh-keygen -t ed25519 -N '' -C '$CLAUDE_USER@$SERVER_HOSTNAME github' -f ~/.ssh/id_ed25519_github"
  if bws_enabled; then
    bws_login
    bws_put "$(bws_key github-ssh-key)" "Private SSH key of $CLAUDE_USER for GitHub (~/.ssh/id_ed25519_github)" \
      < "$CH/.ssh/id_ed25519_github" \
      || warn "Not stored in Bitwarden SM. The key stays in $CH/.ssh/id_ed25519_github; a new one can be made any time."
  fi
fi
write_file "$CH/.ssh/config" 0600 <<CONF || (( $? == 1 ))
Host github.com
  HostName github.com
  User git
  IdentityFile ~/.ssh/id_ed25519_github
  IdentitiesOnly yes
CONF
chown "$CLAUDE_USER:$CLAUDE_USER" "$CH/.ssh/config"

# Pin GitHub's host key only if it matches the published fingerprint.
kh="$CH/.ssh/known_hosts"
if ! grep -q '^github.com ssh-ed25519' "$kh" 2>/dev/null; then
  key=$(ssh-keyscan -t ed25519 github.com 2>/dev/null)
  fp=$(ssh-keygen -lf <(echo "$key") | awk '{print $2}')
  [[ "$fp" == "$GITHUB_ED25519_FP" ]] || die "GitHub host key fingerprint mismatch ($fp). Stop."
  echo "$key" >> "$kh"; chown "$CLAUDE_USER:$CLAUDE_USER" "$kh"; chmod 644 "$kh"
fi

install -d -o "$CLAUDE_USER" -g "$CLAUDE_USER" -m 750 "$CH/projects"

echo
ok "Users ready. Add this key to GitHub (repo Deploy key = read-only per repo, recommended):"
cat "$CH/.ssh/id_ed25519_github.pub"
info "Prompt shows '?' instead of arrows? Install the MesloLGS NF font on the computer you connect from (SKILL.md, Troubleshooting)."
