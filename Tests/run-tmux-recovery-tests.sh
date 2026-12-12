#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/moshroom-recovery.XXXXXX")
trap 'rm -rf "$tmp"' EXIT HUP INT TERM
swiftc "$root/Moshroom/Commands/tmux/TmuxRecovery.swift" "$root/Tests/TmuxRecoveryTests.swift" -o "$tmp/recovery"
"$tmp/recovery"
