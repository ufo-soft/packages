#!/usr/bin/env bash
# Usage: APP=<app> VERSION=<X.Y.Z> route.sh STAGED_DIR
# Prints "<file> <host key>" for each staged file. A deb's key is the pool path reprepro gives it,
# which publish.sh checks against reprepro's index.
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

for path in "$1"/*; do
  name=${path##*/}
  case $name in
    *.deb)
      actual=$(dpkg-deb -f "$path" Version)
      [[ $actual == "$VERSION" ]] || die "$name has version $actual, not $VERSION"
      package=$(dpkg-deb -f "$path" Package)
      source=$(dpkg-deb -f "$path" Source | cut -d' ' -f1)
      source=${source:-$package}
      prefix=${source:0:1}
      [[ $source == lib?* ]] && prefix=${source:0:4}
      echo "$name apt/pool/main/$prefix/$source/${package}_${VERSION}_$(dpkg-deb -f "$path" Architecture).deb"
      ;;
    *.rpm)
      actual=$(rpm -qp --qf '%{VERSION}' "$path")
      [[ $actual == "$VERSION" ]] || die "$name has version $actual, not $VERSION"
      echo "$name rpm/packages/$name"
      ;;
    *) echo "$name downloads/$APP/$name" ;;
  esac
done
