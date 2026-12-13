#!/bin/sh
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/exactwhisper-dictionary.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
xcrun swiftc -swift-version 6 -warnings-as-errors -o "$work/checks" \
    "$root"/ExactWhisper/Core/Contracts.swift "$root"/ExactWhisper/Plugins/PluginManifest.swift \
    "$root"/ExactWhisper/Plugins/SpeechRouteSupport.swift "$root"/ExactWhisper/Plugins/CompatibleAPI.swift \
    "$root"/ExactWhisper/Plugins/OfficialPlugin.swift "$root"/ExactWhisper/Plugins/ExperimentalCodexPlugin.swift "$root"/ExactWhisper/Plugins/DeepgramSpeech.swift \
    "$root"/ExactWhisper/Plugins/PluginCatalog.swift \
    "$root"/ExactWhisper/Dictionary/DictionaryDocument.swift "$root"/ExactWhisper/Dictionary/DictionaryLibrary.swift \
    "$root"/ExactWhisper/Dictionary/DictionaryPhrase.swift "$root"/ExactWhisper/Dictionary/DictionaryReplacement.swift \
    "$root"/ExactWhisper/Dictionary/FluidDictionary.swift "$root"/ExactWhisper/Dictionary/CorrectionCandidate.swift \
    "$root"/Tests/Dictionary/DictionaryChecks.swift
"$work/checks" "$@"
