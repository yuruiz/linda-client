#!/bin/bash
# Run the release pipeline in a disposable project without real signing or network access.
set -euo pipefail

root=$(mktemp -d "${TMPDIR:-/tmp}/linda-release-test.XXXXXXXX")
trap 'rm -rf "$root"' EXIT
mkdir "$root/Config" "$root/Tools" "$root/bin"
cp "$(dirname "$0")/release.sh" "$root/Tools/"
cd "$root"
export SPARKLE_BIN_DIR="$root/bin" PATH="$root/bin:$PATH"
unset LINDA_NOTARY_PROFILE

echo '#include "Signing.xcconfig"' > Config/Local.xcconfig
cat > Config/Signing.xcconfig <<'CONFIG'
DEVELOPMENT_TEAM = TEST123456
LINDA_BUNDLE_ID = org.example.Linda
LINDA_SUFEED_URL = https:/$()/github.com/owner/project/releases/latest/download/appcast.xml
LINDA_SUPUBLIC_ED_KEY = test-key
CONFIG

export HEAD_SHA=1111111111111111111111111111111111111111
other=2222222222222222222222222222222222222222
cat > bin/stub <<'STUB'
#!/bin/bash
set -eu
tool=${0##*/}
echo "$tool $*" >> calls
case "$tool" in
    git)
        [[ $1 == -C && $2 -ef . ]] || exit 1
        shift 2
        case "$*" in
            'status --porcelain --untracked-files=normal') echo "${DIRTY:-}" ;;
            'rev-parse HEAD') echo "$HEAD_SHA" ;;
            'tag --list v1.2') if [[ -n ${LOCAL_TAG:-} ]]; then echo v1.2; fi ;;
            'rev-parse refs/tags/v1.2^{commit}') echo "$LOCAL_TAG" ;;
            'ls-remote https://github.com/owner/project.git refs/heads/* refs/tags/v1.2 refs/tags/v1.2^{}')
                if [[ -n ${OFFLINE:-} ]]; then exit 1; fi
                echo "${BRANCH:-$HEAD_SHA} refs/heads/main"
                if [[ -n ${REMOTE_TAG:-} ]]; then echo "$REMOTE_TAG refs/tags/v1.2"; fi
                if [[ -n ${PEELED:-} ]]; then echo "$PEELED refs/tags/v1.2^{}"; fi ;;
            "merge-base --is-ancestor $HEAD_SHA ${BRANCH:-}") [[ -n ${ANCESTOR:-} ]] ;;
            *) exit 1 ;;
        esac ;;
    xcodebuild)
        case "${!#}" in
            -showBuildSettings)
                include=$(sed -n 's/^#include "\(.*\)"/\1/p' Config/Local.xcconfig)
                sed -e 's/^/    /' -e 's|/\$()/|//|' "Config/$include"
                echo "    MARKETING_VERSION = 1.2"
                echo "    CURRENT_PROJECT_VERSION = 42" ;;
            archive) touch archived ;;
            *) [[ $1 == -exportArchive ]] ;;
        esac ;;
    generate_keys) [[ $1 == -p ]] && echo test-key ;;
    plutil)
        case "$2" in
            CFBundleShortVersionString) echo 1.2 ;;
            CFBundleVersion) echo 42 ;;
            CFBundleIdentifier) echo org.example.Linda ;;
            SUFeedURL) echo https://github.com/owner/project/releases/latest/download/appcast.xml ;;
            SUPublicEDKey) echo test-key ;;
            SUEnableInstallerLauncherService) echo true ;;
            status) echo Accepted ;;
            *) [[ $1 == -p ]] ;;
        esac ;;
    codesign) echo "Authority=Developer ID Application: Test (TEST123456)" ;;
    hdiutil) touch "${!#}" ;;
    generate_appcast)
        cat > "${!#}/appcast.xml" <<XML
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>
<sparkle:version>42</sparkle:version><sparkle:shortVersionString>1.2</sparkle:shortVersionString>
<enclosure url="${2}Linda-1.2.dmg" length="0" sparkle:edSignature="test"/>
</item></channel></rss>
XML
        ;;
    gh) [[ $1 == release && $2 == create ]] ;;
    xcrun|ditto|sign_update) ;;
    *) exit 1 ;;
esac
STUB
chmod +x bin/stub
for tool in git xcodebuild generate_keys plutil codesign hdiutil generate_appcast gh xcrun ditto sign_update; do
    ln -s stub "bin/$tool"
done

expect_failure() {
    local message=$1
    shift
    : > calls
    if Tools/release.sh "$@" >result 2>&1; then
        echo "Expected failure for $*" >&2
        exit 1
    fi
    grep -Fq -- "$message" result || { cat result; exit 1; }
    if [[ -e archived ]] || grep -Eq '^(gh|xcrun) ' calls; then
        cat calls >&2
        exit 1
    fi
}

expect_failure '--skip-notarize requires --skip-upload' --skip-notarize
[[ ! -s calls ]]
expect_failure 'store-credentials' --skip-upload
expect_failure 'requires a value' --repo
expect_failure 'Expected --repo' --dry-run --repo invalid
expect_failure 'Choose --keep-history' --keep-history --appcast result --dry-run
expect_failure 'SUFeedURL must match --repo' --repo another/fork --notary-profile Test
publish=(--repo owner/project --notary-profile Test)
DIRTY='?? new.swift' expect_failure 'clean working tree' "${publish[@]}"
LOCAL_TAG=$other expect_failure 'Local tag v1.2' "${publish[@]}"
REMOTE_TAG=$other expect_failure 'Remote tag v1.2' "${publish[@]}"
REMOTE_TAG=$HEAD_SHA PEELED=$other expect_failure 'Remote tag v1.2' "${publish[@]}"
BRANCH=$other expect_failure "Cannot verify $HEAD_SHA on owner/project" "${publish[@]}"
OFFLINE=1 expect_failure 'Cannot verify refs' "${publish[@]}"

: > calls
LOCAL_TAG=$HEAD_SHA REMOTE_TAG=$other PEELED=$HEAD_SHA Tools/release.sh --dry-run --repo owner/project --draft >result
grep -Fq "https://github.com/owner/project/releases/download/v1.2/Linda-1.2.dmg" result
grep -Fq "draft=true" result
BRANCH=$other ANCESTOR=1 Tools/release.sh --dry-run --repo owner/project >result
[[ ! -e archived ]]
if grep -Eq '^(gh|xcrun) ' calls; then exit 1; fi

: > calls
DIRTY=1 Tools/release.sh --skip-notarize --skip-upload >result
out=$(sed -n 's/^Release files: //p' result)
[[ -e archived && -f $out/Linda-1.2.dmg && -f $out/appcast.xml ]]
if grep -Eq '^(git|gh|xcrun) ' calls; then exit 1; fi
rm archived

: > calls
Tools/release.sh "${publish[@]}" >result
[[ -e archived ]]
grep -Fq "xcrun notarytool submit " calls
grep -Fq "xcrun stapler validate " calls
grep -E "^gh release create v1\.2 .* --repo owner/project --target $HEAD_SHA " calls >/dev/null
rm archived

cp Config/Signing.xcconfig valid.xcconfig
expect_invalid_setting() {
    sed "$1" valid.xcconfig > Config/Signing.xcconfig
    expect_failure "$2" --skip-upload --dry-run
}
expect_invalid_setting 's/test-key/wrong-key/' 'must match the Sparkle signing key'
expect_invalid_setting 's/https:/file:/' 'Invalid LINDA_SUFEED_URL'
expect_invalid_setting 's/org.example.Linda/com.example.linda/' 'Invalid LINDA_BUNDLE_ID'
expect_invalid_setting '/^LINDA_BUNDLE_ID/d' 'Invalid LINDA_BUNDLE_ID'
expect_invalid_setting '/^DEVELOPMENT_TEAM/d' 'Invalid DEVELOPMENT_TEAM'
expect_invalid_setting '/^LINDA_SUFEED_URL/d' 'Invalid LINDA_SUFEED_URL'
expect_invalid_setting '/^LINDA_SUPUBLIC_ED_KEY/d' 'Missing LINDA_SUPUBLIC_ED_KEY'
echo "Release preflight and packaging tests passed"
