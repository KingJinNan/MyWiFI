#!/bin/bash
set -euo pipefail

sparkle=$1
account=KingJinNan.MyWiFI
repository=https://github.com/KingJinNan/MyWiFI
public_key='PK/wJWDvhSWykgLJvneoYxxHMRsGMmtfIyDzw9BJ18g='
plist_tool=/usr/libexec/PlistBuddy
version=$("$plist_tool" -c 'Print CFBundleShortVersionString' macos/Info.plist)
if [[ $("$sparkle/bin/generate_keys" --account "$account" -p) != "$public_key" ]]; then
    echo "The Sparkle signing key for $account is missing or does not match this release." >&2
    exit 1
fi

temporary=$(mktemp -d build/release-work/package.XXXXXX)
trap 'rm -rf "$temporary"' EXIT
staging="$temporary/staging"
assets="$temporary/assets"
app="$staging/网序.app"
disk="WangXu-$version-macOS-universal.dmg"
mkdir -p "$app/Contents/"{MacOS,Resources,Frameworks} "$assets" "build/releases/v$version"

cp macos/Info.plist "$app/Contents/Info.plist"
cp build/AppIcon.icns "$app/Contents/Resources/"
cp "$sparkle/LICENSE" "$app/Contents/Resources/Sparkle-LICENSE.txt"
ditto "$sparkle/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
xcrun lipo -create build/release-work/{arm64,x86_64} -output "$app/Contents/MacOS/MyWiFI"
architectures=$(xcrun lipo -archs "$app/Contents/MacOS/MyWiFI")
if [[ $architectures != 'x86_64 arm64' && $architectures != 'arm64 x86_64' ]]; then
    echo "Expected a universal executable, got: $architectures" >&2
    exit 1
fi
"$plist_tool" -c "Add SUFeedURL string $repository/releases/latest/download/appcast.xml" \
    -c "Add SUPublicEDKey string $public_key" -c 'Add SUVerifyUpdateBeforeExtraction bool true' \
    -c 'Add SURequireSignedFeed bool true' -c 'Add SUEnableAutomaticChecks bool true' \
    -c 'Add SUEnableSystemProfiling bool false' "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"

ln -s /Applications "$staging/Applications"
hdiutil create -fs HFS+ -format UDZO -volname "网序 $version" -srcfolder "$staging" "$assets/$disk"
"$sparkle/bin/generate_appcast" --account "$account" --maximum-deltas 0 \
    --download-url-prefix "$repository/releases/download/v$version/" --link "$repository/releases" "$assets"
signer="$sparkle/bin/sign_update"
"$signer" --account "$account" --verify "$assets/appcast.xml"
# xmllint uses the namespace-independent name for the Sparkle attributes.
signature=$(xmllint --xpath "string(/rss/channel/item/enclosure/@*[local-name()='edSignature'])" "$assets/appcast.xml")
"$signer" --account "$account" --verify "$assets/$disk" "$signature"
(
    cd "$assets"
    shasum -a 256 "$disk" > SHA256SUMS.txt
)
mv "$assets/"{appcast.xml,"$disk",SHA256SUMS.txt} "build/releases/v$version/"
