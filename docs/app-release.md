# Release the Mac app

ExactWhisper ships as one drag-to-Applications disk image for **Apple Silicon, macOS 26 or later**. App releases are separate from the [speech plugin registry](../PluginRegistry/README.md). No plugin executables, model weights, or developer tools ship inside the disk image. Plugin icons are bundled with the app and checked before signing. There is no supported upgrade path from private development builds.

## Make the disk image

Run on the trusted Apple Silicon release Mac using Xcode 26, XcodeGen and [uv](https://docs.astral.sh/uv/). The script uses `dmgbuild` 2.0.0 to lay out the disk image without using Finder. Use the existing Developer ID Application identity and a Keychain profile set up with `xcrun notarytool store-credentials`. See [Apple’s packaging and notarization guide](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution).

```sh
bash scripts/release-dmg.sh <commit> 0.2.0 25 \
  'Developer ID Application: …' '<notarytool profile>'
```

Use a reviewed commit and a new version and build number. Increase the build number for every published app release. The script builds only committed files, signs the app and image, notarizes and staples both, then checks the mounted copy of the app and prints the SHA-256. It writes `build/app-releases/ExactWhisper-<version>-arm64.dmg`. It does not install the app or upload to GitHub.

## Test and publish

1. Test this exact DMG with its normal download quarantine in a clean [QA Mac environment](macos-testing.md). Open the image, drag the app into Applications, and open it without bypassing Gatekeeper. Check that the default workflow guides users through Microphone and Apple Speech setup. Record a phrase and confirm it appears in History; on a Mac with a microphone also test normal capture and paste into TextEdit after enabling Accessibility.
2. Draft a GitHub release tagged `v<version>` at the exact packaged commit. Upload the verified DMG, add its SHA-256 and install steps to the release notes, and mark stable app releases as **Latest**. Mark any future test builds as **pre-releases** instead. Download the public DMG without signing in and compare its hash with the one tested. Never replace an already published DMG; use a new version.
3. Point the README’s download link to the exact DMG URL. Do not use GitHub’s repository-wide `/releases/latest`, which may resolve to a plugin or exclude a preview. Do not mark new plugin releases as **Latest** once there is a stable app release.
