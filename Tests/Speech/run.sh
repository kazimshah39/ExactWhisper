#!/bin/bash
set -euo pipefail
repo=$(cd -- "$(dirname -- "$0")/../.." && pwd)
qa="$repo/build/speech-qa"
mkdir -p "$qa"

build() {
    xcrun swiftc -O -swift-version 6 -strict-concurrency=complete \
        -o "$qa/speech-qa.next" "$repo/ExactWhisper/Core/Contracts.swift" \
        "$repo"/ExactWhisper/Dictionary/Dictionary{Document,Library,Phrase,Replacement}.swift "$repo"/ExactWhisper/Dictionary/FluidDictionary.swift \
        "$repo"/ExactWhisper/Plugins/*.swift "$repo"/ExactWhisper/Speech/*.swift \
        "$repo/Tests/Speech/Benchmark.swift" "$repo/Tests/Speech/WhisperSpeech.swift"
    mv -f "$qa/speech-qa.next" "$qa/speech-qa"
}

fixtures() (
    cd "$qa"
    say --file-format=WAVE --data-format=LEI16@16000 -v Samantha -r 166 -o en.wav \
        'Please move the meeting to tomorrow and update the calendar.'
    say --file-format=WAVE --data-format=LEI16@16000 -v Thomas -r 152 -o fr.wav \
        'Bonjour, veuillez déplacer la réunion à demain et mettre à jour le calendrier.'
    say --file-format=WAVE --data-format=LEI16@16000 -v Yelda -r 151 -o tr.wav \
        'Merhaba, toplantıyı yarına erteleyin ve takvime ekleyin.'
    say --file-format=WAVE --data-format=LEI16@16000 -v Samantha -r 156 -o mixed-en.wav 'The meeting is tomorrow.'
    say --file-format=WAVE --data-format=LEI16@16000 -v Yelda -r 145 -o mixed-tr.wav 'Toplantıyı takvime ekle.'
    ffmpeg -y -v error -i mixed-en.wav -i mixed-tr.wav \
        -filter_complex '[0:a][1:a]concat=n=2:v=0:a=1[a]' -map '[a]' -ac 1 -ar 16000 -c:a pcm_s16le mixed.wav
    ffmpeg -y -v error -f lavfi -i anullsrc=r=16000:cl=mono -t 3 -c:a pcm_s16le silence.wav
    python3 -c 'import wave; f=wave.open("empty.wav","wb"); f.setparams((1,2,16000,0,"NONE","not compressed")); f.close()'
    ffmpeg -y -v error -stream_loop 75 -i en.wav -c:a pcm_s16le long.wav
    printf 'not audio' > bad.wav
)

case "${1:-}" in
    build) build ;;
    file)
        shift
        work=$(mktemp -d "${TMPDIR:-/tmp}/exactwhisper-file-check.XXXXXXXX")
        trap 'rm -rf "$work"' EXIT
        xcrun swiftc -O -swift-version 6 -warnings-as-errors -o "$work/file-speech-checks" \
            "$repo/ExactWhisper/Core/Contracts.swift" \
            "$repo"/ExactWhisper/Dictionary/{DictionaryDocument,DictionaryLibrary,DictionaryPhrase,DictionaryReplacement,FluidDictionary}.swift \
            "$repo"/ExactWhisper/Plugins/{OfficialPlugin,DeepgramSpeech,ExperimentalCodexPlugin,CodexSignIn,PluginCatalog,PluginManifest,CompatibleAPI,SpeechRouteSupport,PluginSpeech}.swift \
            "$repo"/ExactWhisper/Speech/*.swift "$repo/Tests/Speech/FileSpeechChecks.swift"
        /usr/bin/sandbox-exec -p '(version 1) (allow default) (deny network*)' "$work/file-speech-checks" "$@" ;;
    fixtures) fixtures ;;
    status|prepare-apple)
        "$qa/speech-qa" "$1" "$qa" ;;
    prepare-apple-one)
        "$qa/speech-qa" "$1" "$qa" "$2" "$3" ;;
    check-status|check|offline)
        policy='(version 1) (allow default) (deny network*)'
        if /usr/bin/sandbox-exec -p "$policy" /usr/bin/curl -fsSI --max-time 4 https://developer.apple.com >/dev/null 2>&1; then
            printf 'The no-network QA profile did not block HTTPS.\n' >&2
            exit 1
        fi
        if [ "$1" != offline ]; then
            /usr/bin/sandbox-exec -p "$policy" "$qa/speech-qa" "$1" "$qa"
        else
            for model in speech dictation small; do
                for target in en/en-US fr/fr-FR tr/tr-TR mixed/auto mixed/en-US mixed/tr-TR; do
                    /usr/bin/sandbox-exec -p "$policy" "$qa/speech-qa" run "$qa" "$model" "$target"
                done
            done
        fi ;;
    *) printf 'Usage: bash %s {build|file AUDIO LANGUAGE [MODEL [PLUGIN MODEL_PATH]]|fixtures|status|prepare-apple|prepare-apple-one MODEL LOCALE|check-status|check|offline}\n' "$0" >&2; exit 2 ;;
esac
