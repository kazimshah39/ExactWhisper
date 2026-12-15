#!/bin/bash
# Command-line checks only. Never launch the app or depend on the live desktop.
set -euo pipefail
cd "$(dirname "$0")/.."
case ${1:-checks} in
    checks)
        Tests/Dictionary/run.sh
        Tests/Plugins/run.sh
        Tests/Routing/run.sh
        bash "$0" diagnostics
        work=$(mktemp -d "${TMPDIR:-/tmp}/exactwhisper-insertion.XXXXXXXX")
        trap 'rm -rf "$work"' EXIT
        xcrun swiftc -swift-version 6 -warnings-as-errors -o "$work/insertion" \
            ExactWhisper/Core/AppDiagnostics.swift ExactWhisper/System/{ClipboardPaste,InsertionTarget}.swift Tests/System/InsertionPolicyChecks.swift
        "$work/insertion"
        xcrun swiftc -swift-version 6 -warnings-as-errors -o "$work/clipboard" \
            ExactWhisper/Core/AppDiagnostics.swift ExactWhisper/System/{ClipboardPaste,InsertionTarget}.swift Tests/System/ClipboardPasteChecks.swift
        "$work/clipboard"
        xcrun swiftc -swift-version 6 -warnings-as-errors -o "$work/release-tail" \
            ExactWhisper/System/Microphone.swift Tests/System/RecordingReleaseTailChecks.swift
        "$work/release-tail"
        xcrun swiftc -swift-version 6 -warnings-as-errors -o "$work/dictation-history" \
            ExactWhisper/Core/{AppDiagnostics,DictationHistory}.swift Tests/System/DictationHistoryChecks.swift
        "$work/dictation-history"
        ;;
    diagnostics)
        work=$(mktemp -d "${TMPDIR:-/tmp}/exactwhisper-diagnostics.XXXXXXXX")
        trap 'rm -rf "$work"' EXIT
        xcrun swiftc -swift-version 6 -warnings-as-errors -o "$work/diagnostics" \
            ExactWhisper/Core/AppDiagnostics.swift Tests/System/AppDiagnosticsChecks.swift
        "$work/diagnostics"
        ;;
    build)
        # Reuse the build cache, but do not leave a second launchable ExactWhisper.app.
        products=$(mktemp -d "${TMPDIR:-/tmp}/exactwhisper-build-check.XXXXXXXX")
        trap 'rm -rf "$products"' EXIT
        trap 'exit 1' HUP INT TERM
        xcodegen generate
        nice -n 10 xcodebuild -quiet -project ExactWhisper.xcodeproj -scheme ExactWhisper \
            -configuration Debug -destination 'platform=macOS,arch=arm64' \
            -derivedDataPath build/Headless -jobs 2 \
            CONFIGURATION_BUILD_DIR="$products" CODE_SIGNING_ALLOWED=NO build
        bash "$0" artwork "$products/ExactWhisper.app"
        ;;
    artwork)
        app=${2:?Usage: scripts/check-macos.sh artwork PATH_TO_APP}
        xcrun assetutil --info "$app/Contents/Resources/Assets.car" | /usr/bin/python3 -c '
import json
import sys

expected = {
    "AppleSpeechMark", "CoherePluginMark", "DeepgramPluginMark", "OpenAICompatibleMark",
}
assets = json.load(sys.stdin)
if any(row.get("Name") == "CodexDictationMark" for row in assets):
    sys.exit("Unexpected bundled Codex artwork; Codex Dictation uses a system symbol.")
vectors = {row.get("Name") for row in assets if row.get("AssetType") == "Vector"}
if missing := sorted(expected - vectors):
    sys.exit("Missing plugin artwork in app: " + ", ".join(missing))
print(f"Verified {len(expected)} bundled plugin marks and no bundled Codex mark.")'
        ;;
    *) echo 'Usage: scripts/check-macos.sh [checks|diagnostics|build|artwork PATH_TO_APP]' >&2; exit 2 ;;
esac
