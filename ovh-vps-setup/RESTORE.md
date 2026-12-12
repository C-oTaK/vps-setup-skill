# Restoring OpenBao from a backup

A step-by-step runbook for the daily backups made by `openbao-backup` (`80-backup.sh`). Read it
**before** you need it, and do the practice run in section E every few months, so that on the day
you need it, nothing is new.

Every command comes with a sentence in plain words saying **what it does and why**. You do not need
to understand shell scripting: copy the commands one at a time, in order, and read the result before
going on.

## How to read the commands

- Run everything **as root, in bash** (`sudo -i`, then type `bash` if your prompt is zsh: zsh handles
  variables differently and some commands here would break).
- Text in `<angle brackets>` is a placeholder you replace, without the brackets:
  `<hostname>` is the name of your server (the `SERVER_HOSTNAME` setting, also the prefix of its
  Bitwarden entries), `<snapshot>` is a file name like `openbao-20260101T031512Z.snap`.
- A line starting with `#` is a comment: it is only there to explain, you can copy it or not.
- `read -rsp "..." X` asks you to type a secret at a hidden prompt (nothing appears while you type)
  and keeps it in the variable `X` for this session only. This avoids writing the secret in the
  command itself, which would be saved in the shell history.
- `bao ...` is the OpenBao command-line, already installed on the server as a small wrapper that
  runs it inside the OpenBao container. Because of that, files it reads must be given **as the
  container sees them**: the backup folder `/var/backups/openbao` on the server is
  `/openbao/backup` inside the container.

## 1. What a backup is, and what it is not

Each night `openbao-backup` writes three files in `/var/backups/openbao` (the `BACKUP_DIR` setting):

| File | What it is |
|---|---|
| `openbao-<stamp>.snap` | a **snapshot**: a full copy of everything OpenBao stores (secrets, policies, tokens, settings). It is still encrypted by OpenBao. |
| `openbao-<stamp>.snap.sha256` | a fingerprint of the snapshot, to detect a damaged copy |
| `openbao-config-<stamp>.tgz` | OpenBao's own config files (`compose.yaml`, `openbao.hcl`) |

It keeps 14 days on the server (`BACKUP_LOCAL_DAYS`) and copies them to Google Drive
(`gdrive-crypt:openbao`) for 7 days (`BACKUP_REMOTE_DAYS`). On Drive the files and folder names
are scrambled by rclone's "crypt" encryption. All the files sit in one folder: the date is in each
name, so rclone (and `vps-backup-verify`) shows it, but the Drive website does not. Older files go
to Drive's trash, which Google empties after 30 days; restore one from there if you need a snapshot
that is no longer in the folder.

**A snapshot alone restores nothing.** It is locked by the keys that were created the day OpenBao
was first initialized. Creating new keys on a new server does *not* open it. So the restore needs:

| You need | Where it is |
|---|---|
| **The original keys.** Manual unseal: the 5 *unseal keys* (any 3). Auto-unseal: the *seal key* (a 32-byte file) and the 5 *recovery keys*. | Bitwarden Secrets Manager: `<hostname>/openbao-unseal-keys`, or `<hostname>/openbao-recovery-keys` + `<hostname>/openbao-seal-key`. Without Bitwarden: your password manager. |
| **An admin token**: the *root token*. | `<hostname>/openbao-root-token`. You may have revoked it on purpose; see the box below. |
| **Access to the Drive copy**: `rclone.conf` (Drive login + the two crypt passwords). | Bitwarden `<hostname>/rclone-conf`. Also inside OpenBao, but that is no help when OpenBao is gone. Keep the two crypt passwords in your password manager too (section C). |
| **The settings** (`config.env`). | Stored in the snapshot itself (`vps-config show`). For a new server, start from `config.env.example` with the same values, above all `OPENBAO_AUTO_UNSEAL`, `OPENBAO_VERSION`, `SERVER_HOSTNAME`. |

Restoring **goes back in time**: whatever was written to OpenBao after the snapshot was taken is
lost, and so are tokens created after it.

> **If the root token was revoked.** After OpenBao is unsealed you can make a new one from 3 of the
> original keys (3 recovery keys with auto-unseal). This is a 3-step command; each step is explained:
> ```bash
> bao operator generate-root -init     # starts the process; prints a "Nonce" and an "OTP": note both
> bao operator generate-root           # run it 3 times; each time paste one key (hidden). The 3rd run prints an "Encoded Token"
> bao operator generate-root -decode=<Encoded Token> -otp=<OTP>   # turns it into the usable root token
> ```
> When you are done, revoke it again: `export BAO_TOKEN=<that token>; bao token revoke -self`.

---

## A. Put a snapshot back on the same, running server

*When:* someone deleted or overwrote secrets, or an upgrade went wrong, and the server and keys are
fine. The keys have not changed, so the plain restore works.

**A1. Choose a snapshot and check it is not damaged.**
```bash
cd /var/backups/openbao       # go to the backup folder
ls -lt *.snap | head          # list the newest snapshots first
sha256sum -c <snapshot>.sha256   # recompute the fingerprint and compare; must print "<snapshot>: OK"
```
(If the file is only on Drive, download it first: section B, step 3.)

**A2. Take a safety copy of the current state**, so you can undo the restore if you chose wrong:
```bash
systemctl start openbao-backup                 # run the nightly backup now
journalctl -u openbao-backup -n 5 --no-pager   # its last lines; should end with "Backup OK"
```

**A3. Restore.** Type the root token at the hidden prompt, then restore, then forget the token:
```bash
read -rsp "Admin token (hidden): " BAO_TOKEN; echo
export BAO_TOKEN                               # make the token available to the bao command
bao operator raft snapshot restore /openbao/backup/<snapshot>
unset BAO_TOKEN                                # forget it
```
Add `-force` right after `restore` only if OpenBao refuses because the keys "do not match": that
should not happen on the original server.

**A4. Check that OpenBao is healthy.**
```bash
docker exec openbao bao status      # "Sealed" must be false (if true: run bao-unseal with manual unseal)
```

**A5. Give the jobs fresh logins.** Each scheduled job (backup, alerts, VPN...) logs in to OpenBao
with a single-use secret_id kept in `/etc/vps-setup/approle/<job>/`. Those files were made after
the snapshot, so the restored OpenBao does not know them: every job login now fails. This gives
every job a new one (it asks your OpenBao admin login, or a token, once):
```bash
vps-job-token reset all
```
On a server from before job logins (it still has `/etc/vps-setup/tokens/`), run
`vps-job-token migrate` instead.
Finally `systemctl start openbao-backup` again: it must end with `Backup OK`.

---

## B. Disaster: the server is gone, restore on a brand new VPS

You rebuild the server, then load the latest snapshot into a fresh, empty OpenBao. The order matters.

**B1. Gather what you need** (table in section 1) from Bitwarden or your password manager. If
Bitwarden is not available, see section C for the Drive part.

**B2. Rebuild the server up to OpenBao, but stop before `71-openbao-init.sh`.** Follow SKILL.md
sections 0 and 1, then run the scripts one by one (`00-preflight` ... `60-python`, then `70-openbao`)
instead of `install.sh`, because `71` would create *new* keys. Use the **same** `config.env` values as
before, especially `OPENBAO_AUTO_UNSEAL` (changing it makes the old snapshot unreadable).

*Only if you use auto-unseal:* before running `70-openbao.sh`, put the **original seal key** on the
server. `70` creates a random new key when none exists, and a new key cannot open the old data.
The file name is in the note of the Bitwarden secret `<hostname>/openbao-seal-key`
(`unseal-<id>.key`). The key is stored there in base64 text; the commands below turn it back into a
32-byte file, owned by the user OpenBao runs as:
```bash
# 1. find the numeric user and group of OpenBao inside its image
IMG="openbao/openbao:<version you used, e.g. 2.7.3>"
OB_UID="$(docker run --rm --entrypoint id "$IMG" -u openbao)"
OB_GID="$(docker run --rm --entrypoint id "$IMG" -g openbao)"
# 2. create the folder the key goes in
install -d -m 700 -o "$OB_UID" -g "$OB_GID" /opt/openbao/seal
# 3. paste the base64 key at the hidden prompt and decode it into the file
read -rsp "Seal key (base64, hidden): " B64; echo
printf '%s' "$B64" | base64 -d > /opt/openbao/seal/unseal-<id>.key
unset B64
# 4. give it to OpenBao's user, readable by it only
chown "$OB_UID:$OB_GID" /opt/openbao/seal/unseal-<id>.key
chmod 400 /opt/openbao/seal/unseal-<id>.key
# 5. check: this must print 32
wc -c < /opt/openbao/seal/unseal-<id>.key
```
Now run `70-openbao.sh`. OpenBao starts, empty and not initialized. That is expected.

**B3. Get the snapshot onto the server**, in `/var/backups/openbao`, and check it. This needs the
`rclone.conf` from Bitwarden. It holds your Drive login, so it is written only to RAM (`/run`) and
shredded right after:
```bash
install -d -m 700 /run/vps-setup                    # a private folder in RAM
( umask 077; cat > /run/vps-setup/rclone.conf )     # now paste the whole rclone.conf, press Enter, then Ctrl-D
rclone --config /run/vps-setup/rclone.conf lsl gdrive-crypt:openbao | sort -k2,3 | tail -6   # list the newest files
```
You must see readable names like `openbao-2026...snap`. Pick the newest `.snap` (or an older one if
you suspect the newest) and download it with its fingerprint file, then check it:
```bash
rclone --config /run/vps-setup/rclone.conf copy gdrive-crypt:openbao /var/backups/openbao \
  --include "<snapshot>" --include "<snapshot>.sha256"
( cd /var/backups/openbao && sha256sum -c <snapshot>.sha256 )    # must print "<snapshot>: OK"
shred -u /run/vps-setup/rclone.conf                              # erase the config
```
If Bitwarden has no usable `rclone.conf` or the Drive login expired, use section C instead.

**B4. Give the empty OpenBao a throw-away identity.** A restore needs a running, initialized OpenBao
to talk to. We create one with a single temporary key; the restore will replace all of it.
```bash
# manual unseal:
docker exec openbao bao operator init -key-shares=1 -key-threshold=1
docker exec -it openbao bao operator unseal      # paste the "Unseal Key 1" it printed
# auto-unseal (it unseals by itself thanks to the seal key from B2):
docker exec openbao bao operator init -recovery-shares=1 -recovery-threshold=1
```
Write down the printed **Initial Root Token**: you need it for the next step only.

**B5. Restore, with `-force`.** The new node's keys differ from the ones inside the snapshot;
`-force` tells OpenBao to install the snapshot anyway.
```bash
read -rsp "Temporary root token (hidden): " BAO_TOKEN; echo
export BAO_TOKEN
bao operator raft snapshot restore -force /openbao/backup/<snapshot>
unset BAO_TOKEN
```
From now on the temporary key and token are gone: the data and its keys are the **original** ones.

**B6. Unseal with the ORIGINAL keys.**
```bash
bao-unseal                       # manual unseal: type 3 of your 5 original unseal keys (hidden)
```
With auto-unseal, restart OpenBao instead; it unseals itself using the seal key from B2:
`docker restart openbao`. Check:
```bash
docker exec openbao bao status   # "Initialized true" and "Sealed false"
```
If a key is "Rejected", it does not belong to this installation (check you did not mix it up with
the temporary key of B4).

**B7. Finish the setup and give the jobs new tokens.** The jobs' token files lived on the old
server, so they are recreated. `71-openbao-init.sh` detects `Already initialized` and only creates
what is missing, asking for an admin token (the original root token, or a new one: see the box in
section 1). Then run the other steps you use, which now read their settings from the restored
OpenBao:
```bash
cd <where you cloned>/ovh-vps-setup/scripts
bash 71-openbao-init.sh
bash 72-vpn.sh           # only if you use the VPN
bash 73-openbao-domain.sh   # only if you use a domain for OpenBao
bash 80-backup.sh        # no rclone setup needed: the config came back with the snapshot
bash 85-notify.sh        # only if you use Discord alerts
systemctl start openbao-backup && journalctl -u openbao-backup -n 20 --no-pager   # must end with "Backup OK"
```
The VPN certificate authority comes back with the snapshot, so existing VPN profiles keep working.

**B8. Clean up.** Revoke the root token again (`export BAO_TOKEN=<token>; bao token revoke -self`),
run `bws-forget` if you gave the server a Bitwarden token, and re-add the new server's GitHub deploy
key for the `claude` user (a rebuilt server has new SSH keys).

---

## C. Restore with only the two crypt passwords (Bitwarden not available)

*When:* you cannot reach Bitwarden, or the `rclone.conf` stored there is lost or its Drive login
expired. What you still hold is the two crypt passwords (saved in your password manager when you
set up the backup) and your Google account. That is enough to read the backups on any computer with
rclone installed (rclone.org/downloads). You **still need the original keys** (section 1) afterwards.

**C1. Create the two rclone remotes by hand.** First, on a computer with a web browser, get a Drive
login token: `rclone authorize "drive"` and copy the token it prints. Then, on the computer you
restore from, run `rclone config` and create:
- remote `gdrive`: type `drive`, scope `drive.file`, answer **No** to "auto config", paste the token.
  If you originally used your own `client_id` / `client_secret`, enter the same ones: with the
  `drive.file` scope, rclone only sees files created by the same app, so otherwise the folder looks empty.
- remote `gdrive-crypt`: type `crypt`, remote `gdrive:vps-backups`, keep the default filename
  and directory-name encryption (`standard` / `true`), choose "Enter your own password" and give the
  **password** and then **password 2** (the two you saved).

**C2. Test that the passwords are right.**
```bash
rclone ls gdrive-crypt:openbao
```
Readable names (`openbao-2026...snap`) mean the passwords work. Empty or an error like
`illegal base64 data` means a wrong password, a wrong filename option or a different Drive app.

**C3. Download one snapshot and check it.**
```bash
mkdir -p ~/restore && cd ~/restore
rclone copy gdrive-crypt:openbao . --include "<snapshot>" --include "<snapshot>.sha256"
sha256sum -c <snapshot>.sha256       # must print "<snapshot>: OK"
```
Copy the `.snap` into `/var/backups/openbao` on the new server (`scp`) and continue at **B4**.

**C4. Clean up this computer.** Its rclone config now contains your Drive login and the crypt
passwords: `shred -u ~/.config/rclone/rclone.conf; rm -rf ~/restore`.

---

## D. Check the offsite backup in one command

This proves, without touching OpenBao's data, that the Drive login still works, that the crypt
passwords are right and that the newest snapshot is not damaged. Run it monthly, or whenever you are
unsure:
```bash
sudo vps-backup-verify
```
It prints the newest files on Drive and ends with `Offsite backup OK` (or says what is wrong).
Installed by `80-backup.sh`; on older installs, re-run `80-backup.sh`.

What it does, if you ever need to do it by hand (as root, in bash):
```bash
# 1. a private place in RAM for the rclone config (never on disk)
install -d -m 700 /run/vps-setup
# 2. ask OpenBao for the rclone config, as the backup job, and save it in that place
# (a 1-hour token of the backup job; its single-use login is renewed by this call)
export BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN="$(vps-job-token backup)"
docker exec -e BAO_TOKEN -e BAO_ADDR openbao bao kv get -mount=vps-setup-skill -field=rclone_conf config/backup \
  > /run/vps-setup/rclone.conf
docker exec -e BAO_TOKEN -e BAO_ADDR openbao bao token revoke -self   # the token is no longer needed
unset BAO_TOKEN
# 3. list the Drive folder: readable names prove the crypt passwords work
rclone --config /run/vps-setup/rclone.conf ls gdrive-crypt:openbao
# 4. download the newest snapshot and its fingerprint into a temporary folder
T="$(mktemp -d /run/vps-setup/verify.XXXXXX)"   # in RAM
rclone --config /run/vps-setup/rclone.conf copy gdrive-crypt:openbao "$T" --include "<snapshot>" --include "<snapshot>.sha256"
# 5. compare the fingerprint: must print "<snapshot>: OK"
( cd "$T" && sha256sum -c <snapshot>.sha256 )
# 6. erase the config and the download
find "$T" -type f -exec shred -u {} +; shred -u /run/vps-setup/rclone.conf; rm -rf "$T"
```

---

## E. Practice restore (every quarter, and after upgrading OpenBao)

A backup you never restored is only a hope. This test restores the latest snapshot into a
**throw-away OpenBao container** that has no network and is deleted afterwards. The real OpenBao is
not touched. It proves two things: the snapshot is valid, **and** your saved keys really open it.
You need 3 original unseal keys (manual unseal) or, with auto-unseal, the seal key already on the
server in `/opt/openbao/seal`.

**E1. Prepare a test copy and start the test container.**
```bash
IMG="$(docker inspect -f '{{.Config.Image}}' openbao)"          # same OpenBao version as the real one
SNAP="$(ls -t /var/backups/openbao/*.snap | head -1)"            # the newest snapshot
( cd /var/backups/openbao && sha256sum -c "$(basename "$SNAP").sha256" )   # must print OK
OB_UID="$(docker run --rm --entrypoint id "$IMG" -u openbao)"
OB_GID="$(docker run --rm --entrypoint id "$IMG" -g openbao)"
W="$(mktemp -d)"                                                 # a scratch folder
mkdir "$W/data" "$W/logs" "$W/backup"
cp -r /opt/openbao/config "$W/config"                            # same settings as the real one
cp "$SNAP" "$W/backup/test.snap"
chown -R "$OB_UID:$OB_GID" "$W"                                  # let OpenBao's user write there
docker run -d --name openbao-test --network none --cap-add IPC_LOCK \
  -v "$W/config:/openbao/config:ro" -v "$W/data:/openbao/data" -v "$W/logs:/openbao/logs" \
  -v "$W/backup:/openbao/backup" -v /opt/openbao/seal:/openbao/seal:ro "$IMG" server
sleep 5
```
(`--network none`: the test container cannot reach the internet or your other containers.)

**E2. Restore into it.** With **manual unseal**:
```bash
docker exec openbao-test bao operator init -key-shares=1 -key-threshold=1    # prints a temporary key and root token
docker exec -it openbao-test bao operator unseal                              # paste the temporary key
docker exec -it -e BAO_TOKEN=<temporary root token> openbao-test \
  bao operator raft snapshot restore -force /openbao/backup/test.snap
docker exec -it openbao-test bao operator unseal    # now 3 times, with 3 ORIGINAL unseal keys
```
With **auto-unseal**:
```bash
docker exec openbao-test bao operator init -recovery-shares=1 -recovery-threshold=1
docker exec -e BAO_TOKEN=<temporary root token> openbao-test \
  bao operator raft snapshot restore -force /openbao/backup/test.snap
docker restart openbao-test; sleep 5       # unseals itself with the original seal key
```

**E3. The test passes if** the status shows `Initialized true` and `Sealed false`:
```bash
docker exec openbao-test bao status
```
If the original root token still works, you can also look inside:
`docker exec -e BAO_TOKEN=<original root token> openbao-test bao kv list -mount=vps-setup-skill config`.

**E4. Clean up** (always):
```bash
docker rm -f openbao-test
rm -rf "$W"
```
The temporary keys and tokens above are worthless once the container is gone, but do not leave real
keys in your shell history: start with `set +o history` (or type a space before the line if your
shell ignores such lines), and `exit` the shell afterwards. Note the date of the test; and run
section D too, since that is the part that fails silently (an expired Drive login, a changed
password).

---

## Troubleshooting

| What you see | Meaning and fix |
|---|---|
| `Rejected` for every unseal key after a restore | The keys are not from this installation (or you typed the temporary key of B4). Use the keys from the original `71-openbao-init.sh` run. |
| `didn't find section in config file` | The `rclone.conf` has no `gdrive-crypt` remote. See SKILL.md section 4. |
| `rclone ls` shows nothing, or `illegal base64 data` | Wrong crypt passwords or filename options, or a Drive login from another app (scope `drive.file`). See C1. |
| `sha256sum -c` says `FAILED` | The download is damaged: copy it again; if it fails again use the previous day's snapshot. |
| Restore says permission denied | The token may not restore snapshots. Use the root token, or make one (box in section 1). |
| Auto-unseal: `failed to decrypt` when OpenBao starts | The seal key file is not the original one (content or name). Put the original back (B2) and restart. |
| `71-openbao-init.sh` says the audit log is not on | Re-run `70-openbao.sh` (it rewrites `openbao.hcl` with the audit block), then `71` again. |
