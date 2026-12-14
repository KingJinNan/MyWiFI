#!/bin/bash
set -euo pipefail

sparkle=$1
account=KingJinNan.MyWiFI
repository=https://github.com/KingJinNan/MyWiFI
public_key='PK/wJWDvhSWykgLJvneoYxxHMRsGMmtfIyDzw9BJ18g='
plist_tool=/usr/libexec/PlistBuddy
version=$("$plist_tool" -c 'Print CFBundleShortVersionString' macos/Info.plist)
developer_id=${DEVELOPER_ID_APPLICATION:-}
notary_profile=${NOTARY_PROFILE:-}
if [[ -n $developer_id || -n $notary_profile ]]; then
    if [[ $developer_id != 'Developer ID Application: '* || -z $notary_profile ]]; then
        echo 'Set DEVELOPER_ID_APPLICATION to a Developer ID Application certificate name and NOTARY_PROFILE to a saved Keychain profile.' >&2
        exit 1
    fi
    if ! security find-identity -v -p codesigning | grep -Fq "\"$developer_id\""; then
        echo 'The Developer ID Application signing identity is unavailable in the signing Keychains.' >&2
        exit 1
    fi
fi

# Submits one artifact to Apple and fails unless the notary service accepts it.
notarize() {
    local artifact=$1 submission=$2
    if ! xcrun notarytool submit "$artifact" --keychain-profile "$notary_profile" --wait --output-format plist > "$submission"; then
        echo "Apple notarization did not finish successfully. Submission details: $submission" >&2
        exit 1
    fi
    if [[ $("$plist_tool" -c 'Print status' "$submission") != Accepted ]]; then
        echo "Apple did not accept $(basename "$artifact"). Submission details: $submission" >&2
        exit 1
    fi
}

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
destination="build/releases/v$version"
mkdir -p "$app/Contents/"{MacOS,Resources,Frameworks} "$assets" "$destination"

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
if [[ -n $developer_id ]]; then
    framework="$app/Contents/Frameworks/Sparkle.framework"
    # Sign embedded code inside out, preserving the entitlements shipped by Sparkle.
    for component in "$framework/Versions/Current/"{Autoupdate,Updater.app,XPCServices/Downloader.xpc,XPCServices/Installer.xpc} "$framework"; do
        codesign --force --sign "$developer_id" --timestamp --options runtime \
            --preserve-metadata=identifier,entitlements "$component"
    done
    codesign --force --sign "$developer_id" --timestamp --options runtime "$app"
    codesign --verify --deep --strict "$app"
    # Staple the app itself too, so a copy dragged out of the disk image passes Gatekeeper offline.
    ditto -c -k --keepParent "$app" "$temporary/app.zip"
    notarize "$temporary/app.zip" "build/release-work/notarization-app-v$version.plist"
    xcrun stapler staple "$app"
    xcrun stapler validate "$app"
    spctl --assess --type execute --verbose=2 "$app"
else
    codesign --force --sign - "$app"
fi
codesign --verify --deep --strict "$app"

ln -s /Applications "$staging/Applications"
hdiutil create -fs HFS+ -format UDZO -volname "网序 $version" -srcfolder "$staging" "$assets/$disk"
if [[ -n $developer_id ]]; then
    image="$assets/$disk"
    codesign --sign "$developer_id" --timestamp "$image"
    notarize "$image" "build/release-work/notarization-dmg-v$version.plist"
    xcrun stapler staple "$image"
    xcrun stapler validate "$image"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$image"
fi

# Sparkle signs the final DMG bytes, including the stapled ticket when present.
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
mv "$assets/"{appcast.xml,"$disk",SHA256SUMS.txt} "$destination/"
