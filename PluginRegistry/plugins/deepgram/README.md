# Deepgram for ExactWhisper

Transcribe completed dictation or a saved audio or video file with **Nova-3** or **Nova-2**. A Deepgram account, API key, and internet connection are required. The plugin has no model downloads.

## Set up

Once a signed release is listed in **Plugins → Discover**, install **Deepgram**, then add your key in **Plugins → Installed → Deepgram**. [Create a key in the Deepgram Console](https://console.deepgram.com/). ExactWhisper saves the key in your Mac’s Keychain; saving it does not contact Deepgram or approve audio uploads.

- In **Workflows**, choose **Deepgram · Nova-3** or **Deepgram · Nova-2** and choose a language. Use **Automatic / Multilingual** for Nova-3 to recognize supported languages in the same recording. Nova-2’s automatic mode recognizes English and Spanish; for another supported language, pick it explicitly. Use Nova-3 unless you need Nova-2.
- Review `https://api.deepgram.com/v1/listen` before saving a remote workflow. A backup uses the same destination but requires separate approval. **Transcribe File** asks for approval for each file, and **Recovery** uses the normal retry approval rules.
- Replace or remove the key in the same Installed screen. Removing it keeps your workflow settings but makes Deepgram unavailable until you add a key again. Uninstalling removes the key as well.

Only the completed WAV, model, and language selection go to Deepgram. No live audio, dictionary terms, or other app context are sent. Requests include `mip_opt_out=true` to exclude audio from [Deepgram’s model improvement program](https://developers.deepgram.com/docs/the-deepgram-model-improvement-partnership-program). This may affect [Deepgram pricing](https://deepgram.com/pricing). The plugin keeps no recordings or transcripts of its own. ExactWhisper applies its normal dictation History and failed-audio Recovery rules. The host limits network plugin calls to 60 seconds and WAVs to 24,000,000 bytes; a long file may need to be split.

## Build and test

On an Apple Silicon Mac with Xcode 26 or later:

```sh
work=$(mktemp -d)
bash PluginRegistry/plugins/deepgram/build.sh "$work/deepgram"
```

The build compiles a standalone arm64 worker and runs a synthetic WAV through an isolated loopback copy. It checks the raw WAV body, Token authentication, language selection, model-improvement opt-out, errors, and response limits. It does not use an account or send audio to Deepgram. The output is the production worker; it does not accept a loopback endpoint or contact any other destination. ExactWhisper only passes the API key to the unchanged, verified catalog executable for this plugin ID. A manual v1 manifest cannot grant that access.

To separately check real speech recognition with a Deepgram key, run `live-check.py` against that binary. It generates a short synthetic English recording locally, supplies the key through stdin, and checks the transcript without logging the key. The request is billable under your account’s terms.

```sh
# Supply DEEPGRAM_API_KEY in your environment first.
/usr/bin/python3 -I PluginRegistry/plugins/deepgram/live-check.py "$work/deepgram"
rm -rf "$work"
```

Release via the [registry maintainer command](../../README.md#maintainer-release) using UUID `e8b67f38-10e4-4e93-a26d-bde1d541c250`. Publish only after a host version with Deepgram key setup is available. This directory contains source only and is not itself a Discover listing.

## References

- [TypeWhisper Deepgram implementation at `8ab179c`](https://github.com/TypeWhisper/typewhisper-mac/blob/8ab179c028ab384359bddcdc24b31cc159e1a870/TypeWhisperPluginSDK/Plugins/DeepgramPlugin/DeepgramPlugin.swift) and its [model and request tests](https://github.com/TypeWhisper/typewhisper-mac/blob/8ab179c028ab384359bddcdc24b31cc159e1a870/TypeWhisperTests/PluginManifestValidationTests.swift#L2145) informed the model choices and multilingual default. No TypeWhisper code is included. This plugin uses the documented prerecorded API instead of live WebSockets, retains ExactWhisper’s fixed upload destination and consent, and does not send dictionary hints.
- [Deepgram prerecorded API](https://developers.deepgram.com/reference/speech-to-text/listen-pre-recorded) and [language tables](https://developers.deepgram.com/docs/models-languages-overview).
