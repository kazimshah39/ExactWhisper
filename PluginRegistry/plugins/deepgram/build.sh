#!/bin/bash
# Build and test the production executable. The loopback variant stays in a temporary folder.
set -euo pipefail
[[ $# == 1 && ! -e "$1" && ! -L "$1" ]] || { echo 'Usage: bash build.sh /path/to/new/executable' >&2; exit 2; }
output=$1
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/exactwhisper-deepgram.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
sources=("$here/DeepgramPlugin.swift" "$here/DeepgramAPI.swift"
    "$root/ExactWhisper/Plugins/DeepgramSpeech.swift" "$root/ExactWhisper/Plugins/SpeechRouteSupport.swift")
flags=(-swift-version 6 -warnings-as-errors -O -target arm64-apple-macos26.0)
xcrun swiftc "${flags[@]}" -o "$work/production" "${sources[@]}"
xcrun swiftc "${flags[@]}" -D DEEPGRAM_LOOPBACK_TEST -o "$work/loopback" "${sources[@]}"
/usr/bin/python3 -I "$here/check.py" "$work/production" "$work/loopback"
mv -n "$work/production" "$output"
