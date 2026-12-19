#!/usr/bin/env bash
# Usage: APP=<app> VERSION=<X.Y.Z> tap.sh WORK TAP_URL
# For an app with the homebrew channel, writes Casks/<app>.rb in the tap at TAP_URL from the dmg in
# WORK/site, which publish.sh has written, and pushes it if it changed.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
app_file=${APPS_DIR:-$repo/apps}/$APP.yml
"$repo/scripts/check.sh"
if [[ -z $(yq '.channels[] | select(. == "homebrew")' "$app_file") ]]; then
  echo "apps/$APP.yml does not have the homebrew channel"
  exit 0
fi

work=$(cd "$1" && pwd)
file=$(yq '.homebrew.file' "$app_file")
sum=$(sha256sum "$work/site/downloads/$APP/${file//'{version}'/$VERSION}" | cut -d' ' -f1)
tap=$work/tap
rm -rf "$tap"
git clone --quiet "$2" "$tap"
mkdir -p "$tap/Casks"
"$repo/scripts/cask.sh" "$sum" >"$tap/Casks/$APP.rb"
git -C "$tap" add "Casks/$APP.rb"
if git -C "$tap" diff --cached --quiet; then
  echo "Casks/$APP.rb already has $VERSION"
  exit 0
fi
git -C "$tap" -c user.name='github-actions[bot]' \
  -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
  commit --quiet -m "$APP $VERSION"
git -C "$tap" push --quiet origin HEAD
