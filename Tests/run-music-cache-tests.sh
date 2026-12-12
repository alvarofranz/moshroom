#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/moshroom-audio.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
swiftc "$root/Moshroom/Moshify.swift" "$root/Tests/MusicCacheTests.swift" -o "$tmp/music-cache"
"$tmp/music-cache"
