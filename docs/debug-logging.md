# Debug logging

In a Debug build, open **Settings → General → Troubleshooting**. Public releases do not show these settings or write these logs, and do not remove files from earlier builds.

- **Standard** (default): records what the app did and why it stopped, including system error codes and timings. Leave this on to catch problems that only happen sometimes.
- **Include transcripts**: also records an excerpt (up to 4 KiB) of each new final dictation, file transcription, and Recovery retry. It does not read old History entries into the log.
- **Off**: stops accepting new entries immediately. Entries already queued can finish writing. Previous files are left in place, including any transcript excerpts already logged.
- **Open Log Folder**: opens the local folder in Finder. Quit the app first if you want to move or delete the files.

The daily folder is `~/Library/Application Support/com.kazim.exactwhisper/Logs/`. QA uses its own bundle ID and folder. ExactWhisper keeps one `ExactWhisper.jsonl` and up to four numbered archives, each at most 2 MiB. `.1` is the newest archive. No logs are sent to ExactWhisper or a transcription provider. Audio, raw keystrokes, clipboard contents, credentials, provider request/response bodies, document names, and paths are not written. Logs can include app bundle IDs, model IDs, languages, and random workflow and operation IDs. macOS's own Console logs are separate.

## Investigating a repeat incident

Note the approximate time and which shortcut or button you tried. Look for:

1. `shortcut/registration.updated`, `shortcut/monitoring.changed`, or `shortcut/tap.disabled`: permission, tap availability, Secure Input, or a timeout. `shortcut/action.received` shows that a configured action reached the app, not just that it was registered.
2. `dictation/recording.finishRequested` and `speech/route.*`: stop-time capture, route choice, duration, and outcome. `dictation/result.ready` means the app got text, even if paste failed.
3. `paste/target.rejected`, `paste/ax.queryFailed`, `paste/target.changed`, `paste/clipboard.rejected`, and `paste/post.rejected`: the specific check that failed. `paste/delivery.finished` reports whether an event was posted, not whether the destination inserted the text.
4. `indicator/shown`, `indicator/cancel.requested`, `indicator/message.timeout`, and `app/quit.*`: distinguish a working Cancel button, a dismissing error notice, and a normal app quit.

Each line is a JSON record with a UTC time, app run UUID, category, event and named details. Where available, an operation UUID ties the steps of one action together. Entries are written off the UI thread; if the writer falls behind it drops entries rather than blocking the app, and reports the dropped count in the next accepted entry. An unavailable log folder does not block app features; a writer failure is visible in macOS Console under `Diagnostics`, and the writer retries after a short delay.

## Implementation references

- [Apple unified logging](https://developer.apple.com/documentation/os/generating-log-messages-from-your-code) for the independent writer-failure message in Console.
- [IINA v1.5.2 logging settings](https://github.com/iina/iina/blob/v1.5.2/iina/SettingsPageAdvanced.swift#L120-L137) for the Finder action beside the logging preference.
- [AS_SwiftLogHandler 2.1.2 file writer and rotation](https://github.com/AustinSoftCom/AS_SwiftLogHandler/blob/2.1.2/Sources/AS_SwiftLogHandler/FileWriter.swift#L67-L131) for the single writer and bounded history pattern. ExactWhisper checks the size before appending and adds no dependency.

Run `bash scripts/check-macos.sh diagnostics` to check mode changes, transcript handling, rotation across restarts, and an unavailable log folder without launching the app.
