# vps-setup-skill

A Claude skill, `ovh-vps-setup`, that turns a fresh OVH Ubuntu LTS VPS into a hardened host for
Claude projects: key-only SSH on a custom port, UFW + fail2ban, unattended security updates,
Docker bound to localhost, Miniforge Python, and OpenBao for secrets with encrypted offsite backups.
Optional: generated secrets go straight to Bitwarden Secrets Manager, and a self-hosted OpenVPN
gives private, TLS-protected access to OpenBao.

## In short

- **Goal:** turn a fresh OVH VPS into a safe home for projects that Claude builds and runs, in a
  few guided steps. One command, `vps-setup`, runs them all, remembers progress and continues
  after a reboot or a failed step.
- **Locked-down access:** SSH with keys only on a custom port, a firewall that blocks everything
  else, automatic bans for brute-force attempts, automatic security updates.
- **Two accounts:** your own login (named in the config, e.g. `otak-vps`, with sudo behind a
  password; root can't log in over SSH), and a `claude` account without sudo (Docker only) that
  works on projects.
- **Every project in Docker:** each runs in its own containers, private to the server unless you
  publish it on purpose.
- **Secrets in OpenBao:** projects read passwords and API keys from a vault instead of files, with
  daily encrypted backups to Google Drive.
- **No secrets lying around:** after the first run, settings and secrets live in OpenBao; each
  scheduled job fetches only its own secret when it runs, and the local config file can be deleted.
- **Optional extras:** generated secrets saved straight to Bitwarden, a self-hosted VPN (OpenVPN)
  to reach the vault from your devices, your own domain with a free certificate for it, and
  Discord alerts when something fails or needs attention, and success messages (backups,
  renewals) on a second webhook.
- **Prepared first:** a guided checklist ([`PREPARE.md`](ovh-vps-setup/PREPARE.md)) and `prepare-check.sh` check config, downloads, DNS, OVH key rights, Google Drive, Discord and the VPS before anything changes.
- **Restorable:** a plain-language restore runbook (same server, new VPS, Drive only, practice drill) is in [`ovh-vps-setup/RESTORE.md`](ovh-vps-setup/RESTORE.md); `vps-backup-verify` checks the offsite copy in one command.
- **Versioned:** each release is a git tag; the server runs a chosen tag and updates with git.

## Architecture

In plain words: you control a private server (the VPS) from your computer. The server keeps every
password in one vault (OpenBao), runs your projects in Docker, backs the vault up every day and tells
you on Discord when something is wrong. Boxes with a dashed border are optional.

```mermaid
flowchart LR
  subgraph OUT["Your side"]
    YOU["Your computer<br/>(SSH, bootstrap.sh)"]
    DEV["Your devices<br/>(VPN profile)"]
  end

  subgraph VPS["The VPS (OVH, Ubuntu)"]
    direction TB
    subgraph GATE["Entrance"]
      FW["Firewall (UFW) + fail2ban<br/>open: SSH on a custom port,<br/>VPN port (if VPN on)"]
      SSHD["SSH: keys only<br/>2 logins: you (admin) and claude"]
    end
    subgraph DOCK["Docker (everything listens on 127.0.0.1 only)"]
      PRJ["Your projects<br/>(run by the claude login)"]
      OB[("OpenBao vault<br/>all passwords and keys,<br/>audit log")]
    end
    subgraph TIM["Automatic jobs (systemd timers)"]
      BK["Daily backup 03:15"]
      HL["Daily health check 08:00"]
      AW["Audit watch every 5 min<br/>(reads the vault audit log)"]
      MT["VPN and certificate upkeep"]
    end
    VPNS["OpenVPN + TLS front (stunnel)<br/>vault reachable at :8443"]:::opt
    LOCAL["Local snapshots<br/>/var/backups/openbao (14 days)"]
  end

  GH["GitHub<br/>skill repo + your project code"]
  DRIVE["Google Drive<br/>encrypted copy (7 days)"]
  DC["Discord<br/>alerts + success messages"]
  BW["Bitwarden Secrets Manager<br/>copy of generated secrets"]:::opt
  OVH["OVH DNS + Let's Encrypt<br/>certificate for the vault"]:::opt

  YOU -->|"SSH"| FW --> SSHD
  SSHD --> PRJ
  GH -->|"git clone (deploy keys)"| PRJ
  PRJ <-->|"private 'secrets' network:<br/>read own secrets"| OB
  BK -->|"own short-lived login"| OB
  BK --> LOCAL
  BK -->|"rclone, encrypted"| DRIVE
  MT -->|"own short-lived login"| OB
  MT -->|"certbot DNS challenge"| OVH
  OB -->|"audit log"| AW
  BK & HL & AW & MT -->|"errors, warnings, successes"| DC
  DEV -->|"VPN"| FW
  FW --> VPNS -->|"TLS"| OB
  OB -.->|"secrets generated during install"| BW
  classDef opt stroke-dasharray: 5 5;
```

**How to read it**
- **Entrance:** from the internet only the SSH port (and the VPN port when the VPN is on) is open; everything else on the server is reachable from the server itself only.
- **The vault:** projects and jobs fetch passwords from OpenBao instead of keeping them in files. Each job (backup, alerts, certificates...) has its own login that works once and gives a pass lasting at most one hour, limited to its own secret.
- **Safety nets:** the vault is snapshotted every day (kept on the server, and encrypted on Google Drive), a failed job or a suspicious vault access sends a Discord message, and the daily check warns before things break.
- **Optional parts:** the VPN lets your devices reach the vault over TLS; the domain gets a Let's Encrypt certificate through OVH DNS; Bitwarden keeps a copy of the secrets generated during the install.
- Port numbers, commands and per-service details: [`docs/CHEATSHEET.md`](docs/CHEATSHEET.md) and [`ovh-vps-setup/SKILL.md`](ovh-vps-setup/SKILL.md).

## Features

| Area | Component | What you get | Script | |
|---|---|---|---|---|
| System | Base | Updates, swap, timezone, automatic security updates | `10-base` | ✅ |
| Secrets | Secrets session | Every secret typed once, checked, kept in RAM until used | `12-collect` | ✅ |
| Access | Users | Admin login (sudo with password), `claude` without sudo, no root over SSH | `20-users` | ✅ |
| Access | Shell | zsh + oh-my-zsh (agnoster) for every account | `20-users` | ✅ |
| Access | SSH | Keys only, custom port, modern ciphers, safe two-phase switch | `30-ssh` | ✅ |
| Network | UFW + fail2ban | Deny by default, brute-force bans | `40-firewall` | ✅ |
| Runtime | Docker | Engine + Compose, ports on localhost only, hardened daemon | `50-docker` | ✅ |
| Runtime | Python | Miniforge (conda-forge), `dev` env with latest Python | `60-python` | ✅ |
| Secrets | OpenBao | Vault on 127.0.0.1, KV v2, audit log, per-job single-use logins (1-hour tokens) | `70-openbao`, `71-openbao-init` | ✅ |
| Secrets | Admin login | Your own OpenBao login (userpass), root token revoked | `95-openbao-admin` | ✅ |
| Backups | Snapshots | Daily OpenBao snapshots, optional encrypted copy to Google Drive (rclone) | `80-backup` | ✅ |
| Secrets | Bitwarden SM | Generated secrets stored in Bitwarden | `15-bws` | Optional |
| Network | OpenVPN | Self-hosted VPN, own PKI, per-device certificates | `72-vpn` | Optional |
| Network | Domain + TLS | Let's Encrypt for OpenBao via OVH DNS; the DNS record is created automatically | `73-openbao-domain` | Optional |
| Alerts | Discord | Errors with why they failed, warnings, unusual OpenBao access, daily health check, success messages | `85-notify` | Optional |
| Checks | Prepare | Guided preparation and a read-only check of config, downloads, DNS, OVH keys, Drive, Discord | `prepare-check` | ✅ |
| Access | Bootstrap | From your computer: SSH config, old host keys, deploy key, clone, start | `bootstrap` | ✅ |
| System | Finish | Clean-up: config file, setup tokens, OVH's ubuntu account, final audit | `99-finish` | ✅ |
| Checks | Audit | Read-only security report | `90-audit` | ✅ |

Scripts live in [`ovh-vps-setup/scripts/`](ovh-vps-setup/scripts/). ✅ steps always run; optional
ones are turned on in `config.env` (`BWS_ENABLED`, `VPN_ENABLED`, `OPENBAO_DOMAIN`, `NOTIFY_ENABLED`).

See [`ovh-vps-setup/SKILL.md`](ovh-vps-setup/SKILL.md) for what it builds and how to run it.

**Seeing `?` instead of arrows in the shell prompt?** Install the MesloLGS NF font on the computer
you connect from and select it in your terminal (links and steps in SKILL.md, Troubleshooting).

## Command reference

Once installed, the VPS has a few helper commands. Full lists: [`docs/CHEATSHEET-QUICK.md`](docs/CHEATSHEET-QUICK.md)
(one page, command → what it does) and [`docs/CHEATSHEET.md`](docs/CHEATSHEET.md) (by service, with logs and
troubleshooting). The main ones, run on the VPS:

### Install and settings
```bash
sudo vps-setup                      # run the install steps not done yet (resumes after a reboot)
vps-setup status                    # which steps are done, which is next
sudo vps-setup rerun <step>         # run one step again after changing a setting
sudo vps-config show                # print the settings kept in OpenBao
```
- `vps-setup` remembers finished steps, so re-running it is safe.
- `vps-config` reads the settings from OpenBao, where they live after the first run.

### OpenBao (secrets)
```bash
bao status                          # is OpenBao sealed?
bao-unseal                          # unseal after a reboot (3 of 5 keys, hidden prompt)
sudo vps-job-token status           # do the scheduled jobs have a working login?
```
- `bao` is a small wrapper that runs OpenBao's CLI inside its Docker container.

### Backups
```bash
sudo systemctl start openbao-backup # take a backup now
sudo vps-backup-verify              # check the Google Drive copy is readable and intact
```

### Alerts and scheduled jobs
```bash
sudo vps-notify info "hello"        # test the Discord alerts
sudo vps-health                     # run the daily health check now
systemctl list-timers               # scheduled jobs and their next run
systemctl --failed                  # units that failed
```

### VPN (optional)
```bash
sudo vpn-client add <name>          # new device profile in ~/vpn-clients/
sudo vpn-client list                # devices and expiry dates
sudo vpn-client revoke <name>       # cut off a lost device
```

## Get it onto the VPS

Run `./ovh-vps-setup/scripts/bootstrap.sh --host <ip>` from your computer, once PREPARE.md is done.
It sets up your SSH config and the deploy key, clones the right version onto the VPS and starts
the install. What it does is in step 1 of SKILL.md.

Under the hood, the VPS clones this repository with git and runs the scripts from a checked-out release tag:
the tag is the version. Updating is `git fetch --tags && git checkout <new tag>`. Step 1 of
[`SKILL.md`](ovh-vps-setup/SKILL.md#1-bootstrap-from-your-computer-bootstrapsh) has the commands by hand,
including the read-only deploy key the VPS needs because the repository is private. Then run
`sudo bash /opt/vps-setup-skill/ovh-vps-setup/scripts/vps-setup.sh` once; after that, `sudo vps-setup`.

## Releases

Versions are cut automatically by [semantic-release](https://semantic-release.org) from the
commit messages:

| Branch    | Release              | Example         |
|-----------|----------------------|-----------------|
| `develop` | prerelease, `beta`   | `1.0.0-beta.1`  |
| `main`    | stable               | `1.0.0`         |

Each release is a git tag (`v1.0.0-beta.1`, `v1.0.0`, ...) with GitHub release notes; nothing is
packaged. Check out a tag on the VPS to run exactly that version.

### Commit messages

Commits follow [Conventional Commits](https://www.conventionalcommits.org); a check on every pull
request enforces it.

| Prefix | Effect |
|---|---|
| `fix:` | patch (1.0.**1**) |
| `feat:` | minor (1.**1**.0) |
| `feat!:` or a `BREAKING CHANGE:` footer | major (**2**.0.0) |
| `docs:`, `chore:`, `ci:`, `refactor:`, `test:`, `style:`, `build:`, `perf:` | no release |

### Workflow

1. Branch from `develop`, open a pull request into `develop`.
2. Merge it with a **merge commit or rebase** (a squash merge keeps only the PR title, so give the
   PR a conventional title if you squash). The merge publishes the next `-beta.N`.
3. When a beta is good, open a pull request from `develop` into `main` and merge it with a
   **merge commit**. That publishes the stable version.
4. Merge `main` back into `develop` so the next betas build on the stable tag.
