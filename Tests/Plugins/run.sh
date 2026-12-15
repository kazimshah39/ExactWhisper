#!/bin/sh
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/exactwhisper-plugin-tests.XXXXXXXX")
fixture_pid=''
cleanup() {
    if [ -n "$fixture_pid" ]; then
        kill "$fixture_pid" 2>/dev/null || :
        wait "$fixture_pid" 2>/dev/null || :
    fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

xcrun swiftc -swift-version 6 -warnings-as-errors -o "$work/checks" \
    "$root"/ExactWhisper/Plugins/CompatibleAPI.swift "$root"/ExactWhisper/Plugins/PluginManifest.swift \
    "$root"/ExactWhisper/Plugins/PluginSpeech.swift "$root"/ExactWhisper/Plugins/SpeechRouteSupport.swift \
    "$root"/ExactWhisper/Plugins/ExperimentalCodexPlugin.swift "$root"/ExactWhisper/Plugins/CodexSignIn.swift \
    "$root"/ExactWhisper/Plugins/OfficialPlugin.swift "$root"/ExactWhisper/Plugins/DeepgramSpeech.swift \
    "$root"/ExactWhisper/Plugins/OfficialModelStorage.swift "$root"/ExactWhisper/Plugins/PluginCatalog.swift \
    "$root"/ExactWhisper/Speech/ModelStatus.swift "$root"/ExactWhisper/Core/Contracts.swift \
    "$root"/ExactWhisper/Dictionary/DictionaryDocument.swift "$root"/ExactWhisper/Dictionary/DictionaryLibrary.swift \
    "$root"/ExactWhisper/Dictionary/DictionaryPhrase.swift "$root"/ExactWhisper/Dictionary/DictionaryReplacement.swift \
    "$root"/ExactWhisper/Dictionary/FluidDictionary.swift "$root"/Tests/Plugins/*.swift
/usr/bin/python3 -I "$root/Examples/compatible-speech-fixture.py" >"$work/endpoint" &
fixture_pid=$!
count=0
until [ -s "$work/endpoint" ]; do
    kill -0 "$fixture_pid"
    count=$((count + 1))
    [ "$count" -lt 100 ] || exit 1
    sleep 0.05
done
IFS= read -r endpoint <"$work/endpoint"
EXACTWHISPER_TEST_SECRET=synthetic-only OPENAI_API_KEY=synthetic-only "$work/checks" "$root" "$endpoint"
/bin/bash "$root/PluginRegistry/plugins/deepgram/build.sh" "$work/deepgram"
