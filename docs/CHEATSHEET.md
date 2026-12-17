# VPS cheatsheet, by service

What the install (`vps-setup`) put on the server, and the commands to use each part.
Quick one-page version: [CHEATSHEET-QUICK.md](CHEATSHEET-QUICK.md).

How to read it: `sudo` runs a command as root (it asks your admin password). Short bullets under a
command explain it. Trivial commands (`systemctl status`, `cd`, `ls`, `cat`) are not explained;
unusual flags are explained the first time they appear.

## Map of the server

| What | Where |
|---|---|
| The skill (scripts) | `/opt/vps-setup-skill/ovh-vps-setup/` |
| OpenBao (compose, config, data, audit log, seal key) | `/opt/openbao/` |
| Local backups | `/var/backups/openbao/` (14 days) |
| Job logins for scheduled jobs | `/etc/vps-setup/approle/<job>/` (root only) |
| Step progress of the install | `/var/lib/vps-setup/steps/` |
| Projects of the `claude` account | `/home/claude/projects/` |
| VPN profiles you create | `~/vpn-clients/` of your admin login |

Note: `bao` and `docker` need `sudo` from your admin login (only `claude` is in the `docker` group); in section 9 you are `claude`, so no `sudo` there.

Accounts: your admin login (`ADMIN_USER`, key-only SSH, sudo with a password), `claude` (no sudo,
in the `docker` group, runs projects), `root` (no SSH login by default).

## Scheduled jobs (systemd timers)

| Timer | When | What it runs |
|---|---|---|
| `openbao-backup.timer` | daily 03:15 (+ up to 15 min random delay) | `openbao-backup`: snapshot, local copy, encrypted Drive copy |
| `vps-health.timer` | daily at `NOTIFY_TIME` (default 08:00) | `vps-health`: daily check to Discord |
| `vps-audit-watch.timer` | every 5 minutes | `vps-audit-watch`: alerts on unusual OpenBao access |
| `vpn-maintain.timer` | Sundays 04:30 | `vpn-client maintain`: refresh revocation list, renew server certs |
| `certbot.timer` | certbot's own schedule | renews the Let's Encrypt certificate (only with `OPENBAO_DOMAIN`) |

```bash
systemctl list-timers            # every timer, last and next run
systemctl list-timers 'openbao-*' 'vps-*' 'vpn-*'   # only ours (quotes stop the shell expanding the *)
systemctl --failed               # units that failed (a failed job also sends a Discord alert)
sudo systemctl reset-failed      # clears that list once you fixed the cause
```

---

## 1. vps-setup (the installer)

```bash
sudo vps-setup                  # run every step not done yet
vps-setup status                # done / next steps, and whether a reboot is pending
sudo vps-setup --no-reboot      # same, but stop instead of rebooting after 10-base
sudo vps-setup rerun 85-notify  # run one step again, even if done
sudo vps-setup skip 15-bws      # mark a step done without running it
sudo vps-setup skip all         # mark everything done (server installed by hand)
sudo vps-setup reset 85-notify  # forget a step, so the next run does it again
sudo vps-setup check            # read-only check of config, DNS, OVH keys, Drive, Discord
```
- Each step is a script `NN-name.sh` in `scripts/`; they are safe to run twice.
- After the first reboot, log in the same way and run `sudo vps-setup` again.
- A login banner reminds you until the install is finished.

Steps, in order: `00-preflight`, `10-base`, `12-collect`, `15-bws`, `20-users`, `30-ssh`,
`40-firewall`, `50-docker`, `60-python`, `70-openbao`, `71-openbao-init`, `72-vpn`,
`73-openbao-domain`, `80-backup`, `85-notify`, `95-openbao-admin`, `99-finish`.

Update to a new version (as written in the README):
```bash
cd /opt/vps-setup-skill && git fetch --tags && git checkout <new tag>
```
- `fetch --tags` downloads the list of releases; `checkout <tag>` switches the server to that exact version.

**Troubleshooting:** a step stopped → read its message, fix, run `sudo vps-setup` (it resumes).
A Discord error "vps-setup: step X stopped" is sent when alerts are on.

## 2. Settings (`vps-config`)

After the first run the settings live in OpenBao (`vps-setup-skill/config/init`), not in a file.
```bash
sudo vps-config show                      # print the settings the scripts use
sudo vps-config export > /root/config.env # write them out to edit
sudo vps-config import /root/config.env   # store the edited file (asks for an admin login or token)
sudo shred -u /root/config.env            # securely erase the edited copy
sudo vps-config forget-file               # verify the import, then shred the local config.env
```
- `export` / `>` redirects the output into a file; `import` asks for your OpenBao admin login.
- `shred -u` overwrites then deletes a file so it cannot be recovered.
- After changing a setting, re-run the step it belongs to: `sudo vps-setup rerun <step>`.
- Discord webhooks are not part of `show`; they live in OpenBao `config/alerts`.

## 3. OpenBao (secrets vault)

Runs in Docker as the container `openbao`, reachable on `127.0.0.1:8200` only (and over the VPN with TLS on port 8443 if enabled).
`bao` on the host is a small wrapper that runs the `bao` CLI inside the container.

```bash
sudo bao status                  # sealed? initialized? (exit code 2 = sealed)
sudo bao-unseal                  # manual unseal after reboot: 3 of the 5 keys, hidden prompt
bao login -method=userpass username=<name>   # on your PC over the VPN (needs the bao CLI there): your own admin login
sudo docker logs openbao         # container log
sudo docker ps --filter name=openbao   # is it running and healthy?
cd /opt/openbao && sudo docker compose up -d --force-recreate   # restart after editing config/openbao.hcl
sudo tail -n 20 /opt/openbao/logs/audit.log       # raw audit log (rotated weekly by logrotate)
```
- `docker exec` is what `bao` uses inside: `docker exec -i -e BAO_TOKEN openbao bao ...`; `-e BAO_TOKEN` passes the token by name so it never appears on a command line.
- `--force-recreate` rebuilds the container so it re-reads the config.
- With **auto-unseal** OpenBao unlocks itself after a reboot; with **manual** unseal projects that need secrets fail until `bao-unseal` is run.
- To reach the web UI from your PC without the VPN: `ssh -L 8200:127.0.0.1:8200 <admin>@<vps>` (`-L` forwards your PC's port 8200 to the server), then open http://127.0.0.1:8200.
- Admin token: a login from `95-openbao-admin` lasts 8 h (24 h max). The root token is revoked; a new one needs 3 recovery/unseal keys (`bao operator generate-root`).

**Troubleshooting**
- *Sealed:* run `bao-unseal` (manual) or check the seal key mount and `/opt/openbao/config/openbao.hcl` (auto).
- *Not responding:* `docker logs openbao`, `docker ps`.
- Daily Discord check says "OpenBao is sealed" → same fix.

### Job logins (`vps-job-token`)
Each scheduled job (backup, alerts, certbot, vpn, init, bitwarden) has its own single-use login that
can read only its own secret.
```bash
sudo vps-job-token status        # "ok <job>" or "MISSING <job>", and old tokens to migrate
sudo vps-job-token reset <job>   # new login for one job (policy + AppRole + fresh secret)
sudo vps-job-token reset all     # all jobs, e.g. after restoring a snapshot
sudo vps-job-token migrate       # move old 32-day tokens to the new login type
```
- `reset` / `setup` are the same; both ask for an admin login.
- Use it when a job says "OpenBao refused the login of job ...". First check who logged in: `sudo vps-audit-watch show 72`.

## 4. Backups

Daily snapshot of OpenBao at 03:15: saved to `/var/backups/openbao` (14 days), plus a copy encrypted
with rclone to Google Drive (7 days) when configured. Skipped, with an error, when OpenBao is sealed.
```bash
sudo systemctl start openbao-backup                     # run a backup now
sudo journalctl -u openbao-backup -n 20 --no-pager     # last log lines
systemctl list-timers openbao-backup.timer              # next run
sudo ls -lt /var/backups/openbao | head                 # newest snapshots
sudo sh -c 'cd /var/backups/openbao && sha256sum -c <snapshot>.sha256'   # check a snapshot is intact
sudo vps-backup-verify                                  # check the Drive copy: lists files, downloads newest, checks checksum
```
- `sudo sh -c '...'` runs the whole quoted line as root (the folder is root-only, so `cd` itself needs it).
- `journalctl -u <unit>` shows a service's log; `-n 20` = last 20 lines; `--no-pager` prints straight to the screen instead of opening a scrolling viewer.
- `vps-backup-verify` works in RAM and cleans up after itself.
- A snapshot is `openbao-<date>.snap`, with a `.sha256` fingerprint and a `openbao-config-<date>.tgz` (compose + config).

Restoring (same server, new server, Drive only, practice drill): see `ovh-vps-setup/RESTORE.md`.

**Troubleshooting:** no backup for 2 days → Discord error; check `journalctl -u openbao-backup`
(sealed OpenBao, login refused → `vps-job-token reset backup`, Drive token expired).

## 5. Discord alerts (optional)

Errors and warnings go to one webhook, successes to a second one (both stored in OpenBao).
```bash
sudo vps-notify info "hello"             # test; levels: error, warning, info
sudo vps-health                          # run the daily check now
sudo vps-audit-watch show                # unusual OpenBao events of the last 24 h (no alert)
sudo vps-audit-watch show 72             # last 72 hours
sudo vps-unit-log openbao-backup         # why that unit failed, secrets masked
sudo vps-unit-log openbao-backup 2000    # same, allowing 2000 characters
```
- `NOTIFY_LEVEL` in the settings: `info` = everything, `warning` = no successes, `error` = errors only.
- `NOTIFY_TIME` sets the daily check; `AUDIT_QUIET_HOURS` (default `00-07`) makes a person's login in those hours a warning.
- Any failing unit with the notify drop-in sends an error with its last log lines (`vps-notify failed <unit>` is run by systemd for you).
- `vps-audit-watch` sends each kind of alert at most once an hour.
- Fallback: if OpenBao is down, messages use root-only copies of the webhooks (`NOTIFY_FALLBACK=yes`).
- Change webhooks or settings: edit settings (section 2) and `sudo vps-setup rerun 85-notify`.

## 6. VPN (optional, OpenVPN + stunnel)

Service `openvpn-server@server` (UDP 1194 by default). OpenBao is served over the tunnel at
`https://<vpn-ip>:8443` (service `stunnel@openbao`), with a Let's Encrypt certificate if you set a domain.
```bash
sudo vpn-client add <name>         # new device: ~/vpn-clients/<name>.ovpn
sudo vpn-client list               # devices, revoked ones, certificate end dates
sudo vpn-client renew <name>       # new profile for a device (old one is revoked)
sudo vpn-client revoke <name>      # cut off a lost device (effective on its next connect)
sudo vpn-client renew-server       # re-issue server + OpenBao TLS certs now
sudo vpn-client backup             # save CA and server certs to Bitwarden SM
systemctl status openvpn-server@server stunnel@openbao
sudo journalctl -u openvpn-server@server -n 30 --no-pager
```
- Names: letters, digits, `.`, `_`, `-`, up to 64.
- The profile (`.ovpn`) is secret: copy it to the device, then delete it from the server and your PC.
- Device and CA certificates need renewing before they expire (`vpn-client renew <name>`); `90-audit` warns when under 60 days remain.
- `vpn-maintain.timer` runs `vpn-client maintain` every Sunday: refreshes the revocation list and renews server certs within 60 days of expiry.

**Troubleshooting:** device can't connect → `vpn-client list` (revoked or expired?), then the OpenVPN log above. 8443 unreachable → `systemctl status stunnel@openbao`.

## 7. Domain and certificate (optional)

Let's Encrypt certificate for `OPENBAO_DOMAIN` through OVH DNS. No port needs to be open.
```bash
systemctl list-timers certbot.timer
sudo certbot certificates                                  # certificates and expiry dates
sudo certbot renew --dry-run --cert-name <domain>          # test a renewal without changing anything
sudo tail -n 40 /var/log/letsencrypt/letsencrypt.log
sudo vps-setup rerun 73-openbao-domain                     # re-run the step (e.g. after new OVH keys)
```
- `--dry-run` pretends to renew against Let's Encrypt's test server; nothing is replaced.
- The OVH API keys are fetched from OpenBao into RAM only while certbot runs, then shredded; `acme-dns-cleanup` removes leftover `_acme-challenge` DNS records afterwards (run for you by the hook).

## 8. SSH, firewall and bans

```bash
sudo sshd -T | grep -iE 'port|allowusers|passwordauth'     # effective SSH settings
sudo ufw status verbose                                    # firewall rules
sudo fail2ban-client status                                # jails
sudo fail2ban-client status sshd                           # banned IPs in the sshd jail
sudo fail2ban-client set sshd unbanip <ip>                 # unban yourself
sudo journalctl -u ssh -n 30 --no-pager                    # recent SSH logins and refusals
```
- `sshd -T` prints the settings SSH is really using (`-T` = "test and dump config").
- `sshd` ban: 3 tries → 24 h; `recidive` jail: repeat offenders → 1 week.
- Config lives in `/etc/ssh/sshd_config.d/00-hardening.conf`. After editing: `sudo sshd -t && sudo systemctl restart ssh` (`-t` only checks the syntax, so you cannot lock yourself out with a typo).
- Locked out: OVH control panel → VPS → KVM console or rescue mode.
- Web ports 80/443 are open only when `OPEN_WEB_PORTS=yes`.

## 9. Docker and projects

```bash
sudo -iu claude                          # become the claude user (login shell)
cd ~/projects && git clone git@github.com:<owner>/<repo>.git && cd <repo>
cp /opt/vps-setup-skill/ovh-vps-setup/templates/project/compose.yaml .   # starter file if the repo has none
docker compose up -d --build             # build and start
docker compose ps                        # state of the project's containers
docker compose logs -f --tail 50         # follow the log
docker compose restart                   # restart
docker compose down                      # stop and remove containers (volumes are kept)
docker ps                                # everything running
docker stats --no-stream                 # CPU / memory per container, one snapshot
```
- `up -d` starts in the background; `--build` rebuilds the image first.
- `logs -f --tail 50` shows the last 50 lines and keeps following (Ctrl-C to leave).
- Rules for every project: publish ports on `127.0.0.1` only; join the external `secrets` network only if the app reads OpenBao (`BAO_ADDR=http://openbao:8200`); give each project its own OpenBao policy and token; never hand out the root token.
- Docker's default bind is `127.0.0.1`; `claude` is in the `docker` group (that is root-equivalent, so treat the account carefully).
- The `claude` account's GitHub key: `~/.ssh/id_ed25519_github.pub` (add it as a read-only deploy key on the repo).

## 10. Python (as `claude`)

```bash
conda activate dev                       # the default environment with the latest Python
conda create -n <project> python=3.12    # one environment per project (pick your version)
conda env list                           # environments
```
- Miniforge uses conda-forge only. Cron jobs must call `~/miniforge3/bin/conda` by full path.

## 11. Bitwarden Secrets Manager (optional)

```bash
sudo bws-forget                          # remove the Bitwarden access token from this server
```
- Then revoke the token in Bitwarden (Machine accounts → Access tokens).
- If you kept it in OpenBao: `bao kv metadata delete -mount=vps-setup-skill config/bitwarden`.

## 12. Shell (zsh) for every account

- oh-my-zsh with the agnoster theme. Plugins: `git docker docker-compose sudo history z zsh-autosuggestions history-substring-search`.
- Type part of a command and press the **right arrow** to accept the grey suggestion; **up/down** arrows search earlier commands containing what you typed; `z <folder-part>` jumps to a frequently used folder; pressing Esc twice puts `sudo` in front of the current line (the `sudo` plugin).
- `clear` clears the screen but keeps scrollback (alias `clear='clear -x'`).
- `?` or boxes instead of arrows: install the **MesloLGS NF** font on your PC and select it in your terminal (see SKILL.md, Troubleshooting).

## 13. Security audit

```bash
sudo bash /opt/vps-setup-skill/ovh-vps-setup/scripts/90-audit.sh
```
- Read-only; prints a PASS/FAIL line for SSH, firewall, fail2ban, Docker, OpenBao, VPN, backups and job logins. Safe to run any time; its failing lines also go into the daily Discord check as warnings.

## 14. Logs: where to look

| Question | Command |
|---|---|
| A timer job failed | `journalctl -u <unit> -n 30 --no-pager` or `sudo vps-unit-log <unit>` |
| Who touched OpenBao | `sudo vps-audit-watch show 72` |
| Who logged in over SSH | `sudo journalctl -u ssh --since today --no-pager` |
| Why a container misbehaves | `docker logs <name>` |
| Install steps and their dates | `vps-setup status` |
| Pending reboot (kernel update) | `vps-setup status` (warns), or `ls /var/run/reboot-required` |
