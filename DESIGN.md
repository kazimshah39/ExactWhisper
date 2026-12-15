# ExactWhisper design

## App icon

Keep the supplied Icon Composer composition in `ExactWhisper/Resources/AppIcon.icon`. `Assets/sound-waves.svg` was drawn from scratch for ExactWhisper as five rounded rectangles on a square canvas. Keep the five-bar waveform, charcoal background, and layer effects.

## Plugin artwork

Use the same artwork in Discover, Installed, and the plugin detail header. Keep the plugin name beside the icon as the accessible label; the artwork is decorative. Bundle named plugin marks in `ExactWhisper/Resources/Brand.xcassets` and reference them by generated asset name. Don't rely on optional local artwork or download logos at runtime. Use system symbols for Parakeet and plugins without a dedicated mark.

- Apple Speech and OpenAI Compatible use a monochrome logo beside three separate waveform bars. Use black in light mode and white in dark mode on a neutral tile. OpenAI Compatible uses the supplied OpenAI SVG for recognition; it is not an OpenAI-only connection. See [OpenAI’s brand guidelines](https://openai.com/brand/).
- Cohere uses the color symbol from its [official press kit](https://cohere.com/newsroom). Deepgram uses its [official square lettermark](https://design.dx.deepgram.com/brand/foundations/logos) in light and dark variants.
- Codex Dictation uses the native `network` symbol. ExactWhisper does not bundle the TypeWhisper project’s Codex artwork.

### Adding a plugin icon

1. Use the native plug-in or network symbol unless the plugin needs a distinct mark. For a custom mark, use a square SVG, record its source and license here, and check that it reads clearly in the 32 pt row and 60 pt detail tile in light and dark modes. Do not include a wordmark or bake in a title.
2. Add the SVG and its imageset metadata to `ExactWhisper/Resources/Brand.xcassets` in the same commit. Preserve the vector representation, and select template rendering only for marks the app should tint. Do not put required artwork in `build/`, a plugin download, or a remote URL.
3. Map the plugin's stable identity to the generated image asset in `PluginArtwork`, not by its display name. Reuse that mapping in Discover, Installed, and the detail header. Add the new asset name to the `artwork` check in `scripts/check-macos.sh` and run `bash scripts/check-macos.sh build`. The check verifies the compiled app, not just the source files. A new or changed custom mark ships with a host app update.

## Transcription wording

- Keep **engine** internal. Don’t use it in visible labels, help text, error messages, or spoken accessibility labels.
- Use **Transcribe with** in Workflows and Transcribe File, **Retry with** in Recovery, and **Transcribed with** in History.
- Show the service or saved connection alongside the model or variant: **Apple Speech · Standard** or **Demo Speech Server · whisper-1**. Use **Model** for variants, downloads, and IDs; use **Connection** for a saved server and its credentials.
- Show the exact destination before asking to send audio. A model name alone doesn’t tell people where their audio goes.

## Page feedback

Use the shared `SettingsHeading` for Settings pages and detail screens. Put the title on the left and **one message on its right**, in the same header. Leave that slot empty when there’s nothing to say. Wrap longer messages in that slot instead of adding a banner or taking space from the primary action.

| Meaning | Symbol | Accent |
| --- | --- | --- |
| Success | Checkmark in a circle | System green |
| Error | X in an octagon | System red |
| Warning | Exclamation mark in a triangle | System orange |
| Information | Info in a circle | System blue |

Color the symbol, keep the text in the normal foreground color, and use words and a VoiceOver label that make the meaning clear without color. Use system colors that adapt to light, dark, and increased contrast.

- Put the result of a page action here: completion, failure, cancellation, or a useful warning. Keep it on the relevant page. A window-wide message can temporarily occupy the same slot; don’t display both at once.
- Say what happened and, if useful, give one next step. Offer **Dismiss**, or a recovery action such as **Refresh** when appropriate. Don’t repeat the message below the header or by changing an action label (for example, keep **Copy** after copying).
- Keep field validation, model readiness, and ongoing progress beside the affected control. Keep consent and destructive confirmations with the action they approve. The live dictation indicator is separate from Settings; successful or cancelled live dictation stays quiet.

See Apple’s guidance on [color](https://developer.apple.com/design/human-interface-guidelines/color) and [feedback](https://developer.apple.com/design/human-interface-guidelines/feedback).

## Slow dictation indicator

Keep the normal processing indicator compact. After five seconds, expand it to show **Still transcribing…**, the engine, and **Retry Now**, with a separate Cancel control. The button behaves like the other nonactivating indicator controls: it doesn’t take focus from the app you dictated into. Hide Retry Now as soon as the primary attempt ends or a retry starts. Don’t repeat this status in Settings.

## Settings sheets

Use native modal sheets attached to the current window for settings, setup forms, destructive review, and secondary lists. Use a separate step inside an open sheet when a related task needs review. Keep errors near the action, preserve inputs on failure, and provide a clear Cancel, Back, or Done button as appropriate. Don’t put these tasks in popovers, dropdowns, or expanding inline panels. Keep short choices and quick actions in regular pickers and menus.

## Dictionary

Keep saved rules in one searchable list. Put rare settings, such as the **Quick Add to Dictionary** shortcut, behind the page’s gear.

## Quick Add to Dictionary

The shortcut opens a small floating **Add to Dictionary** window centered in the usable area of the display where the pointer is when the shortcut is pressed. Keep it centered if a validation message changes its size. Show only **Replace** and **With**, a one-line note that the rule applies to future dictations, **Cancel**, and **Save**. Focus **Replace** immediately; Return moves to **With**, then saves. Escape, Cancel, the close button, or clicking another window closes it without saving. Leave the app you were using active, so closing returns typing there. Show duplicate or invalid rules in place and keep both fields. Close quietly after saving: no confirmation popup, opened Settings, or clipboard change. Starting dictation or Paste Last closes it. It doesn’t open over a Settings sheet.
