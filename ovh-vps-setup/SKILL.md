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
| Users | your login `ADMIN_USER` (key-only SSH, sudo with a password), `root` (no SSH login by default) and `claude` (no sudo, docker group). OVH's `ubuntu` user is locked, then deleted by `99-finish.sh`. |
| Shell | zsh + oh-my-zsh, agnoster theme, plugins git/docker/z, autosuggestions (earlier commands in grey) and history-substring-search (up/down arrows), `clear` keeps the scrollback |
| SSH | custom port (two-phase switch), key-only, root refused (`ROOT_SSH_LOGIN=no`), `AllowUsers <you> claude`, MaxAuthTries 3, modern KEX/ciphers, local port-forward only |
| Firewall | UFW deny-in, SSH rate limited, 80/443 only when `OPEN_WEB_PORTS=yes` |
| Intrusion | fail2ban on the systemd journal: `sshd` (aggressive) + `recidive` (1 week), ban via UFW |
| Updates | unattended security upgrades, no auto-reboot |
| Kernel | sysctl network hardening, swap file |
| Docker | official repo, Compose plugin, `daemon.json` with default bind `127.0.0.1`, log rotation, `no-new-privileges`, live-restore |
| Python | Miniforge (conda-forge only) for `claude`, `dev` env with latest Python |
| Secrets | OpenBao in Docker, raft storage, auto-unseal (static key) or manual, `127.0.0.1:8200` + internal `secrets` network, KV v2, file audit log |
| Backup | daily raft snapshot (systemd timer), 14 days local, encrypted copy on Google Drive via rclone crypt (7 days) |
| Private access (optional) | self-hosted OpenVPN with its own CA, one profile per device, revocation, auto-renewed server certificates; OpenBao over the tunnel only, with TLS, optionally on your own domain with Let's Encrypt |
| Secret escrow (optional) | secrets generated on the server go straight to a Bitwarden Secrets Manager project via `bws`, never printed |

Layout of the skill:

```
config.env.example      copy to config.env for the first run (imported into OpenBao, then deleted)
PREPARE.md              step-by-step preparation of keys, DNS, tokens and the VPS, before the install
scripts/prepare-check.sh  read-only check that all of it is ready (config, downloads, DNS, OVH, Drive, Discord, VPS)
scripts/vps-setup.sh    runs all steps in order and remembers progress (install.sh still works)
scripts/00..99-*.sh     one step each (incl. 95-openbao-admin, 99-finish), idempotent, can be re-run
scripts/openbao-backup.sh, bao-unseal.sh   installed onto the server
templates/openbao/      compose.yaml + openbao.hcl
templates/project/      compose.yaml starter for a new project
```

## Instructions for Claude

Work with the person step by step. Nothing here is undoable once SSH is locked, so explain each
step before running it and read its output before the next one.

### 0. Prepare everything first (PREPARE.md)
Before anything runs on the server, walk the person through `PREPARE.md` one step at a time. It
lists every external element (key, config, VPS, DNS, OVH keys, Drive, Discord, Bitwarden) and a
check for each. Rules for you:
- Skip the steps for features they turned off. At each step, explain what it is and why it is
  needed, wait for them to say it is done, then verify it.
- Run `scripts/prepare-check.sh` yourself for the non-secret checks (no flags, `--host <ip>`) when
  you have a shell on their computer. For the secret checks (`--ovh`, `--google`, `--discord`,
  `--bws`), ask them to run it in their own terminal and tell you the PASS/FAIL lines, never the
  values.
- Do not move on while a check shows FAIL.
- Never ask for, accept or repeat a secret in the chat. If one is pasted, tell them to rotate it
  (delete it at its source and make a new one).
- Facts to keep in mind: ask for the public key only (`cat ~/.ssh/id_ed25519.pub`, never a private
  key); Ubuntu 26.04 LTS, or 24.04 if Docker has no 26.04 packages yet; OVH's default login is
  `ubuntu` with sudo; `SSH_PORT` is high, unused, not 2222; with OVH's Edge Network Firewall, allow
  22 and `SSH_PORT` during setup, then only `SSH_PORT` (and 80/443 later); decide
  `OPENBAO_AUTO_UNSEAL` now, because changing it after init needs a seal migration; ask whether
  they want **Bitwarden Secrets Manager** for the generated secrets (recommended if they use
  Bitwarden), and if yes use the setup below.
- When every check passes, go on to step 1.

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
   `yes` also stores it in OpenBao (`vps-setup-skill/config/bitwarden`) so timer jobs can save renewals.

Secrets stored, as `<SERVER_HOSTNAME>/<name>` in that project:

| Secret | Written by |
|---|---|
| `github-ssh-key` (claude's private GitHub key) | `20-users.sh`, when the key is created |
| `openbao-seal-key` (base64, auto-unseal only) | `70-openbao.sh`, when the key is created |
| `openbao-recovery-keys` or `openbao-unseal-keys`, `openbao-root-token` | `71-openbao-init.sh`, at init |
| `rclone-conf` (Drive token + crypt passwords) | `80-backup.sh`, re-run after `rclone config` |
| `discord-webhook` | `85-notify.sh` |
| `discord-info-webhook` | `85-notify.sh` (only with `DISCORD_INFO_WEBHOOK_URL`) |
| `vpn-ca` (CA cert + key), `vpn-tls-crypt-key`, `vpn-server-cert`, `vpn-openbao-tls` | `72-vpn.sh` when the CA is created; the two server certs again at each renewal |
| `vpn-client-<name>.ovpn` (one per device; deleted on revoke) | `vpn-client add` / `renew` / `revoke` |
| `ovh-dns-api` (certbot-dns-ovh keys) | `73-openbao-domain.sh` |

Renewals run from a timer, without a person at the prompt: they reach Bitwarden only when the
token is kept on the server (`BWS_KEEP_TOKEN=yes`); otherwise they log "Not saved to Bitwarden SM"
and the person can run `vpn-client backup` after `15-bws.sh` when they want a fresh copy.

When setup is done: `99-finish.sh` does the `bws-forget` part (removes the token from the server's
RAM) unless `BWS_KEEP_TOKEN=yes`. The person still revokes the access token in Bitwarden
(machine account > Access tokens). `bws-forget` also exists as a tool to run by hand.

### 1. Bootstrap from your computer (bootstrap.sh)
The skill lives in a private GitHub repo (`<owner>/vps-setup-skill`), cloned as root into
`/opt/vps-setup-skill`. The VPS reads it with its own **read-only deploy key**, so no personal
credential goes on the server.

After PREPARE.md, on the person's computer (WSL, Linux or macOS), from their clone of the repo:
```bash
./ovh-vps-setup/scripts/bootstrap.sh --host <ip>
```
Options: `--tag vX.Y.Z`, `--repo owner/name`, `--config FILE`, `--no-run` (prepare everything but
do not start the install). What it does, in order:
1. Old host keys: after an OVH reinstall, the VPS has a new key. It removes the stale entries for
   the VPS from `known_hosts`, with the person's OK.
2. First login as `ubuntu`, with your key. The person confirms the server's fingerprint.
3. A managed block in `~/.ssh/config` with `<name>-init` (`ubuntu`, port 22) and `<name>`
   (`ADMIN_USER`, `SSH_PORT`). `<name>` is `SERVER_HOSTNAME`. The person's own entries are never touched.
4. On the VPS: root's read-only deploy key, `/root/.ssh/config`, and GitHub's host key, checked
   against the published fingerprint. The public key is added to the repo with `gh` when it is
   installed. Otherwise it is printed, and the person adds it by hand (repo > Settings > Deploy
   keys) with write access OFF.
5. Clones the repo into `/opt/vps-setup-skill` at the same version the person runs locally (the
   exact tag, else the latest `vX.Y.Z`), uploads `config.env` with mode 600, then starts
   `sudo vps-setup` in that terminal.

If the connection drops (for example at the reboot after `10-base`), go on with
`ssh -t <name>-init sudo vps-setup` before `30-ssh`, and `ssh -t <name> sudo vps-setup` after it.

#### By hand (without bootstrap.sh)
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
vps-config export > /root/config.env && diff ovh-vps-setup/config.env.example /root/config.env
# new settings? edit /root/config.env, then: vps-config import /root/config.env && shred -u /root/config.env
```
and re-run the steps that changed; every step is idempotent. To roll back, check out the previous tag.

### 2. Run the steps

#### How Claude drives the install
- Claude guides PREPARE.md. When it has a shell on the person's computer (Remote Control), it may
  run `prepare-check.sh` (non-secret checks) and `bootstrap.sh --host <ip> --no-run`.
- The install itself is run by the person, in their own terminal: `ssh -t <name>-init sudo vps-setup`.
  It includes the `12-collect` secrets session and, without Bitwarden SM, the one-time display of
  the seal and init keys. Claude must never see or type secrets.
- Claude can follow progress with `ssh <name>-init vps-setup status` (no sudo needed) before
  `30-ssh`, and `ssh <name> vps-setup status` after.
- For the `30-ssh` test, the person runs `bootstrap.sh --test-ssh <ip>` (it asks the sudo password).

The first time, run (as root or with sudo):
```bash
sudo bash /opt/vps-setup-skill/ovh-vps-setup/scripts/vps-setup.sh
```
It installs itself as `vps-setup`, so afterwards just `sudo vps-setup`. (`scripts/install.sh` still
works: it calls `vps-setup.sh`.)

- It runs every step that is not done yet, in order, and remembers finished steps in
  `/var/lib/vps-setup/steps`.
- If a step stops, fix what it says and run `sudo vps-setup` again. It continues at that step.
- After `10-base`, if the updates need a reboot, it reboots by itself after 15 seconds. That is
  before the SSH port changes and before any secret is typed. Until the install is finished, every
  login shows the banner "vps-setup is not finished". The person logs in the same way and runs
  `sudo vps-setup` again. With `--no-reboot` it stops instead of rebooting.
- Optional steps whose feature is off (`15-bws`, `72-vpn`, `73-openbao-domain`, `85-notify`) still
  count as done. After turning a feature on later, run `sudo vps-setup rerun <step>`.
- Right after `10-base` (and its reboot), `12-collect` is the one secrets session: the person types
  every secret once, at hidden prompts, in their own terminal (never through Claude). Steps run on
  their own still prompt as before.
- Still interactive: without Bitwarden SM, the OpenBao seal key (`70`) and init keys (`71`), shown
  once. The `30-ssh` second-terminal test is covered by `bootstrap.sh --test-ssh <ip>`.
- A finished install that gains new steps in a later version does not run them by itself: use
  `sudo vps-setup rerun <step>`.

| Command | What it does |
|---|---|
| `sudo vps-setup` (or `run`) | runs every step not done yet |
| `vps-setup status` | shows done and next steps (works without sudo) |
| `sudo vps-setup check` | runs `prepare-check.sh` with this server's `config.env` |
| `sudo vps-setup rerun <step>` | runs one step again, even if done |
| `sudo vps-setup skip <step>` | marks a step done without running it (steps done by hand). `skip all` marks every step done, for a server installed by hand before `vps-setup` existed: nothing runs, and `rerun <step>` still works later |
| `sudo vps-setup reset <step>` | forgets that a step is done, so the next run does it again |

Running a step script by hand still works, but it does not update the progress. The steps:

| Step | Notes |
|---|---|
| `10-base.sh` | updates, packages, hostname (`SERVER_HOSTNAME`, kept across reboots; empty keeps OVH's `vps-xxxxxxxx`), swap, auto-updates, sysctl, journal cap (`JOURNAL_MAX_USE`), unused services off (`TRIM_SERVICES`) |
| `12-collect.sh` | **the one secrets session.** Refuses to run without a terminal: the person runs `sudo vps-setup` in their own terminal, never through Claude. Asks once, at hidden prompts, only for features that are on and only what is still missing: `ADMIN_USER` sudo password (twice, 12+ characters), Bitwarden SM token (`BWS_ENABLED`), OpenBao admin password (twice, 16+), OVH API keys (`OPENBAO_DOMAIN`; checked on the spot: rights read back from OVH and the zone must be in the account, it asks again if not), Discord webhooks (`NOTIFY_ENABLED`; checked to exist, nothing is posted), Google OAuth client ID + secret + `rclone authorize` token (`BACKUP_RCLONE_REMOTE`; tested by listing Drive). For Drive it builds the rclone config itself (see section 4). Everything is kept in RAM (`/run/vps-setup/collect`, root only, gone at reboot); each later step uses and shreds its value and `99-finish` shreds anything left. |
| `15-bws.sh` | only with `BWS_ENABLED=yes`: installs a pinned, checksum-verified `bws`, asks for the access token (hidden) and checks it can reach the project |
| `20-users.sh` | creates your login (`ADMIN_USER`) with sudo and asks for its sudo password (hidden; save it in the password manager), creates claude, key for root, oh-my-zsh for all three, prints the claude GitHub public key |
| `30-ssh.sh` | **lockout risk.** Phase 1 listens on 22 and `SSH_PORT`, root still allowed, and now waits. The person runs `bootstrap.sh --test-ssh <ip>` in a second terminal on their computer: it makes fresh logins as `ADMIN_USER` and `claude` on `SSH_PORT` and runs `sudo -v` (they type the sudo password there). `30-ssh` sees the markers it leaves and goes on by itself. Or they test by hand and type `yes`; `no` stops. Phase 2 then closes 22 and refuses root logins (`ROOT_SSH_LOGIN=no`). Keep the first session open until a fresh login works. |
| `40-firewall.sh` | UFW + fail2ban |
| `50-docker.sh` | Docker + hardened daemon + `secrets` network (no automatic prune: clean up by hand) |
| `60-python.sh` | Miniforge for claude, package cache cleaned (monthly too) |
| `70-openbao.sh` | starts OpenBao. With auto-unseal it creates the seal key once and prints it in base64 (or stores it in Bitwarden SM): the person saves it in their password manager (needed for any restore). |
| `71-openbao-init.sh` | interactive: shows 5 keys (recovery keys with auto-unseal, unseal keys otherwise) + root token **once**, or with Bitwarden SM stores them there without showing them (if storing fails it falls back to showing them). The person stores them in a password manager. Never write them to disk, a chat, or a file. |
| `72-vpn.sh` | only with `VPN_ENABLED=yes`: OpenVPN server, CA and TLS front for OpenBao (see section 7) |
| `73-openbao-domain.sh` | only with `OPENBAO_DOMAIN` set: creates (or corrects) the DNS A record to the VPN address through the OVH API, then gets the Let's Encrypt certificate for OpenBao on the VPN (see section 8) |
| `80-backup.sh` | backup timer; then configure Google Drive (below) |
| `90-audit.sh` | read-only checks; every line should pass |
| `95-openbao-admin.sh` | your own OpenBao login (userpass) with an `admin` policy, named `OPENBAO_ADMIN_USER` or else `ADMIN_USER`. The password is typed twice at a hidden prompt (16+ characters); the person saves it in the password manager. It tests the login, then revokes every root token. Options: `--keep-root`, `--new-password`. A new root token can be made later with 3 of the 5 keys: `bao operator generate-root`. With Bitwarden SM it also removes the dead root token from there. Without the 2-hour setup token it asks for the root token; an empty answer skips the step (admin login already made by hand). |
| `99-finish.sh` | clean-up: deletes `config.env` after verifying the import (`vps-config forget-file`); removes the Bitwarden token from RAM unless `BWS_KEEP_TOKEN=yes` (the person still revokes it in Bitwarden); revokes the setup token; deletes OVH's `ubuntu` account, but only once a login as `ADMIN_USER` is proven (run via sudo from it, or a key login in the SSH log since `30-ssh`) and no `ubuntu` session is open. Otherwise it says how to finish later: `sudo vps-setup rerun 99-finish`. Then it runs `90-audit` and reminds about a pending reboot. |

After step 30, log in as `ADMIN_USER` on `SSH_PORT` and become root with `sudo -i` (all scripts and
helpers below run as root). `99-finish.sh` removes OVH's default user once your login is proven.
Your computer's `~/.ssh/config`: `Host vps`, `HostName <ip>`, `Port <port>`, `User <ADMIN_USER>`.

### 3. GitHub access for claude
`20-users.sh` prints `~claude/.ssh/id_ed25519_github.pub`. Recommend adding it as a **deploy key**
(read-only, one repo) for each repo the VPS pulls. Use an account SSH key only if the person
accepts that it opens every repo of the account. Test: `sudo -iu claude ssh -T git@github.com`.

### 4. Google Drive backup (rclone crypt)
Snapshots are a few KB to a few MB, so Drive's free 15 GB is plenty.

**Automatic path (default).** The person prepares the Google OAuth client and the
`rclone authorize` token (PREPARE.md, step 7). During `12-collect` they type the client ID, the
client secret and the token at hidden prompts. The step tests them by listing Drive, then builds
the rclone config itself: a `gdrive` remote (type `drive`, scope `drive.file`) and the crypt remote
named by `BACKUP_RCLONE_REMOTE`, over `gdrive:vps-backups`. The two crypt passwords are generated
on the server, never typed. With Bitwarden SM, `80-backup` stores the config there (secret
`rclone-conf`). Without it, they are shown ONCE in the person's terminal and the person types
`saved` after putting them in the password manager. Without them the offsite copy is unreadable.
Then `80-backup.sh` moves the config into OpenBao and shreds it.

**Doing it by hand / changing it later.** On a headless server:
1. On your computer (rclone installed): `rclone authorize "drive"` and copy the token it prints.
2. On the VPS, write the config in RAM: `install -d -m 700 /run/vps-setup && rclone config --config /run/vps-setup/rclone.conf`
   - new remote `gdrive`, type `drive`, scope `drive.file`, answer **No** to auto config, paste the token.
   - new remote `gdrive-crypt`, type `crypt`, remote `gdrive:vps-backups`, generate strong passwords.
     **Store both crypt passwords in the password manager** (or Bitwarden SM, automatic when
     enabled) or the offsite copy is unreadable.
3. Re-run `80-backup.sh`: it moves that file into OpenBao (`vps-setup-skill/config/backup`) and
   shreds it. Each backup run fetches it into RAM and writes back rclone's refreshed Drive token.
4. `systemctl start openbao-backup && journalctl -u openbao-backup -n 20`

Two remotes are needed: `gdrive` alone is not enough. The backup writes to `BACKUP_RCLONE_REMOTE`
(`gdrive-crypt:openbao` by default), so without the crypt remote it fails with
`didn't find section in config file`; `80-backup.sh` now refuses to import a config without it.

To change the rclone config after the import (it is no longer on disk), fetch it back into RAM
with a short-lived token of the backup job, edit it, and re-run `80-backup.sh`:
```bash
install -d -m 700 /run/vps-setup
export BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN="$(vps-job-token backup)"
docker exec -e BAO_TOKEN -e BAO_ADDR openbao bao kv get -mount=vps-setup-skill -field=rclone_conf config/backup \
  | (umask 077; cat > /run/vps-setup/rclone.conf)
docker exec -e BAO_TOKEN -e BAO_ADDR openbao bao token revoke -self; unset BAO_TOKEN
rclone config --config /run/vps-setup/rclone.conf
```

**Layout and retention.** Every run copies its three files (snapshot, `.sha256`, config `.tgz`)
into the same Drive folder (`gdrive:vps-backups/<scrambled>`): names carry the date and time, so
one folder per day would add nothing, and crypt would scramble its name anyway. Files older than
`BACKUP_REMOTE_DAYS` (7 by default) are deleted at the end of each run; they go to Drive's trash,
emptied by Google after 30 days. To change the number of days on a running server, as root (`sudo -i`):
```bash
vps-config export > /root/config.env
sed -i 's/^BACKUP_REMOTE_DAYS=.*/BACKUP_REMOTE_DAYS="7"/' /root/config.env   # the new number of days
vps-config import /root/config.env && shred -u /root/config.env              # asks for an admin token
vps-setup rerun 80-backup                                                    # rewrites /etc/openbao-backup/backup.env
```
The next nightly run (or `systemctl start openbao-backup`) applies it.

Restoring is documented step by step, in plain words, in [RESTORE.md](RESTORE.md): same server,
disaster recovery on a fresh VPS, from the crypt remote with only the two crypt passwords, and a safe
periodic restore drill. In short, a restore needs a snapshot + the **original** keys (the seal key
with auto-unseal, or 3 of the 5 unseal keys), from the password manager, + the crypt passwords if it
comes from Drive. The seal key is never part of the backup. Do the drill (RESTORE.md, section E)
once after setup and every few months. `sudo vps-backup-verify` checks in one command that the
offsite copy can be read and is intact.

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

### 7. OpenVPN and OpenBao over the VPN (optional, `VPN_ENABLED=yes`)
Lets the person reach OpenBao (and SSH) from their devices through an encrypted tunnel, with no
SSH port-forward and no third-party service. Everything is open source and runs on the VPS.

What `72-vpn.sh` sets up:
- a private CA with easy-rsa (ECDSA P-384) in `/etc/openvpn/pki`, root only;
- OpenVPN on `VPN_PROTO`/`VPN_PORT` (UDP 1194 by default): tls-crypt (unauthenticated packets are
  dropped before any TLS), TLS 1.2+, AES-256-GCM or ChaCha20, client certificates checked against
  a revocation list on every connect;
- a split tunnel: devices only route the VPN subnet through it, and the server does no routing or
  NAT, so the VPN reaches this server and nothing else;
- OpenBao stays bound to `127.0.0.1:8200`. stunnel serves it with TLS on port 8443, and UFW opens
  that port **on the tunnel interface only**. Its certificate comes from the same CA, valid for
  `10.8.0.1` and `openbao.vpn` (or a Let's Encrypt one with a domain, section 8).

Certificates and renewal:

| Certificate | Lifetime | Renewal |
|---|---|---|
| VPN CA | 10 years | manual (rebuild the PKI and re-issue profiles); the audit warns 60 days ahead |
| VPN server | 90 days | **automatic**: the weekly `vpn-maintain.timer` renews it when under 60 days remain (about every 30 days) and restarts OpenVPN; devices reconnect by themselves |
| OpenBao TLS (VPN CA) | 90 days | **automatic**, same timer, restarts stunnel |
| OpenBao TLS (Let's Encrypt, section 8) | 90 days | **automatic** by `certbot.timer` |
| Device profiles | 825 days (~2 years) | manual: `vpn-client renew <name>` gives a new profile; the audit warns 60 days ahead |
| Revocation list | 180 days | **automatic**, re-signed weekly |

`vpn-client renew-server` forces the server renewals, `vpn-client list` shows every expiry date.
The CA key has no passphrase so this runs unattended; it is root-only (and in Bitwarden SM if enabled).

If OVH's Edge Network Firewall is on, allow `VPN_PROTO`/`VPN_PORT` there too.

Devices: one profile per device, so a lost device can be cut off alone.
```bash
vpn-client add pc            # writes ~<ADMIN_USER>/vpn-clients/pc.ovpn (holds that device's key)
scp -P <SSH_PORT> <ADMIN_USER>@<ip>:vpn-clients/pc.ovpn .   # from your computer
shred -u ~<ADMIN_USER>/vpn-clients/pc.ovpn                  # then on the server
vpn-client list
vpn-client renew pc          # certificate close to expiry: new profile, old one revoked
vpn-client revoke pc         # lost or retired device
```
Import the `.ovpn` in any OpenVPN client: OpenVPN Connect, the `openvpn` package, NetworkManager,
Tunnelblick or OpenVPN for Android. Treat the file like a private key (password manager or an
encrypted disk), or keep it in Bitwarden SM, where `vpn-client` saves it when enabled.

Using OpenBao through the tunnel, from your computer:
```bash
scp -P <SSH_PORT> <ADMIN_USER>@<ip>:/etc/openvpn/server/ca.crt ~/.config/vps-vpn-ca.crt
export BAO_ADDR=https://10.8.0.1:8443 BAO_CACERT=~/.config/vps-vpn-ca.crt
bao login                              # token
bao login -method=userpass username=<name>   # your own login from 95-openbao-admin
```
For the web UI at `https://10.8.0.1:8443/ui`, import that `ca.crt` as a trusted authority in the
browser (or accept the warning after checking the fingerprint). SSH also works through the tunnel:
`ssh -p <SSH_PORT> <ADMIN_USER>@10.8.0.1`.

Turning it off: `VPN_ENABLED=no` stops nothing by itself; run
`systemctl disable --now openvpn-server@server stunnel@openbao vpn-maintain.timer`,
`ufw delete allow <VPN_PORT>/<VPN_PROTO>` and `ufw delete allow in on tun0 to any port 8443 proto tcp`.

### 8. A domain for OpenBao on the VPN (optional, `OPENBAO_DOMAIN`)
With a domain at OVH, OpenBao on the VPN gets a normal name and a Let's Encrypt certificate that
every browser and `bao` trust, e.g. `https://bao.example.com:8443`. It still works **only on the
VPN**: the name points to the VPN address and no port is opened on the internet.

1. **DNS record.** `73-openbao-domain.sh` creates (or corrects) the `A` record
   `OPENBAO_DOMAIN` -> the VPN address through the OVH API, with the same keys as step 2. It
   refreshes the zone and changes nothing else in it. If a stray doubled record
   `<domain>.<zone>` exists (typed in the sub-domain field by mistake), it warns: the person
   deletes it by hand. If the API refuses to list records, it falls back to telling the person how
   to set the record by hand: OVH control panel > Domain names > the zone > DNS zone > Add an
   entry > `A`: sub-domain `bao`, target **`10.8.0.1`** (the VPN address, not the VPS public IP: the name must
   only lead somewhere through the VPN). Some home routers and DNS filters
   (Pi-hole, "DNS rebinding protection") hide answers with private addresses; if the name does not
   resolve on a device, add `10.8.0.1 bao.example.com` to its hosts file.
2. **OVH API keys** for the DNS-01 challenge, with the smallest rights OVH allows: open
   https://eu.api.ovh.com/createToken/ (Canada: ca.api.ovh.com), validity "Unlimited" (or a date,
   then renew the keys before it), and exactly these rights, with your zone instead of `example.com`:
   ```
   GET     /domain/zone/
   GET     /domain/zone/example.com/*
   POST    /domain/zone/example.com/*
   PUT     /domain/zone/example.com/*
   DELETE  /domain/zone/example.com/*
   GET     /auth/currentCredential      (optional: lets the checks read these rights back)
   ```
   That lets certbot add and remove its temporary TXT record in this one zone and nothing else in
   the OVH account. Keep the first line: the certbot-dns-ovh packaged in Ubuntu lists the zones
   (`GET /domain/zone/`) to find yours, and without it certbot stops with
   `403 Client Error: Forbidden for url: https://eu.api.ovh.com/1.0/domain/zone/`. OVH cannot add a
   right to existing keys: create new ones, then run `73-openbao-domain.sh --new-keys`, which asks
   for them again and replaces the copies in OpenBao and Bitwarden SM. The person types the application key, application secret and consumer key at
   the hidden prompts of `12-collect` (or of `73-openbao-domain.sh` when run alone); never in the chat. They are kept in OpenBao
   (`vps-setup-skill/config/certbot`) and Bitwarden SM when enabled; certbot gets them in RAM
   (`/run/vps-setup/ovh.ini`) only during a renewal, through its pre/post hooks.
   certbot-dns-ovh does not delete the `_acme-challenge` TXT records it creates (its cleanup finds
   nothing and reports success), so the post hook runs `acme-dns-cleanup` first: it deletes every
   `_acme-challenge` TXT record in the zones the keys manage, refreshes them, and sends a Discord
   warning if one cannot be deleted. Records left by earlier versions go at the next renewal, or
   with `sudo /etc/letsencrypt/renewal-hooks/pre/10-ovh-ini && sudo /etc/letsencrypt/renewal-hooks/post/10-ovh-ini`.
3. `config.env`: `OPENBAO_DOMAIN="bao.example.com"`, then
   run `73-openbao-domain.sh`. It gets the certificate, installs it for stunnel and checks a renewal
   dry run. `certbot.timer` renews it; its deploy hook restarts stunnel.

On your computer, with the VPN up: `export BAO_ADDR=https://bao.example.com:8443` (no `BAO_CACERT`
needed). The VPN itself keeps using its private CA.

Privacy: every Let's Encrypt certificate is published in public Certificate Transparency logs, so
the name `bao.example.com` becomes public. It only points to a private address, so that reveals the
name, not a way in. Pick a name that says nothing you mind.

### 9. Settings and secrets live in OpenBao (no secrets in files)
`config.env` is only the first-run bootstrap. `71-openbao-init.sh` imports it into OpenBao, and from
then on every script and timer job reads what it needs from OpenBao at run time. After the install,
`99-finish.sh` deletes `config.env` (`vps-config forget-file` verifies the import first; it can also be run by hand).

| OpenBao path (KV v2 mount `vps-setup-skill`) | Holds | Read by (job login in `/etc/vps-setup/approle/`) |
|---|---|---|
| `config/init` | settings from `config.env` (no secrets) | every script re-run (`init`) |
| `config/backup` | rclone.conf: Drive token + crypt passwords | `openbao-backup` (`backup`, also writes back the refreshed Drive token) |
| `config/alerts` | Discord webhooks (alerts, successes) | `vps-notify` (`alerts`) |
| `config/vpn` | VPN CA private key | `vpn-client` (`vpn`) |
| `config/certbot` | OVH API keys | certbot pre-hook (`certbot`) |
| `config/bitwarden` | Bitwarden SM token (only with `BWS_KEEP_TOKEN=yes`) | jobs that save renewals (`bitwarden`) |

Each job has its own OpenBao login (AppRole `job-<name>`, managed by `vps-job-token`). On disk,
root-only, there is only a role_id and a **single-use** secret_id. Each run of the job trades them
for a token that reads only its own path, works only from this server (bound to 127.0.0.1, where
the OpenBao container runs every `bao` call), lives 1 hour at most and is revoked as soon as the run
ends; the same run saves the next secret_id and destroys any other one of that job.
Fetched secrets stay in memory, or in RAM under `/run/vps-setup` when a tool needs a file, and are
removed when the job ends. `vps-config show | export | import <file>` manages the settings.

What this buys, plainly: a copy of a job's file (an old backup of `/etc`, a leaked file, a short
intrusion) works **once** at most. If someone uses it before the job, the job's next login is
refused, the job fails and Discord says so (and `vps-audit-watch` reports the refused login); if
the job runs first, the copy is dead. What it cannot do: stop someone who **keeps** root on the
server, who can read the next secret_id or wait for the job (see "Honest limit" below).
- `sudo vps-job-token status`: which jobs have a login. `sudo vps-job-token reset <job>` (asks your
  OpenBao admin login): a fresh login for a job whose login was refused; all older ones stop working.
- Upgrading from 32-day tokens (`/etc/vps-setup/tokens/`): re-run `71-openbao-init` (it moves every
  job and revokes the old tokens), then `80-backup` and `85-notify` to update the installed jobs.

What still lives on disk, by necessity, all root-only:
- the OpenBao auto-unseal key (OpenBao cannot unseal itself from its own contents; manual unseal
  is the alternative, at the cost of nothing working after a reboot until someone unseals);
- the job logins above (the "secret zero" every vault needs, kept as narrow as possible: single-use,
  bound to 127.0.0.1, one path each);
- private keys of running services: OpenVPN server and tls-crypt keys, OpenBao TLS key, SSH host
  keys, `claude`'s GitHub key (the programs read them from disk at start);
- with `NOTIFY_FALLBACK=yes` (default), copies of both Discord webhooks (`/etc/vps-notify/webhook`
  and `info-webhook`), used only when OpenBao is down, sealed or unreachable so messages still go out.

Honest limit: with auto-unseal, root on this server can reach everything anyway. The gain is that
secrets are no longer loose files that leak through copies, backups or mistakes, and each job sees
only its own secret.

### 10. Discord alerts (optional, `NOTIFY_ENABLED=yes`)
Two webhooks, ideally in two channels. Discord: channel > Edit Channel > Integrations > Webhooks >
New Webhook > Copy URL. Put the alerts one in `DISCORD_WEBHOOK_URL` and the successes one in
`DISCORD_INFO_WEBHOOK_URL` for the first run (or type the alerts one at the hidden prompt of
`85-notify.sh`); they go to OpenBao (`config/alerts`) and Bitwarden SM, and `config.env` no longer
needs them. Without `DISCORD_INFO_WEBHOOK_URL`, successes are not sent.
- **Errors** (red), sent at once: a failed backup, VPN maintenance, certificate renewal or log
  rotation job; in the daily check, OpenBao sealed or down, no backup for 2 days, disk 90% full,
  failed services. A failed job or service comes with **why**: how it ended (exit status, time) and
  the last log lines of that run (`vps-unit-log <unit>` prints the same). Anything that looks like a
  secret (webhook URLs, tokens, passwords, long keys) is replaced by `[hidden]`, and the text is cut
  to fit Discord. Once fixed, `systemctl reset-failed` clears the list.
- **Unusual OpenBao access** (`vps-audit-watch`, every 5 minutes, reads the audit log): a refused
  login (red); a denied request, any use of a root token, a change to audit, login methods, policies
  or admin passwords, a login by a person during `AUDIT_QUIET_HOURS` (default `00-07`, local time)
  (orange). The jobs' own logins and your daytime logins are not reported. Each kind is sent at most
  once an hour; what happens in between is counted into the next message. To look yourself:
  `sudo vps-audit-watch show` (last 24 h) or `sudo vps-audit-watch show 72`.
- **Warnings** (orange), daily check: every failing line of `90-audit.sh` (certificates expiring,
  config drift...), disk 80% full.
- **Successes** (green), to the second webhook: backup uploaded, VPN/OpenBao certificates renewed,
  Let's Encrypt certificate renewed, VPN profile created or renewed, daily check all good. A revoked
  VPN profile is a warning.
- `NOTIFY_LEVEL=info` (default) sends everything, `warning` drops successes, `error` sends errors
  only; `NOTIFY_TIME` sets the daily check (default 08:00).
- Fallback (`NOTIFY_FALLBACK=yes`): when OpenBao is down, sealed or unreachable, each message still
  goes to its own channel through the root-only copy of its webhook. Never used while OpenBao answers.
- Test: `vps-notify info "hello"`; run the check now: `vps-health`.

## Security notes to tell the person
- `claude` needs no sudo: cloning into its home and `docker compose` (docker group) cover the work.
  Docker group membership is root-equivalent, so this stops accidents but is not a hard boundary.
  Stronger option: rootless Docker for `claude` (more networking work).
- Auto-unseal keeps the seal key on the server: whoever gets root or a full disk copy of
  `/opt/openbao` can read every secret. It protects backups (the key is not in them), not the live box.
- Docker ignores UFW for published ports. The `"ip": "127.0.0.1"` default plus the audit check is what
  keeps containers private; `0.0.0.0:` publishes are flagged.
- OpenBao listens without TLS because it is reachable only from the host and an internal network.
  Use `ssh -p <port> -L 8200:127.0.0.1:8200 <ADMIN_USER>@<ip>` to open the UI at http://localhost:8200,
  or, with the VPN on, `https://10.8.0.1:8443` (TLS by stunnel, certificate from the VPN CA).
- OpenVPN adds one internet-facing service (`VPN_PORT`). tls-crypt makes it silent to anyone
  without a valid profile, and unattended security upgrades keep the package patched. The VPN only
  replaces the SSH tunnel: OpenBao still needs a token. A device profile is a key: revoke it as
  soon as a device is lost. The CA key has no passphrase so renewals run unattended; it is kept in
  OpenBao and only in RAM while `vpn-client` signs.
- `95-openbao-admin.sh` creates your personal OpenBao login (userpass) and revokes the root token, so the root token is not kept.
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
- Agnoster shows `?` or boxes instead of arrows and icons: the font is missing **on the computer you
  connect from** (the server only sends the characters). Install MesloLGS NF, the four files
  [Regular](https://github.com/romkatv/powerlevel10k-media/raw/master/MesloLGS%20NF%20Regular.ttf),
  [Bold](https://github.com/romkatv/powerlevel10k-media/raw/master/MesloLGS%20NF%20Bold.ttf),
  [Italic](https://github.com/romkatv/powerlevel10k-media/raw/master/MesloLGS%20NF%20Italic.ttf),
  [Bold Italic](https://github.com/romkatv/powerlevel10k-media/raw/master/MesloLGS%20NF%20Bold%20Italic.ttf)
  (double-click > Install), then pick **MesloLGS NF** as the terminal font:
  - Windows Terminal: Settings > your profile > Appearance > Font face.
  - macOS iTerm2: Settings > Profiles > Text > Font. macOS Terminal: Settings > Profiles > Text > Change.
  - Linux (GNOME Terminal): Preferences > your profile > Custom font.
  - VS Code terminal: setting `terminal.integrated.fontFamily` = `MesloLGS NF`.
  Reopen the terminal and reconnect.
- A job says "OpenBao refused the login of job ...": its single-use secret_id was already used. If
  no run of that job was cut short (reboot, kill), check `sudo vps-audit-watch show 72` for who
  logged in, then `sudo vps-job-token reset <job>`. `90-audit.sh` "Job logins present" lists jobs
  with no login (`sudo vps-job-token status`).
