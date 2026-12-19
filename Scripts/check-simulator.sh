#!/bin/bash
set -euo pipefail

fail() {
    printf 'Pocket simulator check failed: %s\n' "$*" >&2
    exit 1
}

cd "$(dirname "$0")/.."
xbb=.build/release/xbb
fixture=Fixtures/Pocket
[[ -x "$xbb" ]] || fail "build $xbb before running this check"

build_dir=$(mktemp -d "${TMPDIR:-/tmp}/xbb-pocket.XXXXXXXX")
trap 'rm -rf -- "$build_dir"' EXIT
"$xbb" build --project "$fixture/Pocket.xcodeproj" --sdk iphonesimulator --build-dir "$build_dir"

app="$build_dir/Pocket.app"
plist="$app/Info.plist"
executable="$app/Pocket"

expect_plist() {
    local key=$1 type=$2 expected=$3 actual
    actual=$(plutil -extract "$key" raw -expect "$type" -o - "$plist") || fail "invalid or missing $key"
    [[ "$actual" == "$expected" ]] || fail "$key is '$actual', expected '$expected'"
}

[[ -x "$executable" ]] || fail "missing executable $executable"
plutil -lint "$plist"
expect_plist CFBundleExecutable string Pocket
expect_plist CFBundleIdentifier string com.example.PocketFieldNotes
expect_plist CFBundleDisplayName string 'Pocket Field Notes'
expect_plist CFBundlePackageType string APPL
expect_plist CFBundleVersion string 7
expect_plist CFBundleShortVersionString string 1.2
expect_plist DTPlatformName string iphonesimulator
expect_plist CFBundleSupportedPlatforms.0 string iPhoneSimulator
expect_plist LSRequiresIPhoneOS bool true
expect_plist UIDeviceFamily.0 integer 1
expect_plist UIDeviceFamily.1 integer 2
expect_plist MinimumOSVersion string 17.0
expect_plist NSAccentColorName string AccentColor
expect_plist UIApplicationSceneManifest.UIApplicationSupportsMultipleScenes bool true
plutil -extract UILaunchScreen binary1 -expect dictionary -o /dev/null "$plist"

build_version=$(xcrun vtool -arch "$(uname -m)" -show-build "$executable")
[[ $(awk '$1 == "platform" {print $2}' <<< "$build_version") == IOSSIMULATOR ]] || fail 'Mach-O platform is not IOSSIMULATOR'
[[ $(awk '$1 == "minos" {print $2}' <<< "$build_version") == 17.0 ]] || fail 'Mach-O deployment target is not 17.0'
[[ $(awk '$1 == "sdk" {print $2}' <<< "$build_version") == "$(xcrun --sdk iphonesimulator --show-sdk-version)" ]] ||
    fail 'Mach-O SDK version differs from the installed simulator SDK'

cmp -s "$fixture/Pocket/FirstNote.txt" "$app/FirstNote.txt" || fail 'bundled field note differs from the source'
assets=$(xcrun assetutil --info "$app/Assets.car")
grep -Eq '"Name"[[:space:]]*:[[:space:]]*"AccentColor"' <<< "$assets" || fail 'AccentColor is missing from Assets.car'
grep -Eq '"Name"[[:space:]]*:[[:space:]]*"PocketInk"' <<< "$assets" || fail 'PocketInk is missing from Assets.car'

codesign --verify --strict --verbose=2 "$app"
signature=$(codesign --display --verbose=4 "$app" 2>&1)
grep -qx 'Signature=adhoc' <<< "$signature" || fail 'expected an ad hoc code signature'

printf 'PASS: Pocket.app bundle, assets, iOS Simulator Mach-O, and ad hoc signature\n'
