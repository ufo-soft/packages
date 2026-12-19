#!/usr/bin/env bash
# Usage: test.sh
# Runs the publish scripts end to end on throwaway packages and a throwaway key. Local directories
# stand in for the buckets, and run() plays the workflow's steps between them. Needs only docker.
# shellcheck disable=SC2016 # Single-quoted scripts expand inside the tools container.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
mkdir -p "$t/apps" "$t/staging" "$t/host" "$t/state"

# The publish job's tools, as on GitHub's ubuntu-24.04 runner, with the git and yq it ships.
docker build -q -t ufopkg-tools - >/dev/null <<'DOCKERFILE'
FROM ubuntu:24.04
RUN apt-get update -qq \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    reprepro createrepo-c rpm gnupg curl ca-certificates >/dev/null \
 && rm -rf /var/lib/apt/lists/*
RUN arch=$(dpkg --print-architecture) \
 && case $arch in \
      amd64) sum=6e92be74575f4a03255b0aff9f7fcba37071a26c955387d4f62ca21ed4e190e9 ;; \
      arm64) sum=69d0349df0e6b6bcedc7261d4672c09169505fbbbce277e4a20dcec8ee7580e9 ;; \
    esac \
 && curl -fsSLo /usr/local/bin/yq "https://github.com/mikefarah/yq/releases/download/v4.55.1/yq_linux_$arch" \
 && echo "$sum  /usr/local/bin/yq" | sha256sum -c --quiet \
 && chmod +x /usr/local/bin/yq
RUN apt-get update -qq \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends git >/dev/null \
 && rm -rf /var/lib/apt/lists/*
DOCKERFILE

n=0
tools() {
  n=$((n + 1))
  docker run --rm --name "ufopkg-tools-$$-$n" --user "$(id -u):$(id -g)" -e HOME=/tmp \
    -e APP -e VERSION -e APPS_DIR=/t/apps -e PUBLIC_KEY -v "$repo:/repo:ro" -v "$t:/t" -w /t \
    ufopkg-tools bash -euc "$1"
}
put() { mkdir -p "$(dirname "$2")" && cp -p "$1" "$2"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

# A throwaway signing key, imported into a fresh GNUPGHOME for each run like the workflow's.
tools 'export GNUPGHOME=$(mktemp -d)
  gpg --batch --quiet --passphrase "" --quick-gen-key "Test <test@example.invalid>" rsa3072 sign never
  gpg --armor --export >/t/public.asc
  gpg --armor --export-secret-keys >/t/secret.asc
  gpg --batch --quiet --passphrase "" --quick-gen-key "Other <other@example.invalid>" rsa3072 sign never
  gpg --armor --export other@example.invalid >/t/other.asc' 2>/dev/null
export PUBLIC_KEY=/t/public.asc

# A bare repository with a README stands in for the Homebrew tap.
tools 'git init --quiet --bare -b main /t/tap.git
  git clone --quiet /t/tap.git /t/seed 2>/dev/null && echo tap >/t/seed/README.md
  git -C /t/seed add README.md && git -C /t/seed -c user.name=Test -c user.email=test@example.invalid \
    commit --quiet -m seed && git -C /t/seed push --quiet origin HEAD:main'
tap_head() { tools 'git -C /t/tap.git rev-parse main'; }
seeded=$(tap_head)

# stage APP VERSION [SALT]: a deb and an rpm for both architectures, plus an AppImage and a feed for
# alpha. SALT changes the content but not the version. DEB_NAME, DEB_FIELD, RPM_NAME and RPM_TAG
# put another name or an extra line in the packages, whose file names stay the same.
stage() {
  local dir=$t/staging/$1/$2
  rm -rf "$dir" && mkdir -p "$dir"
  tools "dir=/t/staging/$1/$2 name=ufotest-$1 version=$2 salt='${3:-}'
    deb_name='${DEB_NAME:-ufotest-$1}' deb_field='${DEB_FIELD:-}'
    rpm_name='${RPM_NAME:-ufotest-$1}' rpm_tag='${RPM_TAG:-}'"'
    work=$(mktemp -d)
    for arch in amd64 arm64; do
      mkdir -p $work/$arch/DEBIAN $work/$arch/usr/bin
      printf "#!/bin/sh\necho %s %s %s\n" $name $version "$salt" >$work/$arch/usr/bin/$name
      chmod 755 $work/$arch/usr/bin/$name
      printf "Package: %s\nVersion: %s\nArchitecture: %s\nSection: misc\nPriority: optional\nMaintainer: Test <test@example.invalid>\nDescription: test package\n%s" \
        $deb_name $version $arch "${deb_field:+$deb_field
}" >$work/$arch/DEBIAN/control
      dpkg-deb -Zxz --root-owner-group --build $work/$arch $dir/${name}_${version}_$arch.deb >/dev/null
    done
    cat >$work/spec <<SPEC
Name: $rpm_name
Version: $version
Release: 1
$rpm_tag
Summary: test package
License: MIT
%description
test package
%install
install -D -m 755 $work/amd64/usr/bin/$name %{buildroot}/usr/bin/$name
%files
%defattr(-,root,root)
/usr/bin/$name
SPEC
    for arch in x86_64 aarch64; do
      rpmbuild -bb --quiet --target $arch --define "_topdir $work/rpm" \
        --define "_build_id_links none" $work/spec >/dev/null 2>&1
      cp $work/rpm/RPMS/$arch/$rpm_name-$version-1.$arch.rpm $dir/$name-$version-1.$arch.rpm
    done'
  if [[ $1 == alpha ]]; then
    echo "AppImage $2 ${3:-}" >"$dir/Alpha-$2.AppImage"
    echo "version: $2" >"$dir/latest-linux.yml"
  fi
}

for app in alpha beta; do
  cat >"$t/apps/$app.yml" <<YAML
name: Test $app
description: Test app
homepage: https://example.invalid
channels: [apt, dnf]
packages: [ufotest-$app]
files:
  - ufotest-${app}_{version}_amd64.deb
  - ufotest-${app}_{version}_arm64.deb
  - ufotest-$app-{version}-1.x86_64.rpm
  - ufotest-$app-{version}-1.aarch64.rpm
YAML
done
printf '%s\n' '  - Alpha-{version}.AppImage' '  - latest-linux.yml' >>"$t/apps/alpha.yml"
cat >"$t/apps/gamma.yml" <<'YAML'
name: Test gamma
description: Test app
homepage: https://example.invalid
channels: [homebrew]
files:
  - Gamma-{version}-arm64.dmg
homebrew:
  file: Gamma-{version}-arm64.dmg
  app: Gamma.app
  arch: arm64
YAML

# run APP VERSION: the workflow's two jobs. BETWEEN runs after the check job; STOP_AFTER=files ends
# the uploads after the packages, as a failed step would.
run() {
  export APP=$1 VERSION=$2
  local w=$t/work key name
  rm -rf "$w" && mkdir -p "$w/check" "$w/staged" "$w/state" "$w/host/rpm"
  if [[ -d $t/staging/$APP/$VERSION ]]; then cp -pR "$t/staging/$APP/$VERSION/." "$w/check/"; fi
  tools '/repo/scripts/check.sh && /repo/scripts/check.sh work/check work/sums.check' >"$t/summary"
  ${BETWEEN:-true}

  cp -pR "$t/staging/$APP/$VERSION/." "$w/staged/"
  tools '/repo/scripts/check.sh work/staged work/sums >/dev/null
    diff -q work/sums.check work/sums >/dev/null \
      || { echo "error: the staged files changed after the check job" >&2; exit 1; }'
  cp -R "$t/state/." "$w/state/"
  if [[ -d $t/host/rpm/repodata ]]; then cp -R "$t/host/rpm/repodata" "$w/host/rpm/"; fi
  while read -r name key; do
    if [[ $name != latest*.yml && -f $t/host/$key ]]; then put "$t/host/$key" "$w/host/$key"; fi
  done < <(tools '/repo/scripts/route.sh work/staged')
  tools 'export GNUPGHOME=$(mktemp -d); gpg --batch --quiet --import /t/secret.asc 2>/dev/null
    /repo/scripts/publish.sh work'
  "$repo/scripts/verify.sh" "$w"

  put "$w/state/versions/$APP" "$t/state/versions/$APP"
  while read -r key; do
    if [[ -e $t/host/$key ]]; then fail "$key would be overwritten"; fi
    put "$w/site/$key" "$t/host/$key"
  done <"$w/upload/files"
  if [[ ${STOP_AFTER:-} == files ]]; then return 0; fi
  if [[ -d $w/site/apt ]]; then cp -R "$w/state/db" "$t/state/"; fi
  while read -r key; do put "$w/site/$key" "$t/host/$key"; done <"$w/upload/indexes"
  while read -r key; do put "$w/site/$key" "$t/host/$key"; done <"$w/upload/feeds"
  tools '/repo/scripts/tap.sh work file:///t/tap.git' >/dev/null
}

# expect_error PATTERN APP VERSION: the run stops with an error matching PATTERN.
expect_error() {
  local status
  # set -e does not apply inside an if condition, so the run goes in a subshell of its own.
  set +e
  (set -e && run "$2" "$3") >"$t/out" 2>&1
  status=$?
  set -e
  ((status)) || fail "$2 $3 did not stop; expected: $1"
  grep -q -- "$1" "$t/out" || fail "$2 $3 stopped with: $(cat "$t/out")"
}

# Lines "<package> <version> <arch>" from the host's apt index, then the rpms in its dnf index.
apt_index() {
  cat "$t"/host/apt/dists/stable/main/binary-*/Packages \
    | awk '/^Package:/ { p = $2 } /^Version:/ { v = $2 } /^Architecture:/ { print p, v, $2 }' | sort
}
dnf_index() {
  local primary
  primary=$(sed -n 's|.*href="\(repodata/[^"]*-primary.xml.gz\)".*|\1|p' "$t/host/rpm/repodata/repomd.xml")
  gzip -dc "$t/host/rpm/$primary" | sed -n 's|.*<location href="packages/\(.*\)"/>.*|\1|p' | sort
}
# expect_index APT_LINES... DNF_LINES..., half each.
expect_index() {
  local half=$(($# / 2))
  [[ $(apt_index) == "$(printf '%s\n' "${@:1:half}")" ]] || fail "apt index: $(apt_index)"
  [[ $(dnf_index) == "$(printf '%s\n' "${@:half+1}")" ]] || fail "dnf index: $(dnf_index)"
}
immutable() {
  (cd "$t/host" && find apt/pool rpm/packages downloads -type f -not -name 'latest*.yml' \
    -exec shasum -a 256 {} + | sort)
}
both_apps=('ufotest-alpha 1.1.0 amd64' 'ufotest-alpha 1.1.0 arm64'
  'ufotest-beta 2.0.0 amd64' 'ufotest-beta 2.0.0 arm64'
  ufotest-alpha-1.1.0-1.aarch64.rpm ufotest-alpha-1.1.0-1.x86_64.rpm
  ufotest-beta-2.0.0-1.aarch64.rpm ufotest-beta-2.0.0-1.x86_64.rpm)

stage alpha 1.0.0
run alpha 1.0.0
expect_index 'ufotest-alpha 1.0.0 amd64' 'ufotest-alpha 1.0.0 arm64' \
  ufotest-alpha-1.0.0-1.aarch64.rpm ufotest-alpha-1.0.0-1.x86_64.rpm
for package in 'ufotest-alpha 1.0.0 (amd64)' 'ufotest-alpha 1.0.0 (x86_64)'; do
  grep -qF "| $package |" "$t/summary" || fail "the summary does not show $package"
done
[[ -f $t/host/downloads/alpha/Alpha-1.0.0.AppImage ]] || fail "the AppImage is missing"
grep -q '1.0.0' "$t/host/downloads/alpha/latest-linux.yml" || fail "the feed is missing"
ok "first publish"

cp -R "$t/work" "$t/forged"
tools 'gpg --dearmor </t/other.asc >/t/forged/site/ufosoft.gpg && cp /t/other.asc /t/forged/site/ufosoft.asc'
for client in apt dnf; do
  : >"$t/forged/install/apt"
  : >"$t/forged/install/dnf"
  cp "$t/work/install/$client" "$t/forged/install/$client"
  if "$repo/scripts/verify.sh" "$t/forged" >"$t/out" 2>&1; then fail "$client accepted another key"; fi
  grep -q -i 'NO_PUBKEY\|signature' "$t/out" || fail "$client failed with: $(cat "$t/out")"
done
ok "the install test fails when the repositories are signed with a key other than the published one"

stage alpha 1.1.0
run alpha 1.1.0
expect_index 'ufotest-alpha 1.1.0 amd64' 'ufotest-alpha 1.1.0 arm64' \
  ufotest-alpha-1.1.0-1.aarch64.rpm ufotest-alpha-1.1.0-1.x86_64.rpm
for old in apt/pool/main/u/ufotest-alpha/ufotest-alpha_1.0.0_amd64.deb \
  rpm/packages/ufotest-alpha-1.0.0-1.x86_64.rpm downloads/alpha/Alpha-1.0.0.AppImage; do
  [[ -f $t/host/$old ]] || fail "$old is gone"
done
grep -q '1.1.0' "$t/host/downloads/alpha/latest-linux.yml" || fail "the feed is not updated"
ok "a newer version replaces the old one in both indexes, and the old files stay"

stage beta 2.0.0
run beta 2.0.0
expect_index "${both_apps[@]}"
ok "a second app is published alongside, without the first app's packages present"

before=$(immutable)
run beta 2.0.0
[[ -s $t/work/upload/files ]] && fail "the rerun uploads $(cat "$t/work/upload/files")"
[[ $(immutable) == "$before" ]] || fail "the rerun changed published files"
expect_index "${both_apps[@]}"
ok "a rerun changes nothing"

stage alpha 1.2.0
STOP_AFTER=files run alpha 1.2.0
run alpha 1.2.0
expect_index 'ufotest-alpha 1.2.0 amd64' 'ufotest-alpha 1.2.0 arm64' \
  'ufotest-beta 2.0.0 amd64' 'ufotest-beta 2.0.0 arm64' \
  ufotest-alpha-1.2.0-1.aarch64.rpm ufotest-alpha-1.2.0-1.x86_64.rpm \
  ufotest-beta-2.0.0-1.aarch64.rpm ufotest-beta-2.0.0-1.x86_64.rpm
ok "a rerun finishes a run that stopped after uploading the packages"

stage alpha 1.3.0
rm "$t/staging/alpha/1.3.0/Alpha-1.3.0.AppImage"
expect_error 'missing from staging: Alpha-1.3.0.AppImage' alpha 1.3.0
ok "a missing file stops the run"

stage alpha 1.3.0
touch "$t/staging/alpha/1.3.0/notes.txt"
expect_error 'not listed in apps/alpha.yml: notes.txt' alpha 1.3.0
ok "an extra file stops the run"

stage alpha 1.3.0
staged=$t/staging/alpha/1.3.0
BETWEEN="cp $staged/ufotest-alpha_1.3.0_arm64.deb $staged/ufotest-alpha_1.3.0_amd64.deb" \
  expect_error 'the staged files changed after the check job' alpha 1.3.0
ok "a file that changes between the two jobs stops the run"

# bad_package ERROR [VARIABLE=VALUE]: a package that check.sh refuses, staged under a listed name.
bad_package() {
  (export "${2?}" && stage alpha 1.3.0)
  expect_error "$1" alpha 1.3.0
}
bad_package "is package 'xdg-utils', which apps/alpha.yml does not list" DEB_NAME=xdg-utils
bad_package "is package 'xdg-utils', which apps/alpha.yml does not list" RPM_NAME=xdg-utils
bad_package "has source 'xdg-utils', not its own name" 'DEB_FIELD=Source: xdg-utils'
bad_package 'is marked essential' 'DEB_FIELD=Essential: yes'
bad_package 'sets epoch 9' 'RPM_TAG=Epoch: 9'
bad_package 'obsoletes or supplements another package: tree' 'RPM_TAG=Obsoletes: tree'
bad_package 'obsoletes or supplements another package: tree' 'RPM_TAG=Supplements: tree'
ok "a package with another name, or that could reach machines without the app, stops the run"

before=$(immutable)
mv "$t/staging/alpha/1.2.0" "$t/published"
stage alpha 1.2.0 changed
mv "$t/staging/alpha/1.2.0" "$t/changed"
for file in Alpha-1.2.0.AppImage ufotest-alpha-1.2.0-1.x86_64.rpm ufotest-alpha_1.2.0_amd64.deb; do
  cp -pR "$t/published" "$t/staging/alpha/1.2.0"
  cp -p "$t/changed/$file" "$t/staging/alpha/1.2.0/"
  expect_error "$file is already published with different content" alpha 1.2.0
  rm -rf "$t/staging/alpha/1.2.0"
done
[[ $(immutable) == "$before" ]] || fail "replaced content reached the host"
ok "replaced content for a published installer, rpm or deb stops the run"

stage alpha 1.1.5
expect_error 'alpha 1.1.5 is older than 1.2.0' alpha 1.1.5
ok "an older version stops the run"

expect_error "app '../alpha' is not a valid app name" ../alpha 1.2.0
expect_error "version '1.3.0-rc.1' is not X.Y.Z" alpha 1.3.0-rc.1
sed 's/\[apt, dnf\]/[apt, dnf, aur]/' "$t/apps/beta.yml" >"$t/apps/delta.yml"
expect_error "channel 'aur' in apps/delta.yml is not supported yet" delta 1.0.0
ok "invalid inputs and an unsupported channel stop the run"

[[ $(tap_head) == "$seeded" ]] || fail "an app without the homebrew channel changed the tap"
ok "an app without the homebrew channel never touches the tap"

# stage_dmg VERSION: gamma's one file, a dmg.
stage_dmg() {
  mkdir -p "$t/staging/gamma/$1"
  echo "dmg $1" >"$t/staging/gamma/$1/Gamma-$1-arm64.dmg"
}
# expect_cask VERSION: the tap's last commit is for VERSION, with the checksum of the host's dmg.
expect_cask() {
  local sum
  sum=$(shasum -a 256 "$t/host/downloads/gamma/Gamma-$1-arm64.dmg" | cut -d' ' -f1)
  [[ $(tools 'git -C /t/tap.git log -1 --format=%s main') == "gamma $1" ]] || fail "no commit for gamma $1"
  [[ $(tools 'git -C /t/tap.git show main:Casks/gamma.rb') == "$(cat <<CASK
cask "gamma" do
  version "$1"
  sha256 "$sum"

  url "https://packages.ufosoft.app/downloads/gamma/Gamma-#{version}-arm64.dmg"
  name "Test gamma"
  desc "Test app"
  homepage "https://example.invalid/"

  depends_on arch: :arm64
  depends_on :macos

  app "Gamma.app"
end
CASK
)" ]] || fail "the cask for gamma $1: $(tools 'git -C /t/tap.git show main:Casks/gamma.rb')"
}

stage_dmg 1.0.0
run gamma 1.0.0
expect_cask 1.0.0
ok "a publish with the homebrew channel writes the cask"

stage_dmg 1.1.0
run gamma 1.1.0
expect_cask 1.1.0
ok "a newer version updates the cask"

before=$(tap_head)
run gamma 1.1.0
[[ $(tap_head) == "$before" ]] || fail "the rerun made a commit in the tap"
ok "a rerun makes no commit in the tap"

# bad_cask ERROR SED_SCRIPT: apps/gamma.yml changed by SED_SCRIPT, which check.sh refuses.
bad_cask() {
  sed "$2" "$t/apps/gamma.yml" >"$t/apps/bad.yml"
  expect_error "$1" bad 1.0.0
}
bad_cask 'has the homebrew channel but no homebrew block' '/^homebrew:/,$d'
bad_cask 'has a homebrew block but not the homebrew channel' 's/^channels: .*/channels: []/'
bad_cask "homebrew file 'Other-{version}.dmg' in apps/bad.yml is not listed" \
  's/^  file: .*/  file: Other-{version}.dmg/'
bad_cask "x' in apps/bad.yml is not listed in files" \
  's/^  file: .*/  file: "Gamma-{version}-arm64.dmg\\nx"/'
bad_cask "homebrew file 'Gamma-{version}-arm64.zip' in apps/bad.yml must contain {version} and end" \
  's/arm64\.dmg/arm64.zip/'
bad_cask "homebrew app '../Gamma.app' in apps/bad.yml is not a plain name" 's|^  app: .*|  app: ../Gamma.app|'
bad_cask "homebrew app 'Gamma' in apps/bad.yml is not a plain name" 's/^  app: .*/  app: Gamma/'
bad_cask "homebrew arch 'x86_64' in apps/bad.yml is not arm64 or intel" 's/^  arch: .*/  arch: x86_64/'
bad_cask "name 'Test \"gamma' in apps/bad.yml may hold only" 's/^name: .*/name: Test "gamma/'
bad_cask "homebrew app 'G#{1}.app' in apps/bad.yml is not a plain name" "s/^  app: .*/  app: 'G#{1}.app'/"
bad_cask "description 'Test #{1}' in apps/bad.yml must start" "s/^description: .*/description: 'Test #{1}'/"
ok "a homebrew block that is missing, unneeded or holds a bad value stops the run"

stage alpha 1.3.0
PUBLIC_KEY=/t/other.asc expect_error 'the signing key is not the one in other.asc' alpha 1.3.0
ok "a signing key other than the published one stops the run"
