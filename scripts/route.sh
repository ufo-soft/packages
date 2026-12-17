#!/usr/bin/env bash
# Usage: APP=<app> VERSION=<X.Y.Z> route.sh STAGED_DIR
# Prints "<file> <host key>" for each staged file, which check.sh has passed. A deb's key is the
# pool path reprepro gives it, which publish.sh checks against reprepro's index.
set -euo pipefail

for path in "$1"/*; do
  name=${path##*/}
  case $name in
    *.deb)
      package=$(dpkg-deb -f "$path" Package)
      prefix=${package:0:1}
      [[ $package == lib?* ]] && prefix=${package:0:4}
      echo "$name apt/pool/main/$prefix/$package/${package}_${VERSION}_$(dpkg-deb -f "$path" Architecture).deb"
      ;;
    *.rpm) echo "$name rpm/packages/$name" ;;
    *) echo "$name downloads/$APP/$name" ;;
  esac
done
