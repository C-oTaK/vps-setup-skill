# vps-setup-skill

A Claude skill, `ovh-vps-setup`, that turns a fresh OVH Ubuntu LTS VPS into a hardened host for
Claude projects: key-only SSH on a custom port, UFW + fail2ban, unattended security updates,
Docker bound to localhost, Miniforge Python, and OpenBao for secrets with encrypted offsite backups.
Optional: generated secrets go straight to Bitwarden Secrets Manager, and a self-hosted OpenVPN
gives private, TLS-protected access to OpenBao.

## In short

- **Goal:** turn a fresh OVH VPS into a safe home for projects that Claude builds and runs, in a
  few guided steps you can re-run at any time.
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
- **Versioned:** each release is a git tag; the server runs a chosen tag and updates with git.

See [`ovh-vps-setup/SKILL.md`](ovh-vps-setup/SKILL.md) for what it builds and how to run it.

**Seeing `?` instead of arrows in the shell prompt?** Install the MesloLGS NF font on the computer
you connect from and select it in your terminal (links and steps in SKILL.md, Troubleshooting).

## Get it onto the VPS

The VPS clones this repository with git and runs the scripts from a checked-out release tag:
the tag is the version. Updating is `git fetch --tags && git checkout <new tag>`. Step 1 of
[`SKILL.md`](ovh-vps-setup/SKILL.md#1-clone-the-repository-and-configure) has the commands,
including the read-only deploy key the VPS needs because the repository is private.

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
