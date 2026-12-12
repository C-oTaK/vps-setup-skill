# Preparing everything before the install

Most of the work in this install is not on the server. It is accounts, keys, a DNS record and a
few tokens. If one of them is wrong, the install stops half way. So we prepare each one first,
one at a time, check it, and only then run the install without stopping.

Follow the steps in order, with Claude guiding you. Skip a step when you turned its feature off.
Every step ends with a "Check it" line. Do not move on while a check shows `[FAIL]`.

> **Rules for secrets**
> - Every secret is created in a browser or on your computer, and saved at once in your password
>   manager.
> - A secret is typed only at a hidden prompt, in your own terminal.
> - Never paste a secret in a chat with Claude. Claude only needs the PASS or FAIL lines.
> - If one is ever pasted in a chat, treat it as leaked: delete it at its source and make a new one.

## What you will have at the end

In your password manager:

- The OVH application key, application secret and consumer key (with the domain).
- The Google OAuth client ID and client secret, and the `rclone authorize` token (with Drive).
- The two Discord webhook URLs (with alerts).
- The Bitwarden access token (with Bitwarden).

On your computer: the skill folder, a `config.env`, and an SSH key. On OVH: a VPS and, with a
domain, one DNS record.

## 1. Get the skill on your computer

The skill is in a private GitHub repository. Clone it with your own GitHub access. This copies the
files to your computer.

```bash
git clone git@github.com:<owner>/vps-setup-skill.git
cd vps-setup-skill/ovh-vps-setup
```

You need these tools on your computer: `ssh`, `curl`, `jq`, `dig`, `rclone` (only for Drive) and
`bws` (optional, only for Bitwarden).

| System | Install |
|---|---|
| Windows | Use WSL (Ubuntu): run every command of this guide in the WSL terminal, then as for Linux below |
| macOS | `brew install jq rclone` (`dig` ships with macOS) |
| Linux | `sudo apt install jq dnsutils`, and rclone from <https://rclone.org/install/> |

On Windows, WSL has its own `~/.ssh` folder, separate from Windows: create and use the SSH key
inside WSL. When a command opens a browser (`rclone authorize`), the Windows browser is used; if
nothing opens, copy the link it prints into the browser.

**Check it:** `command -v ssh curl jq dig` prints four paths.

## 2. An SSH key on your computer

The VPS lets you in with a key, not a password. This command shows your public key if you have one.

```bash
ls ~/.ssh/id_ed25519.pub
```

If it says the file does not exist, create a key. It asks for a passphrase: set one.

```bash
ssh-keygen -t ed25519
```

Only the `.pub` file is ever shared. Never paste the private key (the file without `.pub`)
anywhere.

**Check it:** `cat ~/.ssh/id_ed25519.pub` prints one line starting with `ssh-ed25519`.

## 3. Answer the choices and write `config.env`

Claude asks you these questions and fills `config.env` from `config.env.example`:

| Question | Notes |
|---|---|
| Server hostname | Lowercase letters, digits, hyphens. |
| Admin login name | Your own login on the server (not `root`, `ubuntu` or `claude`). |
| SSH port | High, unused, not 22 or 2222. |
| Auto-unseal for OpenBao? | **Decide now.** It cannot be changed after init without a seal migration. |
| VPN? | Needed to reach OpenBao from your devices. |
| A domain for OpenBao? | Needs the VPN: if `OPENBAO_DOMAIN` is set, `VPN_ENABLED` must be `yes`. This was forgotten in the first run. |
| Bitwarden? | Optional. |
| Discord alerts? | Optional. |
| Drive backups? | Optional. |

The file holds your public key and settings, no secrets. Make it private anyway. This command
sets the mode so only you can read it.

```bash
cp config.env.example config.env
chmod 600 config.env
```

**Check it:** `./scripts/prepare-check.sh` (no flags). It reads `config.env`, tests that the
downloads the install needs exist, and checks DNS when a domain is set.

## 4. Order the OVH VPS

In the OVH order, choose Ubuntu 26.04 LTS and paste your public key (the `.pub` line). If step 3's
check said Docker has no packages for 26.04, choose Ubuntu 24.04 instead. When it is ready, note
the IP address. OVH's login is `ubuntu`, with sudo.

If you use OVH's Edge Network Firewall (control panel > Network), allow port 22 and your
`SSH_PORT` during setup. With the VPN, also allow `VPN_PORT` (UDP).

**Check it:** this logs in as `ubuntu` with your key, tests password-less sudo and shows the
Ubuntu version. Replace `<ip>` with the VPS address.

```bash
./scripts/prepare-check.sh --host <ip>
```

Add `--ubuntu 24.04` if you chose 24.04.

## 5. Domain and DNS (only with `OPENBAO_DOMAIN`)

The domain gives OpenBao a name on the VPN. There is nothing to create by hand: the install
creates the A record itself, with the OVH keys from step 6.

- In `config.env`, write the full name, for example `vault.example.com`.
- The record's target is the **VPN address** `10.8.0.1`, not the VPS public IP.
- If you ever create it by hand, type **only** `vault` in the "sub-domain" field. Typing the full
  name creates `vault.example.com.example.com` (this happened in the first run).

Your resolver may cache the old answer, and some routers ("DNS rebinding protection", Pi-hole)
hide private addresses. So the check asks the zone's own name server. Trust that answer. On one
device, a hosts-file line also works.

**Check it:** before the install this may show a `[WARN]` because the record does not exist yet:
that is fine. After the install, `./scripts/prepare-check.sh` shows
`[PASS] <domain> -> 10.8.0.1 on the zone's own server`.

## 6. OVH API keys (only with `OPENBAO_DOMAIN`)

The install uses these keys to prove to Let's Encrypt that you own the domain. The check script
prints a creation link with the rights already filled in (the `OVH keys not checked` line, or the
first line of `--ovh`). Open it:

```bash
./scripts/prepare-check.sh
```

The rights are `GET /domain/zone/` and `GET`, `POST`, `PUT`, `DELETE` on `/domain/zone/<zone>/*`.
`GET /domain/zone/` matters: certbot-dns-ovh lists your zones, and without it OVH answers 403. In
the first run this meant new keys. The link also adds `GET /auth/currentCredential` (read-only: the
keys read their own rights), so the check can confirm every right. Keys made without it still
work: the check then tests the read rights only and says so.

- OVH cannot add rights to existing keys. If rights are missing, make new keys.
- If you limit the keys to an IP address (OVH's optional "allowed IPs", e.g. only the VPS's IP),
  OVH answers **403** to every call made from anywhere else. The check runs on your computer, not
  on the VPS, so it then shows a `[WARN]` instead of testing the keys. That is expected: the
  install's secrets session tests them again from the VPS.
- Validity: unlimited, or a date you will remember.
- Save the application key, application secret and consumer key in your password manager. Never
  in a chat.

**Check it:** run it in your own terminal. It asks for the three values at hidden prompts, reads
the rights back from OVH, and checks the zone is in your account.

```bash
./scripts/prepare-check.sh --ovh
```

## 7. Google Drive for encrypted backups (only with `BACKUP_RCLONE_REMOTE`)

Use your own Google OAuth client. rclone's shared client hits Google's rate limit (this happened
in the first run). In the Google Cloud console (<https://console.cloud.google.com>):

1. Create a project, for example `vps-backup`.
2. APIs & Services > Library: enable **Google Drive API**.
3. Google Auth Platform (OAuth consent screen) > Branding: fill in the app name, user support
   email and developer contact email. They are required.
4. Audience: choose **External**, then **Publish app** so it is *In production*. In *Testing*,
   Google expires the token after 7 days and backups stop.
5. Data access: add only the scope `.../auth/drive.file`. It is non-sensitive, so Google needs no
   verification.
6. Clients > Create client > type **Desktop app**. Copy the client ID and client secret to your
   password manager.

On your computer, this opens your browser so you can allow access. Replace the two values.

```bash
rclone authorize "drive" "<client id>" "<client secret>"
```

Google shows "Google hasn't verified this app". That is expected for your own app. Click
Advanced > Go to `<app name>`, then accept. rclone prints a token on one line, `{...}`. Save it in
your password manager. Never paste it in chat.

**Crypt passwords.** You do not create them. The install generates two random ones on the server
and builds the rclone config itself. With Bitwarden they are stored there. Without it, they are
shown once in your terminal during the secrets session (see step 10): save them in your password
manager then, and type `saved`. Never type them into a chat (one leaked in the first run).

**Check it:** it asks for the client ID, the secret and the token, then lists your Drive with them.

```bash
./scripts/prepare-check.sh --google
```

## 8. Discord webhooks (only with `NOTIFY_ENABLED=yes`)

Two channels are recommended: one for alerts, one for information and successes. For each channel:
Edit Channel > Integrations > Webhooks > New Webhook > Copy URL. The URL is a secret: anyone with
it can post in the channel. Save it in your password manager.

**Check it:** it asks for each URL at a hidden prompt and confirms the webhook exists.

```bash
./scripts/prepare-check.sh --discord
```

## 9. Bitwarden Secrets Manager (optional, `BWS_ENABLED=yes`)

The steps are in SKILL.md, section "Bitwarden Secrets Manager setup". Follow them there rather
than here. Save the access token in your password manager.

**Check it:** if `bws` is installed on your computer, run the command below. If not, the token is
checked on the VPS by `15-bws.sh`.

```bash
./scripts/prepare-check.sh --bws
```

## 10. Final check

Run everything once more in your own terminal. It checks the config, downloads, DNS, each secret
you turned on, and the VPS.

```bash
./scripts/prepare-check.sh --all --host <ip>
```

All `[PASS]` means you are ready. Read any `[WARN]` lines: they do not stop the install, but they
are worth understanding. Then, from the same folder, run:

```bash
./scripts/bootstrap.sh --host <ip>
```

It sets up your SSH config and the deploy key, then starts the install. Keep a second terminal
ready: you need it for the SSH test (`./scripts/bootstrap.sh --test-ssh <ip>`). SKILL.md, section 1,
explains each step.

**What happens next.** The install asks for all your secrets in one session (`12-collect`), right
after the first reboot, in your own terminal. Have your password manager open: you will type the
sudo password, the OpenBao admin password, the OVH keys, the Discord webhooks, the Google values
and the Bitwarden token (only for the features you turned on), and you may save new passwords
there.
