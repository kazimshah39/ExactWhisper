# Speech examples

## Install the fixed-reply sample

1. Keep [fixed-reply.sh](fixed-reply.sh) somewhere you control. Make it executable with `chmod +x /absolute/path/to/fixed-reply.sh`.
2. Copy [fixed-reply.manifest.json](fixed-reply.manifest.json) and replace its `executable` placeholder with the script’s actual absolute path. Leave `destination` set to `null`.
3. In ExactWhisper, open **Settings → Plugins**, choose **Install from File…** and select the copied manifest. Review the name, executable, and audio destination before installing. Assign **Fixed Reply Sample · fixed-reply** to a shortcut and use it in TextEdit. Expect `ExactWhisper sample plugin is working.` regardless of what you say.

This checks routing, not speech recognition. The script consumes one request but never reads the WAV or uses the network. There is no automatic download or update. Moving the executable breaks that connection until you install it with the correct path again.

## Speech plugin protocol v1

A manifest is a UTF-8 JSON object (up to 32 KiB) with these exact fields:

| Field | Meaning |
| --- | --- |
| `version` | `1` |
| `id` | A stable UUID string. The host canonicalizes case and uses it to reject duplicate installations. |
| `name` | Display label, 1–200 UTF-8 bytes. |
| `executable` | Absolute path to an installed executable regular file; no `~`, relative paths, final symlinks, or set-ID files. No arguments. Scripts need an absolute interpreter in the shebang. |
| `destination` | Explicit `null` for on-device only, or the full URL where the plugin sends audio. URLs use the HTTPS and loopback restrictions below. |
| `models` | An array of 1–32 unique model names, each 1–200 UTF-8 bytes. |

Import only reads and checks the manifest and executable; it does not run the plugin. At transcription, the host starts it directly with working directory `/`, just `LANG=en_US.UTF-8` in its environment, and no inherited app file descriptors. **This is not a sandbox.** A trusted plugin runs as you and can read your files or use the network. Its destination is a declaration, not a firewall. Do not install untrusted code, move approved executables to shared writable locations, or let them change without reviewing the new version. Plugins must not start background services or detach from their process group.

The host writes one UTF-8 JSON line to stdin, ending in LF, then closes stdin. Example:

```json
{"version":1,"audioPath":"/private/var/folders/.../working-take.wav","model":"my-model","language":"tr-TR","settings":{"punctuation":"manual"}}
```

`language` is omitted for automatic detection. `settings` is an object of non-secret string options saved for this connection; it is `{}` when none are set. Use at most 16 entries. Keys are 1–64 ASCII letters, digits, dots, hyphens, or underscores; values are up to 512 UTF-8 bytes without control characters. The encoded settings object is limited to 4 KiB. Do not put keys, passwords, or another audio destination in these settings; the sole audio destination must match the manifest.

`audioPath` points to a temporary WAV owned by the host. Read it during this invocation only; do not modify it, persist a copy, or delete it. No transcript history, clipboard, insertion target, dictionary, or host credentials are passed. If a plugin needs its own credentials it must get them out of band; for a compatible service, use the OpenAI Compatible plugin instead.

Return exactly one UTF-8 JSON line on stdout, ending in LF, then exit successfully:

```json
{"version":1,"text":"This is the transcript."}
```

Return `{"version":1,"text":""}` for valid silence, or `{"version":1,"error":"transcription_failed"}` for failure. A nonzero exit also fails. The host never displays error strings or stderr from the plugin. Extra stdout lines or fields are invalid. No progress events or streaming. Limits: WAV 24,000,000 bytes, request 8 KiB, stdout 1,000,000 bytes, stderr 64 KiB, and 60 seconds per launch. The host closes the pipes and terminates the plugin’s process group on completion, failure, timeout, or cancellation. The host is responsible for working-WAV cleanup and any Recovery retention.

## Optional OpenAI-compatible API connection

Install **OpenAI Compatible** from the project catalog, then open **Plugins → Installed** and choose **Add Connection…** under that plugin. Enter a name, full POST URL (for example `https://api.openai.com/v1/audio/transcriptions`), and one or more speech model IDs. An optional API key stays in Keychain; only that connection’s key is passed to the verified official executable. Choose a model in Workflows and approve its actual audio destination, separately for a backup. Older custom connections keep working until you explicitly move them.

- The route requires HTTPS except for loopback. Literal `127.0.0.0/8` and IPv6 loopback are accepted over HTTP. HTTP `localhost` is sent to `127.0.0.1`. Redirects, embedded credentials, URL queries, and fragments are not supported. Use a service that accepts the key as an optional `Authorization: Bearer` header, not a query parameter.
- ExactWhisper sends multipart `file` (`dictation.wav`, `audio/wav`), `model`, `response_format=json`, and the base language code when set (for example `tr` for `tr-TR`). Automatic detection omits `language`. There are no dictionary hints or other context. TLS validation stays enabled; the request does not use cookies or shared credential storage.
- A successful response must contain a JSON string `text`. An empty string means valid silence. Other status codes are reported without the response body. Limits: WAV 24,000,000 bytes, response 1,000,000 bytes, 15 seconds of network inactivity, and 60 seconds per request. Check the service’s docs for any additional model, size, or retention rules.

To try the route without a subscription or a real key, start the [loopback fixture](compatible-speech-fixture.py) on this Mac:

```sh
/usr/bin/python3 -I Examples/compatible-speech-fixture.py
```

It prints an address such as `http://127.0.0.1:54321`. Use that address plus `/v1/audio/transcriptions` as the URL, with model `fixture-model` and no key. The fixture only accepts requests on IPv4 loopback, validates the multipart shape, never stores recordings, and returns `Compatible fixture is working.`. Use a synthetic recording for checks. Stop it with Ctrl-C when finished.

Run `Tests/Plugins/run.sh` from the repository root for the standalone Swift 6 macOS checks. They use an initialized mono PCM WAV and start an isolated loopback fixture with a synthetic key. They do not need app permissions, access a live service, or change installed app data.

See the [OpenAI transcription API](https://developers.openai.com/api/reference/resources/audio/subresources/transcriptions/methods/create) and [Apple’s redirect delegate](https://developer.apple.com/documentation/foundation/urlsessiontaskdelegate/urlsession(_:task:willperformhttpredirection:newrequest:completionhandler:)).
