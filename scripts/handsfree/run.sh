#!/bin/zsh
set -eu
cd "${0:A:h}"
out=$(mktemp -d)
trap 'rm -f "$out/probe"; rmdir "$out"' EXIT
xcrun clang -fobjc-arc -Wall -Werror -framework Foundation -framework IOBluetooth \
    -framework CoreBluetooth -framework CoreAudio probe.m -o "$out/probe"
"$out/probe" "$@"
