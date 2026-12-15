#!/bin/sh
# Standalone experimental #96 CLI launcher. Compiles on demand into build/drag-space.
set -eu
cd "$(dirname "$0")/.."

src="$PWD/scripts/drag-space.m"
bin="$PWD/build/drag-space"
cache="$PWD/build/drag-space-cache"

if [ ! -x "$bin" ] || [ "$src" -nt "$bin" ]; then
    mkdir -p "$PWD/build" "$cache"
    tmp="$bin.tmp.$$"
    trap 'rm -f "$tmp"' EXIT INT TERM
    xcrun clang -fobjc-arc -Wall -Wextra -Werror \
        -fmodules-cache-path="$cache" \
        -framework ApplicationServices -framework CoreGraphics -framework Foundation \
        -F/System/Library/PrivateFrameworks -framework SkyLight \
        "$src" -o "$tmp"
    mv "$tmp" "$bin"
    trap - EXIT INT TERM
fi

exec "$bin" "$@"
