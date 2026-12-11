#!/usr/bin/env bash
# Docker Engine + Compose plugin from Docker's official apt repo, hardened daemon.json.
source "$(dirname "$0")/lib.sh"; require_root; load_config

if ! command -v docker &>/dev/null; then
  for p in docker.io docker-doc docker-compose podman-docker containerd runc; do apt-get remove -y -q "$p" &>/dev/null || true; done
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  . /etc/os-release
  write_file /etc/apt/sources.list.d/docker.sources 0644 <<CONF || (( $? == 1 ))
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: ${UBUNTU_CODENAME:-$VERSION_CODENAME}
Components: stable
Signed-By: /etc/apt/keyrings/docker.asc
CONF
  apt-get update -q || die "Docker repo has no packages for this Ubuntu release yet. Use 24.04 or wait."
  apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi

# "ip": "127.0.0.1" is the key fix: "-p 8080:80" now binds to localhost only, so Docker can
# no longer silently punch holes through UFW. Publish on 0.0.0.0 explicitly when you mean it.
RESTART=0
write_file /etc/docker/daemon.json 0644 <<'CONF' && RESTART=1 || (( $? == 1 ))
{
  "ip": "127.0.0.1",
  "log-driver": "local",
  "log-opts": { "max-size": "20m", "max-file": "5" },
  "no-new-privileges": true,
  "live-restore": true,
  "userland-proxy": false,
  "icc": false,
  "default-address-pools": [ { "base": "172.30.0.0/16", "size": 24 } ]
}
CONF
systemctl enable --now docker containerd
(( RESTART )) && systemctl restart docker

# docker group == root-equivalent. claude gets it so it can run its project containers.
usermod -aG docker "$CLAUDE_USER"

# Shared network that projects join to reach OpenBao (internal: no internet egress through it).
docker network inspect secrets &>/dev/null || docker network create --internal secrets

# Weekly cleanup. Containers are never removed, running or stopped (OpenBao or a project stopped
# by an error keeps its container), so their images are kept too. Volumes and bind mounts
# (OpenBao's data in /opt/openbao) are never touched. Removed: build cache older than a week,
# untagged images, and images no container uses that are older than 30 days.
write_file /etc/cron.weekly/docker-prune 0755 <<'CONF' || (( $? == 1 ))
#!/bin/sh
docker builder prune -f --filter "until=168h" >/dev/null 2>&1
docker image prune -f >/dev/null 2>&1
docker image prune -af --filter "until=720h" >/dev/null 2>&1
exit 0
CONF

docker run --rm hello-world >/dev/null && ok "Docker works: $(docker --version)"
docker image rm hello-world >/dev/null 2>&1 || true
docker compose version
