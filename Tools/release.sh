#!/bin/bash
set -euo pipefail

usage() {
    cat <<'HELP'
Usage: Tools/release.sh [options]
Archive Linda for macOS, export with Developer ID, sign and notarize a DMG,
generate a signed Sparkle appcast, then create a GitHub release.

  --repo OWNER/REPO       GitHub repository (default yuruiz/linda-client)
  --notary-profile NAME   Keychain profile, defaults to LINDA_NOTARY_PROFILE
  --draft                 Create the release as a draft
  --notes-file FILE       Use this Markdown file instead of generated notes
  --keep-history          Merge the latest release's appcast.xml
  --appcast FILE          Merge a local appcast instead of downloading one
  --dry-run               Check settings and tools, print the plan, then exit
  --skip-notarize         Omit notarization and stapling (requires --skip-upload)
  --skip-upload           Save the DMG and appcast under build/ without publishing
  --keep-build-dir        Keep the temporary archive, export and staging files
  --help                  Show this help

Set the team, bundle ID, feed URL and Sparkle public key in Config/Local.xcconfig.
Use SPARKLE_BIN_DIR to override Xcode's Sparkle bin directory.
Store credentials once with xcrun notarytool store-credentials PROFILE.
For a local test run Tools/release.sh --skip-notarize --skip-upload.
HELP
}

die() { echo "release: $*" >&2; exit 1; }
repo=yuruiz/linda-client
profile=${LINDA_NOTARY_PROFILE:-}
notes='' history=''
draft=false dry=false notarize=true upload=true keep=false download=false
while (($#)); do
    case "$1" in
        --help|-h) usage; exit ;;
        --repo|--notary-profile|--notes-file|--appcast)
            [[ -n ${2:-} && $2 != --* ]] || die "$1 requires a value"
            case "$1" in
                --repo) repo=$2 ;;
                --notary-profile) profile=$2 ;;
                --notes-file) notes=$2 ;;
                --appcast) history=$2 ;;
            esac
            shift ;;
        --keep-history) download=true ;;
        --draft) draft=true ;;
        --dry-run) dry=true ;;
        --skip-notarize) notarize=false ;;
        --skip-upload) upload=false ;;
        --keep-build-dir) keep=true ;;
        *) die "Unknown argument $1 (see --help)" ;;
    esac
    shift
done

if $upload && ! $notarize; then die "--skip-notarize requires --skip-upload"; fi
root=$(cd "$(dirname "$0")/.." && pwd)
[[ $repo =~ ^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$ ]] || die "Expected --repo OWNER/REPO"
[[ -z $notes || -f $notes ]] || die "Missing notes file: $notes"
[[ -z $history || -f $history ]] || die "Missing appcast: $history"
if $download && [[ -n $history ]]; then die "Choose --keep-history or --appcast"; fi
if $notarize && ! $dry && [[ -z $profile ]]; then
    die "Run xcrun notarytool store-credentials NAME, then pass --notary-profile NAME or set LINDA_NOTARY_PROFILE"
fi
tools=(xcodebuild hdiutil codesign ditto plutil shasum python3)
if $notarize; then tools+=(xcrun); fi
if $upload; then tools+=(git); fi
if $upload || $download; then tools+=(gh); fi
for tool in "${tools[@]}"; do
    command -v "$tool" >/dev/null || die "Install $tool first"
done

work=$(mktemp -d "${TMPDIR:-/tmp}/linda-release.XXXXXXXX")
cleanup() {
    if $keep; then echo "Build directory: $work"; else rm -rf "$work"; fi
}
trap cleanup EXIT
# Read expanded Release values, including xcconfig URL escapes, without sourcing shell code.
project=(-project "$root/Linda.xcodeproj" -scheme Linda -configuration Release -destination generic/platform=macOS -onlyUsePackageVersionsFromResolvedFile)
run_xcode() {
    if ! xcodebuild "$@" >"$work/xcode.log" 2>&1; then
        tail -60 "$work/xcode.log" >&2
        die "xcodebuild failed"
    fi
}
run_xcode "${project[@]}" -showBuildSettings
setting() { sed -n "s/^    $1 = //p" "$work/xcode.log"; }
team=$(setting DEVELOPMENT_TEAM)
bundle=$(setting LINDA_BUNDLE_ID)
feed=$(setting LINDA_SUFEED_URL)
key=$(setting LINDA_SUPUBLIC_ED_KEY)
version=$(setting MARKETING_VERSION)
build=$(setting CURRENT_PROJECT_VERSION)
[[ $team =~ ^[A-Z0-9]{10}$ ]] || die "Invalid DEVELOPMENT_TEAM"
[[ $bundle =~ ^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$ && $bundle != com.example.linda && $bundle != com.yourname.linda ]] || die "Invalid LINDA_BUNDLE_ID"
[[ -n $key ]] || die "Missing LINDA_SUPUBLIC_ED_KEY"
[[ $version =~ ^[0-9]+(\.[0-9]+)*$ && $build =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "Invalid version or build number"
python3 - "$feed" <<'PY'
import sys
from urllib.parse import urlsplit

feed = sys.argv[1]
url = urlsplit(feed)
if url.scheme not in ("https", "http") or not url.hostname or "$(" in feed or any(c.isspace() for c in feed):
    sys.exit("Invalid LINDA_SUFEED_URL")
PY
tag="v$version"
if $upload; then
    expected_feed="https://github.com/$repo/releases/latest/download/appcast.xml"
    [[ $feed == "$expected_feed" ]] || die "SUFeedURL must match --repo ($expected_feed)"
    status=$(git -C "$root" status --porcelain --untracked-files=normal)
    [[ -z $status ]] || die "Publication requires a clean working tree"
    head_sha=$(git -C "$root" rev-parse HEAD)
    local_tag=$(git -C "$root" tag --list "$tag")
    if [[ -n $local_tag ]]; then
        [[ $(git -C "$root" rev-parse "refs/tags/$tag^{commit}") == "$head_sha" ]] || die "Local tag $tag does not point to $head_sha"
    fi

    # Query the publication repository directly, including the peeled commit of annotated tags.
    tag_ref="refs/tags/$tag"
    git -C "$root" ls-remote "https://github.com/$repo.git" 'refs/heads/*' "$tag_ref" "$tag_ref^{}" > "$work/refs" ||
        die "Cannot verify refs on $repo"
    remote_tag='' peeled_tag='' pushed=false
    while read -r sha ref; do
        case "$ref" in
            "$tag_ref") remote_tag=$sha ;;
            "$tag_ref^{}") peeled_tag=$sha ;;
            refs/heads/*)
                if [[ $sha == "$head_sha" ]] || git -C "$root" merge-base --is-ancestor "$head_sha" "$sha" 2>/dev/null; then
                    pushed=true
                fi ;;
        esac
    done < "$work/refs"
    remote_tag=${peeled_tag:-$remote_tag}
    if [[ -n $remote_tag ]]; then
        [[ $remote_tag == "$head_sha" ]] || die "Remote tag $tag on $repo does not point to $head_sha"
    elif ! $pushed; then
        die "Cannot verify $head_sha on $repo. Push HEAD or fetch the latest branches before publishing"
    fi
fi
products=$(setting BUILD_DIR)
bin=${SPARKLE_BIN_DIR:-"${products%/Build/Products}/SourcePackages/artifacts/sparkle/Sparkle/bin"}
for tool in generate_keys generate_appcast sign_update; do
    [[ -x "$bin/$tool" ]] || die "Missing $bin/$tool. Resolve packages in Xcode or set SPARKLE_BIN_DIR"
done
[[ $("$bin/generate_keys" -p) == "$key" ]] || die "LINDA_SUPUBLIC_ED_KEY must match the Sparkle signing key in Keychain"

prefix="https://github.com/$repo/releases/download/$tag/"
name="Linda-$version.dmg"
echo "Linda $version ($build) for $bundle, team $team"
echo "Sparkle: $bin"
echo "Feed: $feed"
echo "Archive and export Developer ID, sign $name, notarize=$notarize, upload=$upload, draft=$draft"
echo "Download URL: $prefix$name"
if $dry; then echo "Dry run complete."; exit; fi

archive="$work/Linda.xcarchive"
echo "Archiving Linda…"
run_xcode "${project[@]}" -archivePath "$archive" archive
tail -2 "$work/xcode.log"
cat > "$work/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
    <key>method</key><string>developer-id</string>
    <key>teamID</key><string>$team</string>
</dict></plist>
PLIST
run_xcode -exportArchive -archivePath "$archive" -exportPath "$work/export" -exportOptionsPlist "$work/ExportOptions.plist"
tail -2 "$work/xcode.log"

app="$work/export/Linda.app"
framework="$app/Contents/Frameworks/Sparkle.framework"
check_value() {
    [[ $(plutil -extract "$1" raw "$app/Contents/Info.plist") == "$2" ]] || die "Unexpected exported $1"
}
check_value CFBundleShortVersionString "$version"
check_value CFBundleVersion "$build"
check_value CFBundleIdentifier "$bundle"
check_value SUFeedURL "$feed"
check_value SUPublicEDKey "$key"
check_value SUEnableInstallerLauncherService true

codesign --verify --deep --strict --verbose=2 "$app"
for item in "$app" "$framework" "$framework"/XPCServices/{Installer,Downloader}.xpc "$framework/Updater.app" "$framework/Autoupdate"; do
    authority=$(codesign -dvv "$item" 2>&1 | sed -n 's/^Authority=\(Developer ID Application: .*\)$/\1/p')
    [[ $authority == *" ($team)" ]] || die "Expected Developer ID Application for team $team on $item"
    if [[ $item == "$app" ]]; then identity=$authority; fi
done

mkdir "$work/image" "$work/updates"
ditto "$app" "$work/image/Linda.app"
ln -s /Applications "$work/image/Applications"
dmg="$work/updates/$name"
xml="$work/updates/appcast.xml"
hdiutil create -format UDZO -volname Linda -fs HFS+ -srcfolder "$work/image" "$dmg"
codesign --sign "$identity" --timestamp "$dmg"
codesign --verify --strict "$dmg"
if $notarize; then
    xcrun notarytool submit "$dmg" --keychain-profile "$profile" --wait --output-format plist > "$work/notary.plist"
    plutil -p "$work/notary.plist"
    [[ $(plutil -extract status raw "$work/notary.plist") == Accepted ]] || die "Notarization was not accepted"
    xcrun stapler staple "$dmg"
    xcrun stapler validate "$dmg"
fi

if $download; then
    gh release download --repo "$repo" --pattern appcast.xml --dir "$work/updates"
elif [[ -n $history ]]; then
    cp "$history" "$xml"
fi
"$bin/generate_appcast" --download-url-prefix "$prefix" --maximum-versions 0 --maximum-deltas 0 "$work/updates"
signature=$(python3 - "$xml" "$version" "$build" "$prefix$name" "$dmg" <<'PY'
import os, sys
import xml.etree.ElementTree as ET

xml, version, build, url, dmg = sys.argv[1:]
ns = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
items = [item for item in ET.parse(xml).findall("./channel/item") if item.findtext(ns+"version") == build]
if len(items) != 1 or items[0].findtext(ns+"shortVersionString") != version:
    sys.exit("Unexpected appcast version or build")
enclosure = items[0].find("enclosure")
if (enclosure is None or enclosure.get("url") != url or not enclosure.get(ns+"edSignature")
        or enclosure.get("length") != str(os.path.getsize(dmg))):
    sys.exit("Missing or mismatched appcast enclosure")
print(enclosure.get(ns+"edSignature"))
PY
)
"$bin/sign_update" --verify "$dmg" "$signature"
shasum -a 256 "$dmg"

if $upload; then
    args=(--repo "$repo" --target "$head_sha" --title "Linda $version")
    if $draft; then args+=(--draft); fi
    if [[ -n $notes ]]; then args+=(--notes-file "$notes"); else args+=(--generate-notes); fi
    gh release create "$tag" "$dmg" "$xml" "${args[@]}"
else
    mkdir -p "$root/build"
    out=$(mktemp -d "$root/build/release-$version.XXXXXXXX")
    cp "$dmg" "$xml" "$out/"
    echo "Release files: $out"
fi
