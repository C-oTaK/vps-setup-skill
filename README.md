# vps-setup-skill

A Claude skill, `ovh-vps-setup`, that turns a fresh OVH Ubuntu LTS VPS into a hardened host for
Claude projects: key-only SSH on a custom port, UFW + fail2ban, unattended security updates,
Docker bound to localhost, Miniforge Python, and OpenBao for secrets with encrypted offsite backups.
Generated secrets can optionally go straight to Bitwarden Secrets Manager.

See [`ovh-vps-setup/SKILL.md`](ovh-vps-setup/SKILL.md) for what it builds and how to run it.

## Install the skill

Download `ovh-vps-setup-<version>.zip` from the
[latest release](../../releases/latest) and add it to Claude as a skill, or copy the
`ovh-vps-setup/` folder into your skills directory.

## Releases

Versions are cut automatically by [semantic-release](https://semantic-release.org) from the
commit messages:

| Branch    | Release              | Example         |
|-----------|----------------------|-----------------|
| `develop` | prerelease, `beta`   | `1.0.0-beta.1`  |
| `main`    | stable               | `1.0.0`         |

Each release gets a git tag, GitHub release notes and the zipped skill as an asset.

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
