#!/usr/bin/env bash
# Builds the test source, which uses PipeWire's own library.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
read -ra flags < <(pkg-config --cflags --libs libpipewire-0.3)
"${CC:-clang}" -O2 -Wall tests/source.c -o build/source "${flags[@]}"
