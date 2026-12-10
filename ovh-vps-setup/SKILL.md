---
name: ovh-vps-setup
description: Set up and harden a fresh OVH Ubuntu LTS VPS that hosts Claude projects in Docker, with zsh/agnoster, a non-root claude user, Miniforge Python, and OpenBao secrets with backups.
---

# OVH VPS setup for Claude projects

Turns a fresh OVH VPS (Ubuntu 26.04 or 24.04 LTS) into a hardened host where every project runs
in its own Docker Compose stack and gets its secrets from OpenBao.

## What it builds

| Layer | Choice |
|---|---|
| Users | `root` (you, key-only SSH) and `claude` (no sudo, docker group). OVH's `ubuntu` user is locked. |
| Shell | zsh + oh-my-zsh, agnoster theme, plugins git/docker/z |
| SSH | custom port (two-phase switch), key-only, root `prohibit-password`, `AllowUsers root claude`, MaxAuthTries 3, modern KEX/ciphers, local port-forward only |
| Firewall | UFW deny-in, SSH rate limited, 80/443 only when `OPEN_WEB_PORTS=yes` |
| Intrusion | fail2ban on the systemd journal: `sshd` (aggressive) + `recidive` (1 week), ban via UFW |
| Updates | unattended security upgrades, no auto-reboot |
| Kernel | sysctl network hardening, swap file |
| Docker | official repo, Compose plugin, `daemon.json` with default bind `127.0.0.1`, log rotation, `no-new-privileges`, live-restore |
| Python | Miniforge (conda-forge only) for `claude`, `dev` env with latest Python |
| Secrets | OpenBao in Docker, raft storage, auto-unseal (static key) or manual, `127.0.0.1:8200` + internal `secrets` network, KV v2, file audit log |
| Backup | daily raft snapshot (systemd timer), 14 days local, encrypted copy on Google Drive via rclone crypt |
| Private access (optional) | Tailscale: OpenBao reachable from your tailnet only, HTTPS via `tailscale serve`, Funnel off |
| Secret escrow (optional) | secrets generated on the server go straight to a Bitwarden Secrets Manager project via `bws`, never printed |

Layout of the skill:

```
config.env.example      copy to config.env and fill in
scripts/install.sh      runs all steps in order
scripts/00..90-*.sh     one step each, idempotent, can be re-run
scripts/openbao-backup.sh, bao-unseal.sh   installed onto the server
templates/openbao/      compose.yaml + openbao.hcl
templates/project/      compose.yaml starter for a new project
```

## Instructions for Claude

Work with the person step by step. Nothing here is undoable once SSH is locked, so explain each
step before running it and read its output before the next one.

### 0. Before the VPS exists
- Ask for their laptop public key (`cat ~/.ssh/id_ed25519.pub`; create one with
  `ssh-keygen -t ed25519` if missing). Never ask for a private key.
- In the OVH order, pick Ubuntu 26.04 LTS (24.04 if Docker has no 26.04 packages yet) and paste
  that public key. OVH's default login is `ubuntu` with sudo.
- Choose `SSH_PORT` (high, unused, not 2222). With OVH's Edge Network Firewall (control panel >
  Network), allow 22 and `SSH_PORT` during setup, then only `SSH_PORT` (and 80/443 later).
- Choose `OPENBAO_AUTO_UNSEAL` now. Changing it after init needs a seal migration.
- Ask whether they want **Bitwarden Secrets Manager** to receive the generated secrets (recommended
  if they use Bitwarden). If yes, walk them through the setup below before step 1.

#### Bitwarden Secrets Manager setup (optional, `BWS_ENABLED=yes`)
Done by the person in the Bitwarden web app; never ask them to paste the token into the chat.
1. Create a free **organization** (or use an existing one) and turn on **Secrets Manager** for it
   (product switcher, top left). The free plan is enough.
2. **Projects** > New project: `vps`.
3. **Machine accounts** > New machine account: `claude-vps`. In its **Projects** tab add `vps` with
   **Can read, write**, and nothing else.
4. Its **Access tokens** tab > Create access token, with an expiry (e.g. 30 days). Copy it to their
   password manager for now; it is typed only at the hidden prompt of `15-bws.sh` on the VPS.
5. `config.env`: `BWS_ENABLED="yes"`. `BWS_PROJECT_NAME="vps"` is the default (the script finds
   the project's ID itself; set `BWS_PROJECT_ID` only if two projects share the name). Add
   `BWS_SERVER_URL="https://vault.bitwarden.eu"` if their account is on the EU cloud
   (they log in at vault.bitwarden.eu).
6. `BWS_KEEP_TOKEN`: `no` (default) keeps the token in RAM only until reboot or `bws-forget`;
   `yes` keeps it in `/etc/bws/token` (root, 0600) for later re-runs.

Secrets stored, as `<SERVER_HOSTNAME>/<name>` in that project:

| Secret | Written by |
|---|---|
| `github-ssh-key` (claude's private GitHub key) | `20-users.sh`, when the key is created |
| `openbao-seal-key` (base64, auto-unseal only) | `70-openbao.sh`, when the key is created |
| `openbao-recovery-keys` or `openbao-unseal-keys`, `openbao-root-token` | `71-openbao-init.sh`, at init |
| `rclone-conf` (Drive token + crypt passwords) | `80-backup.sh`, re-run after `rclone config` |

When setup is done: run `bws-forget` on the server and revoke the access token in Bitwarden
(machine account > Access tokens), unless they chose to keep it.

### 1. Clone the repository and configure
The skill lives in a private GitHub repo (`<owner>/vps-setup-skill`), cloned as root into
`/opt/vps-setup-skill`. The VPS reads it with its own **read-only deploy key**, so no personal
credential goes on the server.
```bash
ssh ubuntu@<ip>
sudo -i
apt-get update && apt-get install -y git
ssh-keygen -t ed25519 -N '' -C "root@$(hostname) vps-setup-skill" -f ~/.ssh/vps-setup-skill
cat ~/.ssh/vps-setup-skill.pub
```
The person adds that public key in GitHub: repo > Settings > Deploy keys > Add, **without** write
access. Then:
```bash
cat >> ~/.ssh/config <<'EOF'
Host github-vps-setup
  HostName github.com
  User git
  IdentityFile ~/.ssh/vps-setup-skill
  IdentitiesOnly yes
EOF
ssh-keyscan -t ed25519 github.com | ssh-keygen -lf -   # must print SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU
ssh-keyscan -t ed25519 github.com >> ~/.ssh/known_hosts
git clone git@github-vps-setup:<owner>/vps-setup-skill.git /opt/vps-setup-skill
cd /opt/vps-setup-skill && git tag --sort=-v:refname | head   # list versions
git checkout v1.0.0                                      # the version to run
cd ovh-vps-setup && cp config.env.example config.env && chmod 600 config.env && nano config.env
./scripts/00-preflight.sh
```
`config.env` is in `.gitignore`, so `git pull` never touches it. Do not use `curl | bash`: the
scripts are cloned, read and then run.

**Release tags are the versions.** The VPS always runs a checked-out tag: stable `vX.Y.Z` from
`main`, or `vX.Y.Z-beta.N` from `develop` to try a prerelease. `git describe --tags` shows which
one is running.

**Updating later:** read the release notes on GitHub, then
```bash
cd /opt/vps-setup-skill && git fetch --tags
git checkout v1.1.0                                   # the new tag
diff ovh-vps-setup/config.env.example ovh-vps-setup/config.env   # new settings to copy over
```
and re-run the steps that changed; every step is idempotent. To roll back, check out the previous tag.

### 2. Run the steps
Either `./scripts/install.sh` as root (already `sudo -i` from step 1), or one at a time (preferred the first time):

| Step | Notes |
|---|---|
| `10-base.sh` | updates, packages, swap, auto-updates, sysctl |
| `15-bws.sh` | only with `BWS_ENABLED=yes`: installs a pinned, checksum-verified `bws`, asks for the access token (hidden) and checks it can reach the project |
| `20-users.sh` | key for root, creates claude, oh-my-zsh for both, prints the claude GitHub public key |
| `30-ssh.sh` | **lockout risk.** Phase 1 listens on 22 and `SSH_PORT`. The person must log in from a second terminal with `ssh -p <port> root@<ip>` and `ssh -p <port> claude@<ip>` before typing yes; phase 2 then closes 22. Keep the first session open until a fresh login works. |
| `40-firewall.sh` | UFW + fail2ban |
| `50-docker.sh` | Docker + hardened daemon + `secrets` network |
| `60-python.sh` | Miniforge for claude |
| `70-openbao.sh` | starts OpenBao. With auto-unseal it creates the seal key once and prints it in base64 (or stores it in Bitwarden SM): the person saves it in their password manager (needed for any restore). |
| `71-openbao-init.sh` | interactive: shows 5 keys (recovery keys with auto-unseal, unseal keys otherwise) + root token **once**, or with Bitwarden SM stores them there without showing them (if storing fails it falls back to showing them). The person stores them in a password manager. Never write them to disk, a chat, or a file. |
| `72-tailscale.sh` | only with `TAILSCALE_ENABLED=yes`: installs Tailscale, prints a login URL the person opens to approve the server, then serves OpenBao on the tailnet (see section 7) |
| `80-backup.sh` | backup timer; then configure Google Drive (below) |
| `90-audit.sh` | read-only checks; every line should pass |

After step 30, log in as `root` on `SSH_PORT`. Then remove OVH's default user:
`deluser --remove-home ubuntu`. Laptop `~/.ssh/config`: `Host vps`, `HostName <ip>`, `Port <port>`, `User root`.

### 3. GitHub access for claude
`20-users.sh` prints `~claude/.ssh/id_ed25519_github.pub`. Recommend adding it as a **deploy key**
(read-only, one repo) for each repo the VPS pulls. Use an account SSH key only if the person
accepts that it opens every repo of the account. Test: `sudo -iu claude ssh -T git@github.com`.

### 4. Google Drive backup (rclone crypt)
Snapshots are a few KB to a few MB, so Drive's free 15 GB is plenty. On a headless server:
1. On the laptop (rclone installed): `rclone authorize "drive"` and copy the token it prints.
2. On the VPS: `rclone config --config /etc/openbao-backup/rclone.conf`
   - new remote `gdrive`, type `drive`, scope `drive.file`, answer **No** to auto config, paste the token.
   - new remote `gdrive-crypt`, type `crypt`, remote `gdrive:vps-backups`, generate strong passwords.
     **Store both crypt passwords in the password manager** or the offsite copy is unreadable.
3. `systemctl start openbao-backup && journalctl -u openbao-backup -n 20`
4. `rclone --config /etc/openbao-backup/rclone.conf ls gdrive-crypt:openbao`

What is needed to restore: a snapshot + the seal key (auto-unseal) or 3 unseal keys (manual), from
the password manager, + the crypt passwords if it comes from Drive. The seal key is never part of
the backup. Restore drill (do it once):
```bash
BAO_TOKEN=<admin token> bao operator raft snapshot restore -force /openbao/backup/<file>.snap
```

### 5. After a reboot
With auto-unseal OpenBao unlocks itself. With manual unseal run `bao-unseal` and enter 3 of the 5
keys; projects that need secrets fail until then. `90-audit.sh` shows "Reboot not pending" when a kernel update is waiting.

### 6. Adding a project
```bash
sudo -iu claude
cd ~/projects && git clone git@github.com:<owner>/<repo>.git && cd <repo>
cp /opt/vps-setup-skill/ovh-vps-setup/templates/project/compose.yaml .   # if the repo has none
docker compose up -d --build
```
Rules for every project:
- Publish ports on `127.0.0.1` only. Web exposure goes through a reverse proxy (Caddy) on 80/443.
- Join the external `secrets` network only if the app reads OpenBao (`BAO_ADDR=http://openbao:8200`).
- Give each project its own OpenBao policy and token (or AppRole) limited to `secret/data/<project>/*`.
  Never hand out the root token.
- Python work outside containers: `conda create -n <project> python=3.x`.

### 7. OpenBao over Tailscale (optional, `TAILSCALE_ENABLED=yes`)
Lets the person (and their other machines) use OpenBao without an SSH tunnel, while it stays off
the internet. Before running `72-tailscale.sh`:
1. Create a Tailscale account (free plan is fine) and install Tailscale on their laptop.
2. Admin console > **DNS**: enable **MagicDNS** and **HTTPS Certificates** (needed for the TLS cert).
3. Recommended, after the script ran, admin console > **Access controls**: replace the default
   allow-all so only their own user reaches the VPS, and only on the OpenBao port and `SSH_PORT`:
   ```json
   "hosts":  { "vps": "<the server's 100.x.y.z address, from `tailscale ip -4`>" },
   "grants": [ { "src": ["<their login email>"], "dst": ["vps"], "ip": ["tcp:8200", "tcp:<SSH_PORT>"] } ]
   ```
   plus whatever rules their other devices need.

What the script does: joins the tailnet through a login URL (no auth key to store), keeps OpenBao
bound to `127.0.0.1`, and runs `tailscale serve --https=8200` so `https://<name>.<tailnet>.ts.net:8200`
reaches it with a valid certificate. Funnel (public sharing) is switched off explicitly and the audit
checks it. From the laptop: `export BAO_ADDR=https://<name>.<tailnet>.ts.net:8200; bao login`, UI at `/ui`.
After it works, in the admin console disable key expiry for the server (Machines > ... > Disable key
expiry) or it drops off the tailnet when its key expires. Turn it off again with
`TAILSCALE_OPENBAO=no` and a re-run, or `tailscale down`.

## Security notes to tell the person
- `claude` needs no sudo: cloning into its home and `docker compose` (docker group) cover the work.
  Docker group membership is root-equivalent, so this stops accidents but is not a hard boundary.
  Stronger option: rootless Docker for `claude` (more networking work).
- Auto-unseal keeps the seal key on the server: whoever gets root or a full disk copy of
  `/opt/openbao` can read every secret. It protects backups (the key is not in them), not the live box.
- Docker ignores UFW for published ports. The `"ip": "127.0.0.1"` default plus the audit check is what
  keeps containers private; `0.0.0.0:` publishes are flagged.
- OpenBao listens without TLS because it is reachable only from the host and an internal network.
  Use `ssh -p <port> -L 8200:127.0.0.1:8200 root@<ip>` to open the UI at http://localhost:8200,
  or the Tailscale URL (TLS by Tailscale) when section 7 is on.
- Tailscale: the tailnet becomes part of the trust boundary. Anyone or any device in it that the
  access rules allow can reach OpenBao's login page (still needs a token) and sshd (still needs a
  key). Tailscale adds its own firewall rules for `tailscale0`, so UFW does not filter tailnet
  traffic: the Tailscale access rules are the control. Keep them tight, keep the tailnet to the
  person's own devices, and protect the Tailscale account with 2FA.
- After `71-openbao-init.sh`, create a personal auth method (userpass) and revoke the root token.
- Bitwarden SM: the access token is never on a command line, in a file in the repo, or in
  `config.env`. Scope the machine account to the one project and give the token an expiry. `bws`
  only accepts a secret's value as an argument, so while each store call runs (about a second)
  the value is visible in the process list to local users. The only other account, `claude`, is
  already root-equivalent through the docker group, so this adds no new exposure; do not add other
  users while the token is on the server.

## Troubleshooting
- Locked out of SSH: OVH control panel > VPS > KVM console (root has no password by default: use
  OVH rescue mode, or set one with `passwd` while you still have access), fix
  `/etc/ssh/sshd_config.d/00-hardening.conf`, `sshd -t && systemctl restart ssh`, check `ufw status`.
- Banned yourself: `fail2ban-client set sshd unbanip <ip>`.
- OpenBao unhealthy: `docker logs openbao`, `bao status` (sealed with auto-unseal = check the key
  file mount and `/opt/openbao/config/openbao.hcl`; manual = run `bao-unseal`).
- Backup failed: `journalctl -u openbao-backup`; it skips when sealed.
- Agnoster shows broken symbols: install a Powerline / Nerd Font in the laptop terminal.
