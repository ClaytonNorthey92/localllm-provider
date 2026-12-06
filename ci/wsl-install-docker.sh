#!/usr/bin/env bash
# Runs as root inside a WSL2 Ubuntu distro on the Windows CI runner.
# Installs Docker Engine + the compose plugin (if missing) and makes sure
# dockerd is running. Idempotent: safe to call before every step that needs
# Docker, in case the distro was stopped between steps.
set -euo pipefail

if [[ "$(uname -r)" != *microsoft-standard-WSL2* ]]; then
  echo "::error::not running under WSL2 (kernel: $(uname -r))"
  exit 1
fi

if ! command -v dockerd >/dev/null 2>&1; then
  echo "::group::Install Docker Engine"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl jq
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  # shellcheck disable=SC1091
  . /etc/os-release
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  echo "::endgroup::"
fi

if ! docker info >/dev/null 2>&1; then
  echo "Starting dockerd"
  # systemd is not guaranteed in the CI distro; run the daemon directly.
  setsid nohup dockerd >/var/log/dockerd.log 2>&1 < /dev/null &
  for _ in $(seq 1 60); do
    docker info >/dev/null 2>&1 && break
    sleep 1
  done
  if ! docker info >/dev/null 2>&1; then
    echo "::error::dockerd did not start"
    cat /var/log/dockerd.log
    exit 1
  fi
fi

docker version
docker compose version
