#!/usr/bin/env bash
# Usage: APP=<app> VERSION=<X.Y.Z> check.sh [STAGED_DIR SUMS_FILE]
# Validates the inputs and, given a directory, its files and the packages in them against
# apps/<app>.yml. Writes the files' checksums to SUMS_FILE and a Markdown table of them to stdout.
set -euo pipefail
shopt -s inherit_errexit

die() { echo "error: $*" >&2; exit 1; }

apps_dir=${APPS_DIR:-$(dirname "$0")/../apps}
[[ ${APP:-} =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "app '${APP:-}' is not a valid app name"
[[ -f $apps_dir/$APP.yml ]] || die "apps/$APP.yml does not exist"
[[ ${VERSION:-} =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] \
  || die "version '${VERSION:-}' is not X.Y.Z"
(($# == 0)) && exit 0
staged=$1 sums=$2

channel_list=$(yq '.channels[]' "$apps_dir/$APP.yml")
package_list=$(yq '.packages[]' "$apps_dir/$APP.yml")
file_list=$(yq '.files[]' "$apps_dir/$APP.yml")
channels=()
packages=()
patterns=()
[[ -z $channel_list ]] || mapfile -t channels <<<"$channel_list"
[[ -z $package_list ]] || mapfile -t packages <<<"$package_list"
[[ -z $file_list ]] || mapfile -t patterns <<<"$file_list"
for channel in "${channels[@]}"; do
  [[ $channel == apt || $channel == dnf ]] \
    || die "channel '$channel' in apps/$APP.yml is not supported yet; only apt and dnf are"
done
((${#patterns[@]})) || die "apps/$APP.yml lists no files"

# Every file but a feed carries the version, since a published file is never replaced.
expected=()
for pattern in "${patterns[@]}"; do
  [[ $pattern == *'{version}'* || $pattern == latest*.yml ]] \
    || die "'$pattern' in apps/$APP.yml must contain {version}"
  name=${pattern//'{version}'/$VERSION}
  [[ $name =~ ^[A-Za-z0-9][A-Za-z0-9._+-]*$ ]] || die "'$pattern' is not a plain file name"
  expected+=("$name")
done

has() { [[ " ${channels[*]} " == *" $1 "* ]]; }
listed() { grep -q "$1" < <(printf '%s\n' "${expected[@]}"); }
listed '\.deb$' && ! has apt && die "apps/$APP.yml lists a .deb but not the apt channel"
listed '\.rpm$' && ! has dnf && die "apps/$APP.yml lists an .rpm but not the dnf channel"
has apt && ! listed '\.deb$' && die "apps/$APP.yml has the apt channel but lists no .deb"
has dnf && ! listed '\.rpm$' && die "apps/$APP.yml has the dnf channel but lists no .rpm"

missing=$(comm -23 <(printf '%s\n' "${expected[@]}" | sort) <(find "$staged" -mindepth 1 -printf '%P\n' | sort))
unlisted=$(comm -13 <(printf '%s\n' "${expected[@]}" | sort) <(find "$staged" -mindepth 1 -printf '%P\n' | sort))
[[ -z $missing ]] || die "missing from staging: $(tr '\n' ' ' <<<"$missing")"
[[ -z $unlisted ]] || die "not listed in apps/$APP.yml: $(tr '\n' ' ' <<<"$unlisted")"

# apt and dnf act on the name inside a package, whatever its file is called. An essential deb, and
# an rpm that obsoletes or supplements another package, also reach machines without the app.
describe() {
  local path=$staged/$1 name version arch source essential epoch claims package listed=
  case $1 in
    *.deb)
      name=$(dpkg-deb -f "$path" Package)
      version=$(dpkg-deb -f "$path" Version)
      arch=$(dpkg-deb -f "$path" Architecture)
      source=$(dpkg-deb -f "$path" Source)
      essential=$(dpkg-deb -f "$path" Essential)
      [[ $arch =~ ^(amd64|arm64|all)$ ]] || die "$1 has architecture '$arch'"
      [[ -z $source || $source == "$name" ]] || die "$1 has source '$source', not its own name"
      [[ -z $essential || $essential == no ]] || die "$1 is marked essential"
      ;;
    *.rpm)
      name=$(rpm -qp --qf '%{NAME}' "$path")
      version=$(rpm -qp --qf '%{VERSION}' "$path")
      arch=$(rpm -qp --qf '%{ARCH}' "$path")
      epoch=$(rpm -qp --qf '%{EPOCHNUM}' "$path")
      claims=$(rpm -qp --obsoletes --supplements "$path")
      [[ $arch =~ ^(x86_64|aarch64|noarch)$ ]] || die "$1 has architecture '$arch'"
      # dnf ranks an epoch above the version, so one would outrank every later release.
      [[ $epoch == 0 ]] || die "$1 sets epoch $epoch"
      [[ -z $claims ]] || die "$1 obsoletes or supplements another package: $claims"
      ;;
    *) return ;;
  esac
  for package in "${packages[@]}"; do
    [[ $name != "$package" ]] || listed=1
  done
  [[ $listed ]] || die "$1 is package '$name', which apps/$APP.yml does not list"
  [[ $version == "$VERSION" ]] || die "$1 has version $version, not $VERSION"
  echo "$name $version ($arch)"
}

(cd "$staged" && printf '%s\n' "${expected[@]}" | sort | xargs -d '\n' sha256sum --) >"$sums"

rows=
while read -r sum name; do
  package=$(describe "$name")
  # shellcheck disable=SC2016 # Markdown code spans, not expansions.
  printf -v row '| `%s` | %s | %s | `%s` | %s |\n' "$name" "${package:--}" \
    "$(stat -c %s "$staged/$name")" "$sum" \
    "$(date -u -d "@$(stat -c %Y "$staged/$name")" '+%F %T')"
  rows+=$row
done <"$sums"

echo "### $APP $VERSION"
echo
echo "| File | Package | Size (bytes) | SHA-256 | Uploaded (UTC) |"
echo "| --- | --- | --- | --- | --- |"
printf '%s' "$rows"
