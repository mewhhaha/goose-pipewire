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

if [[ -n "${GOOSEW:-}" ]]; then
    goosew_bin="$GOOSEW"
else
    pkg=goose-to-wasm-v2026.6-20-linux-x64
    unpack "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-20/$pkg.tar.gz" \
        c354a565381baf6db98931e118c3edc817a9a3ba312c9a41d1fac07ed6f736c7
    goosew_bin="$unpacked/$pkg/bin/goosew"
fi

if [[ -n "${WTIME_AOT:-}" ]]; then
    wtime_bin="$WTIME_AOT"
else
    unpack "https://github.com/mewhhaha/wtime/releases/download/v0.18.43/wtime-aot-v0.18.43-x86_64-unknown-linux-gnu.tar.gz" \
        f88f5f37256f60d567390ee7fde8b9b6e710b340927339b79a3afbccb4742983
    wtime_bin="$unpacked/wtime-aot"
fi
if [[ -n "${GOOSE_HOST:-}" ]]; then
    host="$GOOSE_HOST"
else
    # Three files of a repository whose archive is over a gigabyte.
    commit=e2ec932f8361922b9cb1ec0bc2335ffce6475270
    host="build/tools/host-$commit"
    if [[ ! -d "$host" ]]; then
        stage=$(mktemp -d build/tools/stage.XXXXXXXX)
        mkdir "$stage/x64"
        for file in x64.goose calls.goose x64/numbers.goose; do
            curl -fsSL --retry 3 "https://raw.githubusercontent.com/mewhhaha/goose-to-wasm/$commit/host/linux/$file" -o "$stage/$file"
        done
        (cd "$stage" && sha256sum --check --status) <<'SUMS'
e3097fd64c3338ee3e173f7ae4491b3b2be6789a090897a6cd1ee1e9cfecf926  x64.goose
74e64560d281476a019353e293bfbae88aa267751a21779a95496b9b823de638  calls.goose
7656c7d705d8643bc3cf46f1f5296b34eb9a18bb620da04661643d681c08b356  x64/numbers.goose
SUMS
        mv "$stage" "$host"
    fi
fi
"$goosew_bin" "$host/x64.goose" --library --target wasm-direct --wasm-memory64 --wasm-fixed-regions \
    --wasm-max-pages 32 --wasm-outline -O2 -o build/host-x64.wasm

if [[ $# == 0 ]]; then set -- src/capture.goose; fi
for source in "$@"; do
    name=${source##*/}
    name=${name%.goose}
    # A 4K frame is 32 MB, which the default budget of an array cannot hold.
    "$goosew_bin" "$source" --target wasm-direct --wasm-memory64 --wasm-max-pages 8192 "$opt" -o "build/$name.wasm"
    # Name the CPU level, or the result only runs on CPUs like the builder's.
    "$wtime_bin" "build/$name.wasm" --backend x64 --target-cpu x86-64-v3 --host build/host-x64.wasm -o "build/$name"
done
