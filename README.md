<!-- The banner uses the official icon from the desktop app. -->
<p align="center">
  <img src="docs/assets/readme-banner.webp" width="720" alt="A sound wave turns into text through the ExactWhisper app icon.">
</p>

<h1 align="center">ExactWhisper</h1>

<p align="center">
  <strong>Shortcut-first dictation for Mac.</strong><br>
  Dictate on-device with Apple Speech, or switch engines with a different shortcut.
</p>

<p align="center">
  <strong><a href="https://github.com/kazimshah39/ExactWhisper/releases/download/v0.2.2/ExactWhisper-0.2.2-arm64.dmg">Download for Mac</a></strong> ·
  <a href="https://github.com/kazimshah39/ExactWhisper/releases/tag/v0.2.2">Release notes</a><br>
  Requires an Apple Silicon Mac with macOS 26 or later.
</p>

## Install ExactWhisper

Open the downloaded `.dmg`, drag **ExactWhisper** into **Applications**, then open it from there. The app is signed with Developer ID and notarized by Apple. No Xcode or Homebrew is needed.

### Try your first dictation

1. Open ExactWhisper and choose **Allow Microphone**. Paste at the cursor uses Accessibility and is optional. The default shortcut doesn’t need Input Monitoring.
2. In **Workflows**, follow the Apple Speech setup if prompted. macOS may need to download language files. You don’t need an account or a plugin.
3. Press **Option–Space**, say a short sentence, then press **Option–Space** again. Open **History** to see and copy what you said, even if paste at the cursor is off.

Auto-paste uses the cursor you’re at when you stop recording, including in Ghostty. If ExactWhisper detects that you moved after stopping, it skips the paste. Use **Paste Last Dictation** or copy from History.

Closing Settings hides the Dock icon without stopping dictation. Reopen ExactWhisper from Applications or Spotlight to see Settings. Use **Quit ExactWhisper** to stop it.

## Features

- **Shortcuts for different workflows.** Keep multiple shortcuts active, each with its own engine, model, language, and text options. Press once to start and again to stop, or use Hold to Talk.
- **On-device and online dictation.** Use built-in Apple Speech, add Parakeet or Cohere Transcribe (Local), or configure an online engine. An online workflow or backup needs your approval before it can send audio.
- **Paste without replacing your clipboard.** Auto-paste inserts text at the intended cursor when it’s safe. Otherwise, use **Paste Last Dictation** or explicitly copy the result.
- **Dictation history.** Open **History** to copy or delete earlier dictations. ExactWhisper keeps the last 20 on this Mac for up to 7 days, even after you quit. Use the gear on that page to choose 1, 7, or 30 days. New entries show which engine and model transcribed them. No audio or sync.
- **Transcribe saved files.** Open **Transcribe File** in the sidebar and drop in one audio or video file, including WhatsApp Opus. Choose an engine, then copy the result or save it as TXT. Apple Speech takes files up to 60 minutes; other engines take up to 12 minutes and may have lower limits. Online engines show where audio will be uploaded before you click **Transcribe**. Use **Clear** to remove the result without changing the selected file. Original files and dictation History stay untouched.
- **Personal dictionary.** Correct misheard words on your Mac after transcription. Import or export FluidVoice-compatible replacement files.
- **Recover failed recordings.** Recovery is always on and keeps up to 20 failed recordings for 24 hours by default. Use its gear to change limits, retention, and the default engine for manual retries. Automatic backup engines are set separately in Workflows.

## Build from source

Developers need Xcode 26 and XcodeGen in addition to the Mac requirements above. No model downloads or third-party Swift packages are needed to build.

```sh
bash scripts/check-macos.sh build
```

This checks that the app builds without leaving a launchable copy. Keep `/Applications/ExactWhisper.app` as the only daily copy. See the [macOS testing guide](docs/macos-testing.md) for isolated QA and the [release guide](docs/app-release.md) for making a signed installer.

## Speech plugins

**Plugins → Discover** lists Parakeet, Cohere Transcribe (Local), OpenAI Compatible, and [Codex Dictation](PluginRegistry/plugins/codex-dictation/), an experimental plugin that uses a file-backed Codex sign-in. Use **Installed** for setup and updates. For a local plugin, download a model from its setup page before choosing it in a workflow. [Deepgram](PluginRegistry/plugins/deepgram/) supports Nova-3 and Nova-2 with your Deepgram API key and requires ExactWhisper 0.2.2 or later. See the [speech connection examples](Examples/README.md) for manual setup and the [plugin guide](PluginRegistry/README.md) for contributions.

## Licensing

The project source is public. License terms for individual plugins and dependencies are documented with their source; the host has no open-source license.
