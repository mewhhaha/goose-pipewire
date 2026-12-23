#!/usr/bin/env bash
# Builds Goose programs to build/<name>.
#
# goosew writes C and Clang compiles it. The faster wtime-aot path has no way
# yet to open a Unix socket, receive descriptors or map shared memory. Once it
# does, only src/pipewire/sys.goose and this script need to change.
set -euo pipefail
cd "$(dirname "$0")"
if [[ $(uname -sm) != "Linux x86_64" ]]; then
    echo "The pinned build tools require Linux x86-64" >&2
    exit 1
fi

opt=${GOOSE_OPT:--O2}
case "$opt" in -O0|-O2) ;; *) echo "GOOSE_OPT must be -O0 or -O2" >&2; exit 2 ;; esac
mkdir -p build/tools

# Downloads a pinned release archive once and unpacks it into build/tools.
unpack() {
    local url="$1" sha="$2" dir="build/tools/$2" stage
    if [[ ! -d "$dir" ]]; then
        stage=$(mktemp -d build/tools/stage.XXXXXXXX)
        curl -fsSL --retry 3 "$url" -o "$stage/archive"
        echo "$sha  $stage/archive" | sha256sum --check --status
        mkdir "$stage/out"
        tar -xzf "$stage/archive" -C "$stage/out"
        mv "$stage/out" "$dir"
        rm -rf -- "$stage"
    fi
    unpacked="$dir"
}

if [[ -n "${GOOSEW:-}" ]]; then
    goosew_bin="$GOOSEW"
else
    pkg=goose-to-wasm-v2026.6-20-linux-x64
    unpack "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-20/$pkg.tar.gz" \
        c354a565381baf6db98931e118c3edc817a9a3ba312c9a41d1fac07ed6f736c7
    goosew_bin="$unpacked/$pkg/bin/goosew"
fi

if [[ $# == 0 ]]; then set -- src/capture.goose; fi
for source in "$@"; do
    name=${source##*/}
    name=${name%.goose}
    "$goosew_bin" "$source" --target native "$opt" -o "build/$name.c"
    "${CC:-clang}" "$opt" -w "build/$name.c" -o "build/$name" -lm -ldl -lpthread -l:libatomic.so.1
done
