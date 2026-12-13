#!/bin/bash
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/exactwhisper-routing.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
xcrun swiftc -swift-version 6 -warnings-as-errors -o "$work/checks" \
    "$root"/ExactWhisper/Core/Contracts.swift "$root"/ExactWhisper/Plugins/PluginManifest.swift \
    "$root"/ExactWhisper/Plugins/SpeechRouteSupport.swift "$root"/ExactWhisper/Plugins/CompatibleAPI.swift \
    "$root"/ExactWhisper/Plugins/OfficialPlugin.swift "$root"/ExactWhisper/Plugins/ExperimentalCodexPlugin.swift "$root"/ExactWhisper/Plugins/DeepgramSpeech.swift \
    "$root"/ExactWhisper/Plugins/PluginCatalog.swift \
    "$root"/ExactWhisper/Dictionary/DictionaryDocument.swift "$root"/ExactWhisper/Dictionary/DictionaryLibrary.swift \
    "$root"/ExactWhisper/Dictionary/DictionaryPhrase.swift "$root"/ExactWhisper/Dictionary/DictionaryReplacement.swift \
    "$root"/ExactWhisper/Dictionary/FluidDictionary.swift "$root"/Tests/Routing/RemotePermissionChecks.swift
"$work/checks"
xcrun swiftc -swift-version 6 -warnings-as-errors -o "$work/migration" \
    "$root"/ExactWhisper/Core/{Contracts,Storage,ProfileMigration}.swift \
    "$root"/ExactWhisper/Plugins/{CompatibleAPI,DeepgramSpeech,ExperimentalCodexPlugin,OfficialPlugin,PluginCatalog,PluginManifest,SpeechRouteSupport}.swift \
    "$root"/ExactWhisper/Dictionary/{DictionaryDocument,DictionaryLibrary,DictionaryPhrase,DictionaryReplacement,FluidDictionary}.swift \
    "$root"/Tests/Routing/ProfileMigrationChecks.swift
"$work/migration"
