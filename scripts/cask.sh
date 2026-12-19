#!/usr/bin/env bash
# Usage: APP=<app> VERSION=<X.Y.Z> cask.sh SHA256
# Prints the Homebrew cask for an app with the homebrew channel, SHA256 being its dmg's checksum.
# check.sh validates every value taken from apps/<app>.yml before it reaches the Ruby.
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

apps_dir=${APPS_DIR:-$(dirname "$0")/../apps}
"$(dirname "$0")/check.sh"
[[ ${1:-} =~ ^[0-9a-f]{64}$ ]] || die "'${1:-}' is not a SHA-256 checksum"
app_file=$apps_dir/$APP.yml
[[ $(yq '.channels[] | select(. == "homebrew")' "$app_file") ]] \
  || die "apps/$APP.yml does not have the homebrew channel"
field() { yq "$1 // \"\"" "$app_file"; }

file=$(field .homebrew.file)
file=${file//'{version}'/'#{version}'}
arch=$(field .homebrew.arch)
homepage=$(field .homepage)
# Homebrew wants a slash after a bare domain.
[[ $homepage == https://*/* ]] || homepage+=/

cat <<CASK
cask "$APP" do
  version "$VERSION"
  sha256 "$1"

  url "https://packages.ufosoft.app/downloads/$APP/$file"
  name "$(field .name)"
  desc "$(field .description)"
  homepage "$homepage"
${arch:+
  depends_on arch: :$arch}
  depends_on :macos

  app "$(field .homebrew.app)"
end
CASK
