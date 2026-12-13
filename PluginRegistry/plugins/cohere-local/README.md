# Cohere Transcribe (Local)

ExactWhisper's first-party offline speech plugin, ID `61d6bab4-98bc-406a-b0fe-698df6d58419`. Apple Silicon and macOS 26+. Each model works independently. Nano is the recommended starting point with its smaller download. Existing Nano and Transcribe 2 Q5_K IDs and downloads are unchanged.

| Model | Exact request ID | Download | Language selection |
| --- | --- | ---: | --- |
| Transcribe 2 Nano (Q8_0) | `cohere-transcribe-2-nano-q8_0` | 504 MB | Auto or explicit |
| Transcribe 2 (Q5_K) | `cohere-transcribe-2-q5_k` | 1.52 GB | Auto or explicit |
| Transcribe 2 (Q8_0) | `cohere-transcribe-2-q8_0` | 2.31 GB | Auto or explicit |
| Transcribe 03-2026 (Q4_K) | `cohere-transcribe-03-2026-q4_k` | 1.51 GB | Explicit only |
| Transcribe 03-2026 (Q5_0) | `cohere-transcribe-03-2026-q5_0` | 1.74 GB | Explicit only |
| Transcribe 03-2026 (Q6_K) | `cohere-transcribe-03-2026-q6_k` | 1.98 GB | Explicit only |
| Transcribe 03-2026 (Q8_0) | `cohere-transcribe-03-2026-q8_0` | 2.42 GB | Explicit only |

The catalog executable supports one [v1 request](../../../Examples/README.md#speech-plugin-protocol-v1), or [the private live-take mode](../../README.md#official-plugins) where it loads while the user is recording. Both modes transcribe only the finished WAV and exit after one take. It does not start a server or download anything. No credentials, audio upload, transcript history, or extra process to keep running. All models use 16 kHz mono signed 16-bit PCM WAV (up to 24,000,000 bytes including the header), leave input untouched, and return text without timestamps. Transcribe 2 requests verbatim output; 03-2026 uses the legacy model's native text output, not a Transcribe 2 mode. Omit `language` or use `auto` only with Transcribe 2 or Transcribe 2 Nano. Choose an explicit language for 03-2026; that family cannot detect it. Locale tags such as `en-US` are passed as their base language. All seven support Arabic, German, Greek, English, Spanish, French, Italian, Japanese, Korean, Dutch, Polish, Portuguese, Vietnamese, and Chinese. An unsupported language (including Turkish) returns `transcription_failed`, not a substitute language. With a valid model file and request, all-zero PCM returns an empty transcript. In v1 it avoids loading the model.

## Build from source

From the ExactWhisper repo root, with Xcode and CMake 3.19 or later installed:

```sh
mkdir -p build/cohere-local
git clone --depth 1 --branch v0.8.57 https://github.com/CrispStrobe/CrispASR.git build/cohere-local/CrispASR
git -C build/cohere-local/CrispASR submodule update --init --depth 1 -- ggml
cmake -S PluginRegistry/plugins/cohere-local -B build/cohere-local/objects \
  -DCMAKE_BUILD_TYPE=Release -DCRISPASR_SOURCE="$PWD/build/cohere-local/CrispASR"
cmake --build build/cohere-local/objects --target cohere-local --parallel
```

CMake checks [CrispASR v0.8.57](https://github.com/CrispStrobe/CrispASR/tree/328e046a018610c4ac0354b1cc0d6fe2a9694f8e) and its [ggml submodule](https://github.com/CrispStrobe/ggml/tree/1c9bc9943061adb75142f0b1385f779c76379539) against exact commits and checks for local changes at configure time. It compiles only the legacy `cohere` and newer `cohere_v2` recognition backends and their required helpers from CrispASR. ggml and its Metal backend are static; ggml embeds shader source that is compiled at runtime through Apple's Metal framework. No downloaded runtime helpers, external shader files, third-party dylibs, backend modules, or other CrispASR engines. The ggml pipeline archive and optional debugger subprocess are disabled. The upstream backend may use the CPU for work Metal cannot perform. The 03-2026 models run entirely on the CPU if the default GPU lacks the reduction operations needed for their Metal graph (including on some virtual Macs). It still uses the selected model and stays offline; CPU transcription may take longer. Only the resulting `cohere-local` executable is passed to the [catalog signing tool](../../README.md#maintainer-release-not-performed-by-ci); the model is a separate download. Nothing here publishes a release.

## Model allowlist and notices

Use the pinned file lists as-is. The Hugging Face tree APIs report each exact size and LFS object SHA-256; the pinned download URLs also give those values in `x-linked-size` and `x-linked-etag`. Follow the HTTPS delivery redirects; do not save or allowlist their expiring CDN URLs.

- **Nano Q8_0:** [cohere-model-files.json](cohere-model-files.json) and [pinned tree](https://huggingface.co/api/models/cstr/cohere-transcribe-2.0-nano-GGUF/tree/3288e3c84a0c6deb017035da4ff25406c2874f4e). 504,498,240 bytes; SHA-256 `190d17c4cc5eb57cea55d4b8dae41ec1c033c6f7e8a7bd1efcd526d0cc4e9037`.
- **Transcribe 2:** [Q5_K file list](cohere-transcribe-2-model-files.json), [Q8_0 file list](cohere-transcribe-2-q8_0-model-files.json), and [pinned tree](https://huggingface.co/api/models/cstr/cohere-transcribe-2.0-GGUF/tree/2965d8452a2b9f951439f66bc287ec469a4118af).
- **Transcribe 03-2026:** [Q4_K](cohere-transcribe-03-2026-q4_k-model-files.json), [Q5_0](cohere-transcribe-03-2026-q5_0-model-files.json), [Q6_K](cohere-transcribe-03-2026-q6_k-model-files.json), [Q8_0](cohere-transcribe-03-2026-q8_0-model-files.json), and [pinned tree](https://huggingface.co/api/models/cstr/cohere-transcribe-03-2026-GGUF/tree/2242638d5dfecc6f1dbe6c3a8713b97deb2e150f). The host saves each upstream `cohere-transcribe-q….gguf` as `<model-id>.gguf` without changing its bytes.

The Nano model keeps its original pinned revision and GGUF bytes. This plugin only runs local models.

The build binds each exact model ID to its backend and the byte count in its own file list. The request must supply an ID in `model`, never a path or filename. The host verifies size and SHA-256 and passes the verified file's absolute path in `settings.modelPath`. The plugin checks that the path opens a regular file with the selected model's exact size and GGUF magic, not the hash on every take. Unknown IDs and swapped supported-model files are rejected; the plugin never guesses another model. This relies on host-managed storage: do not pass unverified files to the executable.

- **Models:** Cohere Labs' [Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano/blob/5c711e69110b7a9759876fe2e1ad4d831ab7bdc8/README.md), [Transcribe 2](https://huggingface.co/CohereLabs/cohere-transcribe-2.0/blob/48365bd792a8542f8a833ee468c261106a9dc80d/README.md), and [03-2026](https://huggingface.co/CohereLabs/cohere-transcribe-03-2026/blob/938b61f33a7b00ff2d9b486a46a0f39a7d4e9f14/README.md) checkpoints and `cstr`'s pinned [Nano](https://huggingface.co/cstr/cohere-transcribe-2.0-nano-GGUF/blob/3288e3c84a0c6deb017035da4ff25406c2874f4e/README.md), [Transcribe 2](https://huggingface.co/cstr/cohere-transcribe-2.0-GGUF/blob/2965d8452a2b9f951439f66bc287ec469a4118af/README.md), and [03-2026](https://huggingface.co/cstr/cohere-transcribe-03-2026-GGUF/blob/2242638d5dfecc6f1dbe6c3a8713b97deb2e150f/README.md) GGUF conversions are [Apache 2.0](https://www.apache.org/licenses/LICENSE-2.0). Weights are downloaded separately from the converter's repositories, not distributed in the binary. Credit Cohere Labs for the checkpoints and `cstr` for the GGUFs; retain the source links and license.
- **Code:** [Plugin license](LICENSE), [CrispASR MIT license](https://github.com/CrispStrobe/CrispASR/blob/328e046a018610c4ac0354b1cc0d6fe2a9694f8e/LICENSE), [CrispASR third-party notices](https://github.com/CrispStrobe/CrispASR/blob/328e046a018610c4ac0354b1cc0d6fe2a9694f8e/THIRD_PARTY_NOTICES.txt), and [ggml MIT license](https://github.com/CrispStrobe/ggml/blob/1c9bc9943061adb75142f0b1385f779c76379539/LICENSE). These code notices are embedded in the executable; upstream notices also list components not compiled into this plugin.

## Test the protocol

Set `audio` to the absolute path to a real 16 kHz mono PCM WAV. Set `model_id` to an exact ID from the table, `model_path` to the absolute path to the matching, verified GGUF, and `language` to the language spoken in the WAV (or `auto` for the Transcribe 2 family):

```sh
plugin="$PWD/build/cohere-local/objects/cohere-local"
model_id=cohere-transcribe-2-nano-q8_0
model_path="$PWD/build/cohere-local/$model_id.gguf"
language=en
jq -nc --arg audio "$audio" --arg model "$model_id" --arg path "$model_path" --arg language "$language" \
  '{version:1,audioPath:$audio,model:$model,language:$language,settings:{modelPath:$path}}' |
  (cd / && /usr/bin/time -p /usr/bin/env -i LANG=en_US.UTF-8 \
    /usr/bin/sandbox-exec -p '(version 1) (allow default) (deny network*) (deny process-fork)' "$plugin")
```

The process returns one JSON line on stdout; diagnostics and wall time go to stderr. Time the first process launch separately from repeats: every invocation loads the model, but later invocations may benefit from macOS file and Metal caches. This measures the plugin, not microphone capture, app insertion, or route switching. It also excludes the one-time download and host verification.

### Seven-model source build verification

The Release build is a single arm64 macOS 26+ executable, 7,599,584 bytes (below the 16 MiB cap), with only macOS libraries and no `LC_RPATH`. All seven pin records matched their Hugging Face tree and model-card metadata. With network and process forks denied, all seven IDs passed the file-size, language, and digital-silence checks. The unchanged Nano Q8_0 and Transcribe 2 Q5_K weights passed SHA-256 verification and real English and French transcription using Metal, including automatic language detection. These checks do not establish speech quality or memory use for the five added variants. See the local logs in `build/CohereParity/`. The build was not Developer ID signed, notarized, published, or installed.

### Previous two-model release verification

The following results are for the earlier two-model artifact, not the seven-model build. Source registry validation passed. The QA artifact under `build/cohere-local/signed-qa-dual/` is one thin arm64 Mach-O executable (macOS 26.0+), **7,410,304 bytes** (7.07 MiB; cap 16 MiB). It passed `codesign --verify --strict` with Developer ID and hardened runtime. `otool` shows only system libraries, no `LC_RPATH`, and embedded shaders and notices. Nothing was notarized, published, or installed in the daily app.

QA ran on an M4 Pro with macOS 26.7.3 and Xcode 26.5. Both model files matched the exact pinned size and SHA-256 before testing. The signed executable ran from `/` with only `LANG=en_US.UTF-8`, and the test sandbox denied network and process forks. Both models matched the published verbatim transcript for the 10.02 s [English WAV](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano/blob/5c711e69110b7a9759876fe2e1ad4d831ab7bdc8/tests/audio/en_us-1671__row_000110.wav) and produced French text for the 23.70 s [French WAV](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano/blob/5c711e69110b7a9759876fe2e1ad4d831ab7bdc8/tests/audio/fr_fr-1735__row_000425.wav), with some proper names misheard. Fixture hashes did not change. The logs confirmed the Metal GPU (`MTL0`).

| Model | English first process | English repeat | English auto | French explicit | French auto |
| --- | ---: | ---: | ---: | ---: | ---: |
| Nano Q8_0 | 5.66 s | 0.23 s | 0.23 s | 0.38 s | 0.38 s |
| Transcribe 2 Q5_K | 1.12 s | 0.65 s | 0.54 s | 0.94 s | 1.02 s |

Wall times include process launch, model loading, and inference. Model verification had just read each file. Q5_K ran after Nano and could benefit from warm Metal caches, so compare repeats rather than using the first-launch values to rank the models. These are not cold-reboot or disk-cache-eviction measurements, and they do not cover older hardware or longer recordings.

For both models, exact silence produced empty text without starting the backend. Truncated WAV, unsupported language, swapped model files, unknown/missing/filename/path model IDs, missing/relative/symlink/wrong-size/wrong-magic model files, and malformed/oversize requests produced a single `transcription_failed` JSON line without starting the backend. QA logs are under `build/cohere-local/`.
