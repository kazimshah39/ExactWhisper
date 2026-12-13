#!/bin/bash
# Build from a committed revision. Never installs anything or publishes to GitHub.
set -euo pipefail
# The work directory is private, but the app must be readable by other Mac users.
umask 022

fail() { printf '%s\n' "$*" >&2; exit 1; }
[[ $# -eq 5 ]] || fail 'Usage: bash scripts/release-dmg.sh REVISION VERSION BUILD DEVELOPER_ID NOTARY_PROFILE'
revision=$1 version=$2 build=$3 identity=$4 profile=$5
[[ $version =~ ^([0-9]+\.[0-9]+\.[0-9]+)(-[a-z0-9]+([.-][a-z0-9]+)*)?$ ]] || fail 'Expected a version such as 0.2.0-preview.1.'
marketing=${BASH_REMATCH[1]}
[[ $build =~ ^[1-9][0-9]*$ ]] || fail 'Use a positive integer build number.'
[[ $identity == 'Developer ID Application: '* && -n $profile ]] || fail 'Use a Developer ID Application identity and a notarytool Keychain profile.'
[[ $(uname -m) == arm64 ]] || fail 'Run on an Apple Silicon Mac.'
for tool in xcodegen uv; do
    command -v "$tool" >/dev/null || fail "Install $tool first. See docs/app-release.md."
done

cd "$(dirname "$0")/.."
commit=$(git rev-parse --verify --end-of-options "$revision^{commit}")
out="$PWD/build/app-releases"
mkdir -p "$out"
name="ExactWhisper-$version-arm64.dmg"
[[ ! -e "$out/$name" ]] || fail "Release artifact already exists: $out/$name"
work=$(mktemp -d "$out/.release.XXXXXX")
mount="$work/mounted"
mounted=0
cleanup() {
    if [[ $mounted == 1 ]]; then
        hdiutil detach "$mount" || { echo "Detach $mount before removing $work." >&2; return; }
    fi
    rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

mkdir "$work/source" "$mount"
git archive "$commit" | tar -xf - -C "$work/source"
cd "$work/source"
[[ -f scripts/release-dmg.py ]] || fail 'The revision does not contain the release disk image layout.'
# dmgbuild 2 uses the disk image tooling in macOS 26. Resolve it before code signing.
uvx --from dmgbuild==2.0.0 dmgbuild --version

printf 'Building ExactWhisper %s (%s) from %s\n' "$version" "$build" "$commit"
xcodegen generate
xcodebuild -quiet -project ExactWhisper.xcodeproj -scheme ExactWhisper -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$work/DerivedData" -jobs 2 \
    MARKETING_VERSION="$marketing" CURRENT_PROJECT_VERSION="$build" CODE_SIGNING_ALLOWED=NO build
app="$work/DerivedData/Build/Products/Release/ExactWhisper.app"
app_plist="$app/Contents/Info.plist"
[[ $(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app_plist") == com.kazim.exactwhisper &&
   $(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app_plist") == "$marketing" &&
   $(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$app_plist") == "$build" &&
   $(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' "$app_plist") == 26.0 &&
   $(lipo -archs "$app/Contents/MacOS/ExactWhisper") == arm64 ]] || fail 'Unexpected app identity, version, OS requirement or architecture.'

# Catch missing artwork in the clean release checkout before signing or notarizing.
bash scripts/check-macos.sh artwork "$app"

# There is no nested code to sign. If that changes, sign it from the inside out.
codesign --force --timestamp --options runtime --entitlements build/Generated/ExactWhisper.entitlements \
    --sign "$identity" "$app"
codesign --verify --deep --strict --verbose=2 "$app"

notarize() {
    local file=$1 receipt="$work/notary.plist" id status
    xcrun notarytool submit "$file" --keychain-profile "$profile" --wait --timeout 20m \
        --output-format plist > "$receipt"
    id=$(/usr/libexec/PlistBuddy -c 'Print id' "$receipt")
    status=$(/usr/libexec/PlistBuddy -c 'Print status' "$receipt")
    if [[ $status != Accepted ]]; then
        xcrun notarytool log "$id" --keychain-profile "$profile" >&2 || true
        fail "Notarization $id: $status"
    fi
    printf 'Apple accepted %s (%s)\n' "${file##*/}" "$id"
}

# Staple both deliveries: the app remains verifiable after dragging it out of the DMG.
ditto -c -k --keepParent "$app" "$work/ExactWhisper.zip"
notarize "$work/ExactWhisper.zip"
xcrun stapler staple "$app"
xcrun stapler validate "$app"

dmg="$work/$name"
uvx --from dmgbuild==2.0.0 dmgbuild -s scripts/release-dmg.py -D "app=$app" ExactWhisper "$dmg"
codesign --timestamp --identifier com.kazim.exactwhisper.dmg --sign "$identity" "$dmg"
notarize "$dmg"
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
codesign --verify --verbose=2 "$dmg"
spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"

hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount" "$dmg"
mounted=1
[[ $(readlink "$mount/Applications") == /Applications ]] || fail 'Applications link is missing or wrong.'
installed="$mount/ExactWhisper.app"
[[ $(stat -f '%OLp' "$installed/Contents/Info.plist") == 644 &&
   $(stat -f '%OLp' "$installed/Contents/MacOS/ExactWhisper") == 755 ]] || fail 'The app is not readable and runnable for other users.'
codesign --verify --deep --strict --verbose=2 "$installed"
xcrun stapler validate "$installed"
syspolicy_check distribution "$installed"
hdiutil detach "$mount"
mounted=0

printf 'Built and verified %s\n' "$out/$name"
ln "$dmg" "$out/$name" # Publish locally without replacing an existing artifact.
shasum -a 256 "$out/$name"
