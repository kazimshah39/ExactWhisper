# Parakeet

A first-party Apple Silicon speech plugin. The executable uses the system Core ML runtime and [FluidAudio v0.17.5](https://github.com/FluidInference/FluidAudio/tree/0b1f46289fe27d95b5e66ad8be46e64f5ee02ae7). It transcribes locally and neither downloads models nor writes or retains audio or transcripts. No account, API key, remote fallback, or service process. See [notices](NOTICE.md) for the code, weights, and conversion licenses.

## Build and sign

From the repository root on an Apple Silicon Mac with macOS 26 and Xcode 26 (Swift 6.2 or newer):

```sh
plugin=PluginRegistry/plugins/parakeet
scratch="$PWD/build/ParakeetParity/swiftpm"
swift package --package-path "$plugin" --scratch-path "$scratch" resolve
swift build --package-path "$plugin" --scratch-path "$scratch" \
  --disable-automatic-resolution --configuration release --arch arm64 \
  --product exactwhisper-parakeet -Xlinker -dead_strip
binary="$scratch/arm64-apple-macosx/release/exactwhisper-parakeet"
/usr/bin/lipo -archs "$binary"
/usr/bin/otool -L "$binary"
python3 scripts/plugin_catalog.py validate
```

Both the manifest and lockfile pin FluidAudio to the reviewed commit. SwiftPM resolution may fetch the checksum-pinned upstream NeMo archive even though its trait is disabled. NeMo is not linked. SwiftPM also stages resources for unrelated FluidAudio features; Parakeet does not use them, and they must not be shipped. The catalog ships only the executable, not a SwiftPM build directory or model archive. For a local signed fixture:

```sh
python3 scripts/plugin_catalog.py package \
  PluginRegistry/community-v1/aa5b5f2d-069d-4517-b4e9-51379af85bf7.json \
  "$binary" 1.0.0 --identity '<ExactWhisper Developer ID Application identity>' \
  --out build/parakeet/qa-package --qa
```

The existing [maintainer release workflow](../../README.md#maintainer-release-not-performed-by-ci) covers hardened runtime signing, the 16 MiB limit, notarization, and catalog SHA-256. The QA fixture is not public release metadata. Keep the license and notices with any release; the packager does not upload them or publish the binary.

## Model files and invocation

Use an Apple Silicon Mac with at least 8 GB of RAM. The plugin supports only the six model IDs below, not custom imports, alternate Core ML exports, or vocabulary boosting.

| Model ID | Model | Languages | Pinned data | Download bytes |
| --- | --- | --- | --- | ---: |
| `parakeet-ultra` | Parakeet Ultra | 25 European | [18 files](parakeet-ultra-model-files.json) | 632,162,964 |
| `parakeet-tdt-0.6b-v3` | Parakeet TDT v3 | 25 European | [21 files](model-files.json), unchanged | 483,105,645 |
| `fluid-speech-pro` | Fluid Speech Pro by FluidVoice | 25 European | [21 files](fluid-speech-pro-model-files.json) | 652,304,885 |
| `fluid-speech-mini` | Fluid Speech Mini by FluidVoice | English | [21 files](fluid-speech-mini-model-files.json) | 252,710,832 |
| `parakeet-tdt-0.6b-v2` | Parakeet TDT v2 | English | [21 files](parakeet-v2-model-files.json) | 464,413,247 |
| `nemotron-3.5-asr-streaming-0.6b` | Nemotron 3.5 ASR Streaming | 28 | [18 files](nemotron-streaming-model-files.json) | 663,532,976 |

Each list pins direct Hugging Face URLs to a revision, byte count, and SHA-256. Download into separate model roots and preserve every relative `path`, including each `.mlmodelc` directory. Hugging Face may redirect large transfers to its storage CDN. No login or archive extraction is needed. Nemotron uses the full-vocabulary `multilingual/1120ms` export, installed at the model root; the URL has the variant prefix but the local path does not. The [notices](NOTICE.md) link each conversion and its original model.

Use the [v1 executable protocol](../../../Examples/README.md#speech-plugin-protocol-v1) with the exact model ID. The host supplies its verified model root as the absolute, non-secret `settings.modelPath`. The executable does not search the working directory, user caches, or the network for missing files and does not select a different model. It reads the host-owned PCM WAV in memory and emits one v1 JSON line on stdout, including empty text for digital silence or a short error code on failure. The host owns timing, cancellation, and WAV removal. Nemotron runs its streaming decoder over blocks of the completed WAV; neither mode exposes live audio or partial transcripts. With [the private live-take mode](../../README.md#official-plugins), Core ML loads while the user is recording, and only the finished WAV is sent for inference. The worker exits after the take; it does not keep the model warm.

Omit `language` (or use `auto`) for automatic recognition. v3 and Ultra use supported explicit languages as writing-script hints, not forced languages. Fluid Speech Pro recognizes its language itself; Mini and v2 only recognize English. For Nemotron, an explicit language uses the requested supported locale when available (such as `pt-PT`); otherwise it uses that language's default (such as `pt-BR` for `pt`). Automatic sets no locale. Unsupported explicit language/model pairs return `unsupported_language`. There is no dictionary or translation step in the executable.

- v3, Ultra, and Pro: `bg cs da de el en es et fi fr hr hu it lt lv mt nl pl pt ro ru sk sl sv uk`.
- Nemotron: `ar bg cs da de en es et fi fr hi hr hu it ja ko nl no pl pt ro ru sk sv tr uk vi zh`.

For direct QA, feed the signed executable a single LF-terminated JSON request, then close stdin:

```json
{"version":1,"audioPath":"/absolute/path/to/fixture.wav","model":"parakeet-tdt-0.6b-v3","settings":{"modelPath":"/absolute/path/to/verified/model-directory"}}
```

The plugin has no network-dependent transcription path. Verify with a synthetic WAV and an egress-denied process (for example, `/usr/bin/sandbox-exec -p '(version 1) (allow default) (deny network*)'` on the QA Mac). Measure a fresh process from launch to exit, including Core ML model loading; compare it against the host's 60-second deadline, not a warm inference-only benchmark.

### Offline verification

With the model files staged in separate folders and existing [speech QA fixtures](../../../Tests/Speech/README.md), run:

```sh
python3 PluginRegistry/plugins/parakeet/verify-offline.py "$binary" \
  build/ParakeetParity/models build/parakeet/parakeet-tdt-0.6b-v3-coreml build/speech-qa
```

The script checks pinned file sizes and hashes, real English transcription for each model, French for the European-language models, and Turkish in explicit and automatic modes for Nemotron. It checks one-line JSON, WAV integrity, silence, missing files, and unsupported languages. Its keyword checks are not accuracy scores. Use `--model <id>` to rerun one model.

### Multi-model QA

On an M4 Pro with macOS 26.7.3 and Xcode 26.5, the signed arm64 executable was 9,808,080 bytes (9.35 MiB), below the 16 MiB limit. All model files matched their pinned hashes, and all six models passed offline transcription against the same signed binary. First requests took 8.95–15.46 seconds; these were fresh processes, not a cold boot. Nemotron recognized Turkish both with an explicit locale and in Automatic, with one mistaken word on the synthetic clip. No accuracy benchmark, live audio flow, or notarization was performed by this check.

### Previous v3-only QA

- On an M4 Pro with macOS 26.7.3 and Xcode 26.5, a 2.77-second synthetic WAV returned `Local dictation works without an internet connection.` with networking denied. The first process using the staged model took 15.87 seconds; two subsequent fresh processes took 0.210 and 0.207 seconds with OS caches available. This was not a cold boot or an insertion-latency test.
- The signed QA executable was 9,788,560 bytes (9.34 MiB). It passed strict Developer ID signature verification, was arm64-only with a macOS 26.0 minimum, and linked only macOS system libraries. The WAV was unchanged. Silence, missing model files, unsupported language, invalid WAV and malformed requests gave one v1 JSON reply and no stderr.
- A separate harness using the actual host `PluginSpeech` launch/exchange code also got the correct result with networking denied. The desktop UI, public catalog installation, and notarization were not tested here.
