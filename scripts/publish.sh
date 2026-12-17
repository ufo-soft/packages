#!/usr/bin/env bash
# Usage: APP=<app> VERSION=<X.Y.Z> GNUPGHOME=<signing key> publish.sh WORK
# Reads WORK/staged (checked files), WORK/state (reprepro's db/ and versions/) and WORK/host (the
# host's rpm/repodata and its copies of this version's files). Writes WORK/site in the host's
# layout, the keys to upload under WORK/upload, and the packages to install under WORK/install.
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

work=$(cd "$1" && pwd)
repo=$(cd "$(dirname "$0")/.." && pwd)
public_key=${PUBLIC_KEY:-$repo/keys/ufosoft.asc}
url=https://packages.ufosoft.app
staged=$work/staged state=$work/state host=$work/host site=$work/site upload=$work/upload
rm -rf "$site" "$upload" "$work/install"
mkdir -p "$site" "$upload" "$work/install" "$state/versions"
touch "$upload/files" "$upload/indexes" "$upload/feeds" "$work/install/apt" "$work/install/dnf"

fingerprint=$(gpg --show-keys --with-colons "$public_key" | awk -F: '$1 == "fpr" { print $10; exit }')
secret=$(gpg --list-secret-keys --with-colons | awk -F: '$1 == "fpr" { print $10 }')
[[ $secret == "$fingerprint" ]] || die "the signing key is not the one in ${public_key##*/}"

newest=$(cat "$state/versions/$APP" 2>/dev/null || true)
if [[ -n $newest && $(printf '%s\n' "$newest" "$VERSION" | sort -V | tail -n1) != "$VERSION" ]]; then
  die "$APP $VERSION is older than $newest, which is already published"
fi
echo "$VERSION" >"$state/versions/$APP"

# Signing adds a signature header only, so these match between an rpm and its signed copy.
rpm_id() {
  local id
  id=$(rpm -qp --qf '%{SHA256HEADER} %{PAYLOADDIGEST}' "$1")
  [[ $id != *'(none)'* ]] || die "${1##*/} carries no header or payload digest"
  echo "$id"
}

routes=$("$repo/scripts/route.sh" "$staged")
debs=()
rpms=()
while read -r name key; do
  file=$staged/$name
  if [[ $name == latest*.yml ]]; then
    install -D -m 644 "$file" "$site/$key"
    echo "$key" >>"$upload/feeds"
    continue
  fi
  case $name in
    *.deb) debs+=("$name $key") ;;
    *.rpm) rpms+=("$site/$key") ;;
  esac
  if [[ -f $host/$key ]]; then
    if [[ $name == *.rpm ]]; then
      staged_id=$(rpm_id "$file")
      published_id=$(rpm_id "$host/$key")
      [[ $staged_id == "$published_id" ]] || die "$key is already published with different content"
    else
      cmp -s "$file" "$host/$key" || die "$key is already published with different content"
    fi
    # reprepro writes the deb itself below.
    [[ $name == *.deb ]] || install -D -m 644 "$host/$key" "$site/$key"
    continue
  fi
  [[ $name == *.deb ]] || install -D -m 644 "$file" "$site/$key"
  [[ $name != *.rpm ]] \
    || rpmsign --addsign --define "_gpg_name $fingerprint" --define "__gpg $(command -v gpg)" \
      "$site/$key" >/dev/null
  echo "$key" >>"$upload/files"
done <<<"$routes"

install -m 644 "$public_key" "$site/ufosoft.asc"
gpg --dearmor <"$public_key" >"$site/ufosoft.gpg"
printf '%s\n' ufosoft.asc ufosoft.gpg >>"$upload/indexes"

# The top-level index of each repository goes last, after the files it names.
indexes() {
  (cd "$site" && find "$@" -type f | sort) \
    | awk '/(Release|Release\.gpg|repomd\.xml|repomd\.xml\.asc)$/ { last = last $0 "\n"; next }
      { print } END { printf "%s", last }' >>"$upload/indexes"
}

if ((${#debs[@]})); then
  conf=$(mktemp -d)
  cat >"$conf/distributions" <<CONF
Origin: UFO Soft
Label: UFO Soft
Suite: stable
Codename: stable
Architectures: amd64 arm64
Components: main
Description: UFO Soft's apps
SignWith: $fingerprint
CONF
  # Earlier versions are not here. reprepro drops them from the index and logs them as not found.
  reprepro=(reprepro --silent -b "$conf" --confdir "$conf" --dbdir "$state/db" --outdir "$site/apt")
  for deb in "${debs[@]}"; do
    "${reprepro[@]}" --export=silent-never includedeb stable "$staged/${deb%% *}"
  done
  "${reprepro[@]}" export stable
  for deb in "${debs[@]}"; do
    name=${deb%% *} key=${deb#* }
    # On a rerun reprepro already has the deb and does not write it again.
    [[ -f $site/$key ]] || install -D -m 644 "$staged/$name" "$site/$key"
    grep -qxF "Filename: ${key#apt/}" "$site"/apt/dists/stable/main/binary-*/Packages \
      || die "reprepro did not index $name as $key"
    echo "$(dpkg-deb -f "$staged/$name" Package)=$VERSION" >>"$work/install/apt"
  done
  sort -u -o "$work/install/apt" "$work/install/apt"
  indexes apt/dists
fi

if ((${#rpms[@]})); then
  keyring=$(mktemp -d)
  rpmkeys --dbpath "$keyring" --import "$public_key"
  for rpm in "${rpms[@]}"; do
    rpmkeys --dbpath "$keyring" --checksig --define '_pkgverify_level all' "$rpm" >/dev/null \
      || die "${rpm##*/} is not signed with the key in ${public_key##*/}"
  done
  createrepo_c --quiet "$site/rpm"
  if [[ -f $host/rpm/repodata/repomd.xml ]]; then
    # Reads only the host's metadata, so other apps' rpms need not be here. nvr keeps the newest.
    merged=$(mktemp -d)
    mergerepo_c --omit-baseurl --method nvr --repo "file://$site/rpm" --repo "file://$host/rpm" \
      --outputdir "$merged" >/dev/null
    rm -rf "$site/rpm/repodata"
    mv "$merged/repodata" "$site/rpm/repodata"
  fi
  gpg --batch --yes --armor --local-user "$fingerprint" --detach-sign "$site/rpm/repodata/repomd.xml"
  cat >"$site/rpm/ufosoft.repo" <<REPO
[ufosoft]
name=UFO Soft
baseurl=$url/rpm
enabled=1
gpgcheck=1
repo_gpgcheck=1
gpgkey=$url/ufosoft.asc
REPO
  echo rpm/ufosoft.repo >>"$upload/indexes"
  indexes rpm/repodata
  for rpm in "${rpms[@]}"; do
    rpm -qp --qf '%{NAME}-%{VERSION}\n' "$rpm" >>"$work/install/dnf"
  done
  sort -u -o "$work/install/dnf" "$work/install/dnf"
fi
