#!/usr/bin/env bash
# Usage: verify.sh WORK
# Serves WORK/site and installs the packages in WORK/install with the setup commands in the README,
# in an Ubuntu and a Fedora container. Needs only docker. No container sees the signing key.
set -euo pipefail

work=$(cd "$1" && pwd)
url=https://packages.ufosoft.app
local=http://127.0.0.1:18080
server=ufopkg-serve-$$

docker run -d --rm --name "$server" -v "$work/site:/srv:ro" busybox:1.37 \
  httpd -f -p 18080 -h /srv >/dev/null
trap 'docker stop "$server" >/dev/null' EXIT

# The clients share the server's network, so nothing is published on the machine's ports.
client() {
  docker run --rm --name "ufopkg-$1-$$" --network "container:$server" \
    -v "$work/install:/install:ro" "$2" sh -euc "sudo() { \"\$@\"; }; $3"
}

if [[ -s $work/install/apt ]]; then
  client apt ubuntu:26.04 "
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq && apt-get install -y -qq curl >/dev/null
    sudo install -d -m 0755 /etc/apt/keyrings
    curl -fsSL $local/ufosoft.gpg | sudo tee /etc/apt/keyrings/ufosoft.gpg >/dev/null
    echo 'deb [signed-by=/etc/apt/keyrings/ufosoft.gpg] $local/apt stable main' \
      | sudo tee /etc/apt/sources.list.d/ufosoft.list >/dev/null
    sudo apt-get update -qq --error-on=any
    sudo apt-get install -y -qq \$(cat /install/apt) >/dev/null
    dpkg-query -W \$(cut -d= -f1 /install/apt)"
fi

if [[ -s $work/install/dnf ]]; then
  # The README downloads ufosoft.repo as is; here its URLs point at the local server. Fedora skips
  # a repository it cannot verify, so that is made an error.
  client dnf fedora:45 "
    curl -fsSL $local/rpm/ufosoft.repo | sed 's|$url|$local|' \
      | sudo tee /etc/yum.repos.d/ufosoft.repo >/dev/null
    sudo dnf install -y -q --setopt=skip_if_unavailable=0 \$(cat /install/dnf) >/dev/null
    rpm -q \$(cat /install/dnf)"
fi
