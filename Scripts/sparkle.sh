#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
version=2.10.1
checksum=1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27
sdk="$PWD/.build/Sparkle-$version"
if [[ ! -f "$sdk/.$checksum" ]]; then
    mkdir -p .build
    archive="$sdk.tar.xz"
    if [[ ! -f "$archive" ]]; then
        tmp=$(mktemp "$archive.XXXXXX")
        trap 'rm -f "$tmp"' EXIT
        curl --fail --location --retry 3 --silent --show-error \
            "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz" -o "$tmp"
        echo "$checksum  $tmp" | shasum -a 256 -c - >&2
        mv "$tmp" "$archive"
    fi
    echo "$checksum  $archive" | shasum -a 256 -c - >&2
    mkdir -p "$sdk"
    tar -xf "$archive" -C "$sdk" ./Sparkle.framework ./LICENSE ./bin/sign_update
    touch "$sdk/.$checksum"
fi
printf '%s\n' "$sdk"
