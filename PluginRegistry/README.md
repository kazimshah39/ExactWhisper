# ExactWhisper community speech plugins

Submit source to the **main ExactWhisper repository**, not a binary or a separate marketplace repo. The `community-v1/` directory contains source-review metadata, not installable listings. Source-only entries are never installable in Discover. The fixed-reply developer example can be packaged for local QA only; it is excluded from public feed generation.

## Contributor quickstart

1. Start with [the native fixed reply sample](examples/fixed-reply/) and the [v1 executable protocol](../Examples/README.md). Use a stable UUID from `uuidgen` (lowercase). Build an Apple Silicon standalone executable that reads one JSON request and returns one JSON response. Keep all code and dependencies reviewable. Do not write or retain dictation audio or add background services. For community submissions, use an officially supported provider API if needed; document credentials separately and never put secrets in metadata.
2. Test [manual installation](../Examples/README.md#install-the-fixed-reply-sample) with a manifest and its local executable. Pick the engine in a QA workflow and check a short take. If it needs a remote connection, declare the exact audio destination and use the workflow approval; only the user can give it.
3. Open a PR with the source, `LICENSE`, a `README.md` with build steps and provider requirements, and one `PluginRegistry/community-v1/<uuid>.json`. [Copy the sample entry](community-v1/4a4f28f0-680c-4248-9238-a8a9aaad941d.json). Set `sourceDirectory` to your checked-in directory; only source review fields are accepted, never release URLs, checksums or binaries. Run `python3 scripts/plugin_catalog.py validate`. PR CI checks metadata against the base branch validator without running contributor code or accessing signing secrets.

Reviewers check source and dependencies, licensing, exact audio destination and retention, authorized provider access, credentials, and a reproducible build. Review consent, failure handling and the protocol limits. A merged PR is not a release.

## Plugin icons

The app supplies the icons. Community and manually installed plugins use the app’s default plug-in or network symbol unless the host has a dedicated mark for that plugin. Do not put icon files or icon URLs in the manifest or release package. If a plugin needs a custom mark, include its source and license in the PR and follow the [host icon checklist](../DESIGN.md#adding-a-plugin-icon). Publishing a plugin alone does not change its icon.

## Maintainer release

A maintainer runs one command on the trusted Apple Silicon release Mac after review. It needs Xcode, Python 3, `gh` signed in with repo write access, the Developer ID Application identity, and a `notarytool` Keychain profile. It publishes to GitHub and Discover; it does not install anything or run on merge.

```sh
python3 -I scripts/plugin_catalog.py release <plugin-uuid> <version> \
  --revision <reviewed-full-commit-sha-on-public-main> \
  --identity '<Developer ID Application identity>' --notary-profile '<keychain profile>'
```

The command builds and runs the loopback tests for **OpenAI Compatible** and **Deepgram**. For a community plugin or any other plugin without a built-in recipe, build and test the standalone executable from the exact reviewed commit on public `main` in a separate environment without signing or GitHub credentials. Check `otool -L` for system-only libraries. Add `--binary /absolute/path/to/reviewed-executable` to the command above. The release Mac does not run contributor build scripts.

The command checks the binary, signs and notarizes it, and publishes a `plugin-<uuid>-v<version>` release in the main repo without marking it **Latest**. It checks the anonymously downloaded bytes and notarization before changing that plugin’s entry in Discover. The other listings stay in place. A rerun with the same version and commit can finish an interrupted release without replacing its asset. If bytes or metadata must change after publication, release a new version.

For updates, keep the same plugin UUID and increase the version. Discover offers the new version to users who haven’t installed it. Installed community plugins are not updated automatically; the in-app **Update Plugin** button is for eligible official plugins only.

`package --qa` still makes local fixtures only. `audit-release` checks a catalog against already downloaded files without installing anything. To withdraw a listing, remove it from the live catalog; installed copies are not silently uninstalled.

## Official plugins

[Parakeet](plugins/parakeet/), [Cohere Transcribe (Local)](plugins/cohere-local/), [OpenAI Compatible](plugins/openai-compatible/), and [Deepgram](plugins/deepgram/) use the same maintainer process. Deepgram requires ExactWhisper 0.2.2 or later. The publisher puts it in the catalog’s `hostPlugins` section so older apps keep their existing listings without offering an install they cannot configure.

Official plugin titles identify the engine family, not a downloaded model. The signed host reserves their IDs and supplies consistent titles; authors cannot claim Official status by editing metadata. The local plugins use reviewed model-data lists included in the signed app, one per model ID. Installing a plugin does not fetch a model. The signed executable must support every model ID in its catalog entry. Changing the pinned files or introducing a new official model ID needs a new host build. Publish a catalog entry with additional model IDs only after the corresponding signed, notarized executable is available. Do not ship helper executables, downloaded runtimes, archives or extra libraries.

Official local live dictation uses the private `--prepare-take` mode starting with Parakeet 1.2.0 and Cohere Transcribe (Local) 1.3.0. The signed host verifies the executable and model files first. It sends a bounded JSON line with `version: 2`, `model`, `modelPath` and optional `language`, but no audio path. The executable loads the model and replies `{"version":2,"ready":true}`. Only after the host finishes the WAV does it send `{"version":2,"audioPath":"/absolute/take.wav"}` and close stdin. The worker replies once with v2 `text` or `error` and exits. Each frame ends in LF. The host bounds loading and transcription separately and kills/reaps on cancellation. This mode is not available to manual or community plugins. File transcription, Recovery and fallback use the regular executable interface. Publish the paired local binaries at the specified versions before announcing preload support.

Deepgram’s catalog destination must be `https://api.deepgram.com/v1/listen`. Its Keychain key is sent over private stdin to the verified first-party executable only for an approved transcription. No setup action sends audio. Nova-3 and Nova-2 use the prerecorded API.

OpenAI Compatible’s `destination: null` is a registry placeholder: Discover displays **Configurable server**, not **On-device**. The host records the actual transcription endpoint and workflow approval at setup. The key and endpoint are passed only to the verified OpenAI Compatible executable. The private request extension used by these two official connectors does not change what manually installed or community plugins receive.

## Experimental plugin

[Codex Dictation](plugins/codex-dictation/) is a maintainer-published experiment in Discover, not an official OpenAI integration. It uses a file-backed Codex sign-in and an unsupported ChatGPT endpoint. It may stop working. Installation does not grant workflow upload permission. This listing does not change the supported-API requirement for community submissions.

## Public catalog

Discover reads [`full-models/catalog-v1.json`](https://raw.githubusercontent.com/kazimshah39/ExactWhisper/main/PluginRegistry/full-models/catalog-v1.json). It downloads signed executables from the [same repository’s GitHub Releases](https://github.com/kazimshah39/ExactWhisper/releases), and checks size, SHA-256, signing team, and binary identifier before installing. The older catalog is not updated by this command. Manual installation stays separate. App installers follow the [Mac app release guide](../docs/app-release.md).
