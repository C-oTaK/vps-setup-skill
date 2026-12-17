# VPS quick reference card

One page: the command, and what it does. Everything here was installed by `vps-setup`.
Commands marked **sudo** need your admin login (`ADMIN_USER`); run them from an SSH session on the VPS.
Details, logs and troubleshooting per service: [CHEATSHEET.md](CHEATSHEET.md).
`bao` and `docker` need `sudo` from your admin login: only the `claude` account is in the `docker` group.

## Install and settings
| Command | What it does |
|---|---|
| `sudo vps-setup` | Runs every install step not done yet; safe to re-run, continues after a reboot or failure |
| `vps-setup status` | Lists done / next steps (no sudo needed) |
| `sudo vps-setup rerun <step>` | Runs one step again, e.g. `85-notify` after changing a setting |
| `sudo vps-setup skip <step>` / `reset <step>` | Marks a step done without running it / forgets that it was done |
| `sudo vps-setup check` | Read-only pre-install check (config, DNS, OVH keys, Drive, Discord) |
| `sudo vps-config show` | Prints the server's settings (kept in OpenBao) |
| `sudo vps-config export > file` then `sudo vps-config import file` | Edit settings: export, change the file, import it back |
| `sudo vps-config forget-file` | Checks the import, then shreds the local `config.env` |
| `sudo bash /opt/vps-setup-skill/ovh-vps-setup/scripts/90-audit.sh` | Read-only security report (PASS/FAIL list) |

## OpenBao (secrets vault)
| Command | What it does |
|---|---|
| `sudo bao status` | Shows whether the vault is sealed or unsealed |
| `sudo bao-unseal` | After a reboot (manual unseal): type 3 of the 5 keys at the hidden prompt |
| `bao login -method=userpass username=<name>` | Run on your PC over the VPN (needs the `bao` CLI there): logs in with your own OpenBao admin login |
| `sudo vps-job-token status` | Which scheduled jobs have a working OpenBao login |
| `sudo vps-job-token reset <job>\|all` | Gives a job a fresh login when it says "login refused" |
| `sudo docker logs openbao` | OpenBao's own log |

## Backups
| Command | What it does |
|---|---|
| `sudo systemctl start openbao-backup` | Takes a backup right now |
| `sudo vps-backup-verify` | Checks the Google Drive copy can be read and matches its checksum |
| `sudo journalctl -u openbao-backup -n 20 --no-pager` | Last lines of the latest backup run |
| `sudo ls -lt /var/backups/openbao` | Local snapshots, newest first |

## Alerts (Discord)
| Command | What it does |
|---|---|
| `sudo vps-notify info "hello"` | Sends a test message (`error`, `warning` or `info`) |
| `sudo vps-health` | Runs the daily health check now |
| `sudo vps-audit-watch show [hours]` | Unusual OpenBao access of the last N hours (default 24), no alert sent |
| `sudo vps-unit-log <unit> [chars]` | Why a systemd unit failed, secrets hidden |
| `systemctl list-timers` | All scheduled jobs and when they run next |
| `systemctl --failed` | Units currently in a failed state |

## VPN (optional)
| Command | What it does |
|---|---|
| `sudo vpn-client add <name>` | New device: certificate + `.ovpn` file in `~/vpn-clients/` of your login |
| `sudo vpn-client list` | Devices and certificate expiry dates |
| `sudo vpn-client renew <name>` | New profile for a device whose certificate is expiring |
| `sudo vpn-client revoke <name>` | Cuts off a lost device |
| `sudo vpn-client renew-server` | Re-issues the VPN server and OpenBao TLS certificates now |
| `sudo vpn-client backup` | Saves the CA and server certificates to Bitwarden |

## Firewall, SSH, bans
| Command | What it does |
|---|---|
| `sudo ufw status verbose` | Firewall rules |
| `sudo fail2ban-client status sshd` | Currently banned IPs for SSH |
| `sudo fail2ban-client set sshd unbanip <ip>` | Unbans yourself |

## Docker and projects (as `claude`)
| Command | What it does |
|---|---|
| `sudo -iu claude` | Switches to the `claude` account |
| `docker compose up -d --build` | Builds and starts a project (run in its folder) |
| `docker compose ps` / `logs -f` / `down` | Status / follow logs / stop the project |
| `docker ps` | Running containers |
| `conda activate dev` | Python environment (Miniforge, `claude` account) |

## Other
| Command | What it does |
|---|---|
| `sudo bws-forget` | Removes the Bitwarden token from the server (revoke it in Bitwarden too) |
| `clear` | Clears the screen but keeps scrollback (alias for `clear -x`) |
