#!/usr/bin/env bash
# Builds Goose programs to build/<name>.
#
# goosew compiles to Wasm and wtime-aot makes a standalone executable from it.
# The Linux host from goose-to-wasm supplies the system calls.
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

goosew_bin=${GOOSEW:-}
host=${GOOSE_HOST:-}
if [[ -z "$goosew_bin" || -z "$host" ]]; then
    pkg=goose-to-wasm-v2026.6-40-linux-x64
    unpack "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-40/$pkg.tar.gz" \
        a403f6e2a02e4fdeb5cc3b96187b6ff8bf26b0457ecd24e3dfb529a75a01b5d0
    goosew_bin=${goosew_bin:-$unpacked/$pkg/bin/goosew}
    host=${host:-$unpacked/$pkg/host/linux}
fi

if [[ -n "${WTIME_AOT:-}" ]]; then
    wtime_bin="$WTIME_AOT"
else
    unpack "https://github.com/mewhhaha/wtime/releases/download/v0.18.64/wtime-aot-v0.18.64-x86_64-unknown-linux-gnu.tar.gz" \
        f6e4558d54bc3c5685dcefefd57b246b3f464a2d158b866e3129b80c4e23aa08
    wtime_bin="$unpacked/wtime-aot"
fi
"$goosew_bin" "$host/x64.goose" --library --target wasm-direct --wasm-memory64 --wasm-fixed-regions \
    --wasm-max-pages 32 --wasm-outline -O2 -o build/host-x64.wasm

if [[ $# == 0 ]]; then set -- src/capture.goose; fi
for source in "$@"; do
    name=${source##*/}
    name=${name%.goose}
    # A 4K frame is 32 MB, which the default budget of an array cannot hold.
    "$goosew_bin" "$source" --target wasm-direct --wasm-memory64 --wasm-max-pages 65535 "$opt" -o "build/$name.wasm"
    # Name the CPU level, or the result only runs on CPUs like the builder's.
    "$wtime_bin" "build/$name.wasm" --backend x64 --target-cpu x86-64-v3 --host build/host-x64.wasm -o "build/$name"
done
