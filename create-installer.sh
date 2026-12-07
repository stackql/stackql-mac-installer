#!/usr/bin/env bash
#
# StackQL multi-arch installer for MacOS
#
# Downloads the darwin build artifacts for a given build number from the
# stackql GitHub Actions build workflow, combines them into a universal (fat)
# binary and signs it. Downloads the StackQL Workbench app from the given
# stackql-workbench release, checks it against its SHA-256, replaces its ad hoc
# signature with the Developer ID one, then notarizes and staples the app.
#
# Builds one component package for each (stackql to /usr/local/bin, the app to
# /Applications), combines them into one signed product archive, notarizes and
# staples the pkg, then uploads the pkg and its SHA-256 sidecar (<pkg>.sha256,
# sha256sum format) to the matching GitHub release and verifies the digest
# GitHub recorded for the attached bytes against the local one.
#
# The pkg runs no scripts at install time and writes nothing to a home folder.
#
# Every run starts from a clean slate: build/ is removed and bin/, downloads/
# and the folders under dist/ are emptied before anything is downloaded or
# built, so nothing from a previous run is carried over.
#
# usage:
#   bash create-installer.sh <build_number> <workbench_release>
#   eg: bash create-installer.sh 669 v0.1.0
#
# The StackQL Workbench release can be given with or without the leading v.
#
# Machine specific values (signing identities, login keychain password and the
# app specific password used for notarization) are read from vars.sh, which is
# gitignored. See vars.sh.example.
#

SCRIPTPATH="$( cd -- "$(dirname "$0")" >/dev/null 2>&1 ; pwd -P )"
TARGET_DIR="$SCRIPTPATH/dist"
BIN_DIR="$SCRIPTPATH/bin"
DL_DIR="$SCRIPTPATH/downloads"
BUILD_DIR="$SCRIPTPATH/build"
CONFIG_DIR="$SCRIPTPATH/config"
RES_DIR="$SCRIPTPATH/resources"
SCRIPTS_DIR="$SCRIPTPATH/scripts"
DATE=`date +%Y-%m-%d`
TIME=`date +%H:%M:%S`
LOG_PREFIX="[$DATE $TIME]"

# github source repo and build workflow (override with env vars if needed)
GH_REPO="${GH_REPO:-stackql/stackql}"
GH_WORKFLOW="${GH_WORKFLOW:-build.yml}"
GH_RUN_LOOKUP_LIMIT="${GH_RUN_LOOKUP_LIMIT:-500}"
ARTIFACT_AMD64="stackql_darwin_amd64"
ARTIFACT_ARM64="stackql_darwin_arm64"
PKG_NAME="stackql_darwin_multiarch.pkg"
PKG_FILE="${TARGET_DIR}/package/${PKG_NAME}"
SIDECAR_NAME="${PKG_NAME}.sha256"
SIDECAR_FILE="${PKG_FILE}.sha256"
NOTARY_PROFILE="stackql"

# StackQL Workbench, the desktop app that ships in the same pkg. The app is an
# asset of the stackql-workbench release given as the second argument
WB_REPO="stackql/stackql-workbench"
WB_ARCHIVE_NAME="stackql-workbench_darwin_multiarch.app.tar.gz"
WB_ARCHIVE="${DL_DIR}/${WB_ARCHIVE_NAME}"
WB_SIDECAR="${WB_ARCHIVE}.sha256"
WB_APP_NAME="StackQL Workbench.app"
WB_BUNDLE_ID="io.stackql.workbench"

# The two component packages and the folders their payloads are built from,
# all under build/, which is emptied on every run. Each payload folder holds
# only what is installed. The identifiers and the file names are also in
# config/Distribution.xml, and the app name is also in config/component.plist.
CLI_PKG_ID="com.stackql.pkg"
WB_PKG_ID="io.stackql.workbench.pkg"
CLI_ROOT="${BUILD_DIR}/stackql-root"
WB_ROOT="${BUILD_DIR}/workbench-root"
WB_APP="${WB_ROOT}/${WB_APP_NAME}"
COMPONENT_DIR="${BUILD_DIR}/packages"
CLI_PKG="${COMPONENT_DIR}/stackql.pkg"
WB_PKG="${COMPONENT_DIR}/stackql-workbench.pkg"
# the only paths each payload may hold (as printed by pkgutil --payload-files)
CLI_PAYLOAD='^(\.|\./stackql)$'
WB_PAYLOAD='^(\.|\./StackQL Workbench\.app(/.*)?)$'

# functions
log_info() {
	echo ""
	echo "${LOG_PREFIX}[INFO]" "$1"
	echo ""
}

log_warn() {
    echo "${LOG_PREFIX}[WARN]" "$1"
}

log_error() {
    echo "${LOG_PREFIX}[ERROR]" "$1"
}

die() {
    log_error "$1"
    exit 1
}

# download a build artifact from the workflow run as a zip file into downloads/
downloadArtifact() {
    local name="$1"
    local dest="${DL_DIR}/${name}.zip"
    local artifact_info artifact_id artifact_expired

    log_info "downloading artifact ${name} from run ${RUN_ID}..."
    artifact_info=$(gh api "repos/${GH_REPO}/actions/runs/${RUN_ID}/artifacts?per_page=100" \
        --jq ".artifacts[] | select(.name == \"${name}\") | \"\(.id) \(.expired)\"")
    [[ -n "$artifact_info" ]] || die "artifact ${name} not found on run ${RUN_ID}"
    artifact_id=$(echo "$artifact_info" | head -n 1 | awk '{print $1}')
    artifact_expired=$(echo "$artifact_info" | head -n 1 | awk '{print $2}')
    [[ "$artifact_expired" == "false" ]] || die "artifact ${name} (id ${artifact_id}) has expired, re-run the build workflow"

    gh api "repos/${GH_REPO}/actions/artifacts/${artifact_id}/zip" > "$dest" || die "could not download artifact ${name}"
    unzip -tq "$dest" >/dev/null 2>&1 || die "${dest} is not a valid zip file"
    echo "downloaded ${dest} ($(du -h "$dest" | cut -f1))"
}

# notarize package using notarytool
notarizefile() {
    filepath=${1:?"need a filepath"}
    identifier=${2:?"need an identifier"}

    # upload file using notarytool and wait for the notarization to complete
    echo "## uploading $filepath for notarization"
    notarization_result=$(xcrun notarytool submit "$filepath" \
                               --keychain-profile "$NOTARY_PROFILE" \
                               --wait \
                               --output-format json)

    notarization_info=$(echo "$notarization_result" | jq -r '.id')
    echo "Notarization Info: $notarization_info"

    # Check if notarization failed
    if [[ $notarization_info == "" ]]; then
        echo "Could not upload for notarization"
        echo "$notarization_result"
        exit 1
    fi

    # Extracting the status
    notarization_status=$(echo "$notarization_result" | jq -r '.status')
    if [[ $notarization_status != "Accepted" ]]; then
        echo "## could not notarize $filepath"
        echo "$notarization_result"
        exit 1
    fi

    echo "## notarization was successful for $filepath"
}

# staple notarization ticket to package using notarytool
staplefile() {
    filepath=${1:?"need a filepath"}
    echo "## stapling ticket to $filepath"
    xcrun stapler staple "$filepath"
    if [[ $? != 0 ]]; then
        echo "## could not staple $filepath"
        exit 1
    fi
    echo "## successfully stapled ticket to $filepath"
}

# check that the digest GitHub recorded for the attached pkg is the local one
verify_remote_digest() {
    local remote
    remote=$(gh api "repos/${GH_REPO}/releases/tags/${RELEASE_TAG}" \
        --jq ".assets[] | select(.name == \"${PKG_NAME}\") | .digest // \"-\"")
    [[ "$remote" == "sha256:${PKG_SHA256}" ]] \
        || die "digest mismatch: release ${RELEASE_TAG} holds ${PKG_NAME} with digest '${remote}', the local package is sha256:${PKG_SHA256}"
    echo "verified: the ${PKG_NAME} on release ${RELEASE_TAG} is sha256:${PKG_SHA256}"
}

# upload the sidecar unless it is already on the release
upload_sidecar() {
    if [[ -n "$SIDECAR_REMOTE" ]]; then
        echo "${SIDECAR_NAME} already exists in release ${RELEASE_TAG}, skipping"
        return 0
    fi
    log_info "uploading ${SIDECAR_NAME} to release ${RELEASE_TAG}..."
    gh release upload "$RELEASE_TAG" "$SIDECAR_FILE" --repo "$GH_REPO" || die "upload of ${SIDECAR_NAME} failed, it is saved at ${SIDECAR_FILE}"
    echo "uploaded ${SIDECAR_NAME} to https://github.com/${GH_REPO}/releases/tag/${RELEASE_TAG}"
}

# read one value from a property list
plist_value() {
    /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null
}

# pkgbuild writes overwrite-permissions="true" into the PackageInfo of a
# component package. With it, Installer resets the owner and mode of folders
# that already exist to the ones in the payload, and the top entry of the
# payload is the install location itself (/usr/local/bin, /Applications). This
# sets it to false, so a folder that exists keeps its owner and mode. Only
# PackageInfo is rewritten, the payload is not touched.
keep_folder_permissions() {
    local pkg="$1"
    local expanded="${pkg}.expanded"
    local info="${expanded}/PackageInfo"

    rm -rf "$expanded"
    pkgutil --expand "$pkg" "$expanded" || die "could not expand ${pkg}"
    [[ -f "$info" ]] || die "no PackageInfo in ${pkg}"
    if grep -q 'overwrite-permissions=' "$info"; then
        sed 's/overwrite-permissions="[^"]*"/overwrite-permissions="false"/' "$info" > "${info}.new" || die "could not edit ${info}"
    else
        sed 's/<pkg-info /<pkg-info overwrite-permissions="false" /' "$info" > "${info}.new" || die "could not edit ${info}"
    fi
    mv "${info}.new" "$info" || die "could not replace ${info}"
    grep -q 'overwrite-permissions="false"' "$info" || die "could not set overwrite-permissions to false in ${info}"
    cat "$info"
    rm -f "$pkg"
    pkgutil --flatten "$expanded" "$pkg" || die "could not flatten ${expanded}"
    rm -rf "$expanded"
}

# list the payload of a component package and stop if it holds a path other
# than the allowed ones, or does not hold the required one
check_payload() {
    local pkg="$1" allowed="$2" required="$3"
    local files unexpected

    files=$(pkgutil --payload-files "$pkg") || die "could not list the payload of ${pkg}"
    echo "$files"
    unexpected=$(echo "$files" | grep -E -v "$allowed")
    [[ -z "$unexpected" ]] || die "the payload of ${pkg} holds files that must not be installed: ${unexpected}"
    echo "$files" | grep -q -x -F "$required" || die "${required} is missing from the payload of ${pkg}"
}

# check that a notarization ticket is stapled to an item and that Gatekeeper
# accepts it (the type is 'execute' for an app and 'install' for a pkg)
gatekeeper_check() {
    local type="$1" item="$2"

    xcrun stapler validate "$item" || die "no valid notarization ticket is stapled to ${item}"
    spctl -a -vv -t "$type" "$item" || die "Gatekeeper does not accept ${item}"
}

# Empty a working folder of everything a previous run left in it, whatever the
# files are called. Its .gitignore is kept: it is tracked, so that the folder
# exists in a clone. Only folders inside the folder of this script are
# accepted, and the run stops if anything is left in the folder afterwards.
clean_dir() {
    local dir="$1"
    local leftover

    [[ -n "$SCRIPTPATH" && "$dir" == "$SCRIPTPATH"/?* ]] || die "refusing to clean '${dir}', it is not inside ${SCRIPTPATH}"
    mkdir -p "$dir" || die "could not create ${dir}"
    find "$dir" -mindepth 1 -maxdepth 1 ! -name .gitignore -exec rm -rf {} +
    leftover=$(find "$dir" -mindepth 1 -maxdepth 1 ! -name .gitignore)
    [[ -z "$leftover" ]] || die "could not clean ${dir}, it still holds: ${leftover}"
    echo "cleaned ${dir}"
}

# ---------------------------------------------------------------------------
# arguments
# ---------------------------------------------------------------------------
BUILD_NUMBER="$1"
WB_RELEASE="$2"
if [[ -z "$BUILD_NUMBER" || -z "$WB_RELEASE" ]]; then
    echo "usage: bash $(basename "$0") <build_number> <workbench_release>    (eg: bash $(basename "$0") 669 v0.1.0)"
    exit 1
fi
[[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]] || die "build number must be numeric, got '${BUILD_NUMBER}'"

# the StackQL Workbench release, with or without the leading v
WB_RELEASE_RE='^v?([0-9]+\.[0-9]+\.[0-9]+)$'
[[ "$WB_RELEASE" =~ $WB_RELEASE_RE ]] || die "StackQL Workbench release must be a semver such as v0.1.0, got '${WB_RELEASE}'"
WB_RELEASE_VERSION="${BASH_REMATCH[1]}"
WB_TAG="v${WB_RELEASE_VERSION}"
WB_BASE_URL="https://github.com/${WB_REPO}/releases/download/${WB_TAG}"

# ---------------------------------------------------------------------------
# clean slate: remove everything a previous run left in bin/, downloads/,
# build/ and dist/
# ---------------------------------------------------------------------------
# This is the first thing a run does once its arguments are accepted, so a run
# that stops early cannot leave the files of an older run to be taken for its
# own. build/ is removed and the other folders are emptied. The config/ check
# makes sure this is the installer folder before anything is deleted from it.
[[ -f "$CONFIG_DIR/Distribution.xml" ]] || die "${CONFIG_DIR}/Distribution.xml not found, ${SCRIPTPATH} is not the installer folder (nothing was cleaned)"
log_info "cleaning bin/, downloads/, build/ and dist/..."
rm -rf "${SCRIPTPATH:?}/build" || die "could not remove ${BUILD_DIR}"
for d in "$BIN_DIR" "$DL_DIR" "$TARGET_DIR/archive" "$TARGET_DIR/package" "$TARGET_DIR/product"; do
    clean_dir "$d"
done
mkdir -p "$CLI_ROOT" "$WB_ROOT" "$COMPONENT_DIR" || die "could not create the folders under ${BUILD_DIR}"

# ---------------------------------------------------------------------------
# machine specific variables
# ---------------------------------------------------------------------------
if [[ -f "$SCRIPTPATH/vars.sh" ]]; then
    source "$SCRIPTPATH/vars.sh"
fi
for v in DEV_TEAM DEV_ACCOUNT APP_SIGNATURE INST_SIGNATURE KEYCHAIN_PASSWORD APPLE_APP_PASSWORD; do
    [[ -n "${!v}" ]] || die "${v} is not set, add it to ${SCRIPTPATH}/vars.sh (see vars.sh.example)"
done
app_signature="${APP_SIGNATURE}"
inst_signature="${INST_SIGNATURE}"

# ---------------------------------------------------------------------------
# preflight
# ---------------------------------------------------------------------------
for t in gh unzip lipo codesign pkgbuild xcrun security jq curl tar shasum file ditto productbuild pkgutil spctl; do
    command -v "$t" >/dev/null 2>&1 || die "required tool '${t}' not found on PATH"
done
[[ -x /usr/libexec/PlistBuddy ]] || die "/usr/libexec/PlistBuddy not found"
for f in "$CONFIG_DIR/component.plist" "$CONFIG_DIR/Distribution.xml"; do
    [[ -f "$f" ]] || die "${f} not found"
done
gh auth status >/dev/null 2>&1 || die "gh is not authenticated, run 'gh auth login'"

# the StackQL Workbench release must hold the app archive and its sha256
log_info "checking release ${WB_TAG} in ${WB_REPO}..."
WB_ASSETS=$(gh api "repos/${WB_REPO}/releases/tags/${WB_TAG}" --jq '.assets[].name' 2>&1) \
    || die "release ${WB_TAG} could not be read from ${WB_REPO}: ${WB_ASSETS}"
for a in "$WB_ARCHIVE_NAME" "${WB_ARCHIVE_NAME}.sha256"; do
    echo "$WB_ASSETS" | grep -q -x -F "$a" || die "${a} is not on release ${WB_TAG} of ${WB_REPO}"
done

log_info "unlocking keychain and storing notarization credentials..."
security unlock-keychain -p "$KEYCHAIN_PASSWORD" ~/Library/Keychains/login.keychain-db || die "could not unlock the login keychain"
xcrun notarytool store-credentials "$NOTARY_PROFILE" \
  --apple-id "$DEV_ACCOUNT" \
  --team-id "$DEV_TEAM" \
  --password "$APPLE_APP_PASSWORD" || die "could not store notarization credentials"

# ---------------------------------------------------------------------------
# step 1-2: locate the build workflow run and download the darwin artifacts
# ---------------------------------------------------------------------------
log_info "looking up build ${BUILD_NUMBER} in ${GH_REPO} (${GH_WORKFLOW})..."
RUN_INFO=$(gh run list --repo "$GH_REPO" --workflow "$GH_WORKFLOW" --limit "$GH_RUN_LOOKUP_LIMIT" \
    --json number,databaseId,headBranch,headSha,conclusion \
    --jq ".[] | select(.number == ${BUILD_NUMBER}) | \"\(.databaseId) \(.headBranch) \(.headSha[0:7]) \(.conclusion)\"")
[[ -n "$RUN_INFO" ]] || die "build ${BUILD_NUMBER} not found in the last ${GH_RUN_LOOKUP_LIMIT} runs of ${GH_WORKFLOW} in ${GH_REPO}"
RUN_ID=$(echo "$RUN_INFO" | head -n 1 | awk '{print $1}')
RUN_BRANCH=$(echo "$RUN_INFO" | head -n 1 | awk '{print $2}')
RUN_SHA=$(echo "$RUN_INFO" | head -n 1 | awk '{print $3}')
RUN_CONCLUSION=$(echo "$RUN_INFO" | head -n 1 | awk '{print $4}')
echo "build ${BUILD_NUMBER} = run ${RUN_ID} (branch ${RUN_BRANCH}, commit ${RUN_SHA}, conclusion ${RUN_CONCLUSION})"
if [[ "$RUN_CONCLUSION" != "success" ]]; then
    log_warn "run ${RUN_ID} conclusion is '${RUN_CONCLUSION}', continuing with whatever artifacts it produced"
fi

downloadArtifact "$ARTIFACT_ARM64"
downloadArtifact "$ARTIFACT_AMD64"

# ---------------------------------------------------------------------------
# step 3: extract the binaries, combine them and get the version
# ---------------------------------------------------------------------------
cd "$BIN_DIR" || die "could not cd to ${BIN_DIR}"

log_info "unzipping ARM build..."
unzip -o "${DL_DIR}/${ARTIFACT_ARM64}.zip" -d "$BIN_DIR" || die "could not unzip ${ARTIFACT_ARM64}.zip"
log_info "renaming ARM build..."
mv stackql stackql_arm64 || die "stackql binary not found in ${ARTIFACT_ARM64}.zip"

log_info "unzipping x64 build..."
unzip -o "${DL_DIR}/${ARTIFACT_AMD64}.zip" -d "$BIN_DIR" || die "could not unzip ${ARTIFACT_AMD64}.zip"
log_info "renaming x64 build..."
mv stackql stackql_amd64 || die "stackql binary not found in ${ARTIFACT_AMD64}.zip"

ls .

# combine
log_info "combining builds..."
lipo -create -output stackql stackql_amd64 stackql_arm64 || die "lipo failed"

# get version
log_info "getting version..."
chmod +x stackql
chmod 755 stackql
VERSION_OUTPUT=$(./stackql --version 2>&1)
echo "$VERSION_OUTPUT"
VERSION=$(echo "$VERSION_OUTPUT" | sed -n -E 's/.*v([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' | head -n 1)
[[ -n "$VERSION" ]] || die "could not parse a semver from the version output above"
VERSION_PATCH="${VERSION##*.}"
[[ "$VERSION_PATCH" == "$BUILD_NUMBER" ]] || die "version ${VERSION} does not match build number ${BUILD_NUMBER}, check the artifacts"
log_info "version ${VERSION}..."

# ---------------------------------------------------------------------------
# step 4-7: check the github release and whether the pkg asset already exists
# ---------------------------------------------------------------------------
RELEASE_TAG="v${VERSION}"
log_info "looking up release ${RELEASE_TAG} in ${GH_REPO}..."
RELEASE_ERR=$(gh release view "$RELEASE_TAG" --repo "$GH_REPO" --json tagName 2>&1 >/dev/null)
RELEASE_RC=$?
if [[ $RELEASE_RC -ne 0 ]]; then
    if echo "$RELEASE_ERR" | grep -qi "release not found"; then
        echo "Release ${VERSION} does not exist, please create it first"
        exit 1
    fi
    die "could not look up release ${RELEASE_TAG}: ${RELEASE_ERR}"
fi

# every attached asset with the sha256 digest GitHub recorded for its bytes ("-" if none)
RELEASE_ASSETS=$(gh api "repos/${GH_REPO}/releases/tags/${RELEASE_TAG}" \
    --jq '.assets[] | "\(.name) \(.digest // "-")"' 2>&1) \
    || die "could not list assets for release ${RELEASE_TAG}: ${RELEASE_ASSETS}"
PKG_REMOTE_DIGEST=$(echo "$RELEASE_ASSETS" | awk -v n="$PKG_NAME" '$1 == n {print $2}')
SIDECAR_REMOTE=$(echo "$RELEASE_ASSETS" | awk -v n="$SIDECAR_NAME" '$1 == n {print $1}')
if [[ -n "$PKG_REMOTE_DIGEST" ]]; then
    UPLOAD_PKG="false"
    echo "The ${PKG_NAME} asset already exists in release ${VERSION} (digest ${PKG_REMOTE_DIGEST}), the package will be saved locally for a manual update"
else
    UPLOAD_PKG="true"
    echo "${PKG_NAME} is not in release ${VERSION} yet, it will be uploaded after packaging"
fi

# ---------------------------------------------------------------------------
# step 7b: download StackQL Workbench, check it against its sha256 and unpack it
# ---------------------------------------------------------------------------
log_info "downloading ${WB_ARCHIVE_NAME} from ${WB_BASE_URL}..."
curl -fsSL --retry 3 -o "$WB_ARCHIVE" "${WB_BASE_URL}/${WB_ARCHIVE_NAME}" || die "could not download ${WB_ARCHIVE_NAME}"
curl -fsSL --retry 3 -o "$WB_SIDECAR" "${WB_BASE_URL}/${WB_ARCHIVE_NAME}.sha256" || die "could not download ${WB_ARCHIVE_NAME}.sha256"
echo "downloaded ${WB_ARCHIVE} ($(du -h "$WB_ARCHIVE" | cut -f1))"

# the sidecar must name the archive, so that the archive is the file that is checked
read -r WB_SHA256 WB_SHA_NAME < "$WB_SIDECAR"
WB_SHA_NAME="${WB_SHA_NAME#\*}"
[[ "$WB_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "unexpected sha256 in ${WB_SIDECAR}"
[[ "$WB_SHA_NAME" == "$WB_ARCHIVE_NAME" ]] || die "${WB_SIDECAR} names '${WB_SHA_NAME}', expected ${WB_ARCHIVE_NAME}"
log_info "checking the sha256 of ${WB_ARCHIVE_NAME}..."
( cd "$DL_DIR" && shasum -a 256 -c "${WB_ARCHIVE_NAME}.sha256" ) || die "${WB_ARCHIVE_NAME} does not match its sha256"

# tar keeps the links and permissions inside the bundle. The folder it is
# unpacked to is the payload folder of the app package, so it must hold the
# app and nothing else.
log_info "unpacking ${WB_ARCHIVE_NAME}..."
tar -xzf "$WB_ARCHIVE" -C "$WB_ROOT" || die "could not unpack ${WB_ARCHIVE_NAME}"
[[ "$(ls -A "$WB_ROOT")" == "$WB_APP_NAME" ]] || die "expected only '${WB_APP_NAME}' in ${WB_ARCHIVE_NAME}, got: $(ls -A "$WB_ROOT")"
[[ -d "$WB_APP" && ! -L "$WB_APP" ]] || die "${WB_APP} is not a folder"

WB_PLIST="${WB_APP}/Contents/Info.plist"
[[ -f "$WB_PLIST" ]] || die "${WB_PLIST} not found"
WB_FOUND_ID=$(plist_value "$WB_PLIST" CFBundleIdentifier)
WB_VERSION=$(plist_value "$WB_PLIST" CFBundleShortVersionString)
WB_EXE=$(plist_value "$WB_PLIST" CFBundleExecutable)
WB_MIN_MACOS=$(plist_value "$WB_PLIST" LSMinimumSystemVersion)
WB_MIN_MACOS_RE='^[0-9]+(\.[0-9]+){0,2}$'
[[ "$WB_FOUND_ID" == "$WB_BUNDLE_ID" ]] || die "the bundle id of ${WB_APP_NAME} is '${WB_FOUND_ID}', expected ${WB_BUNDLE_ID}"
[[ "$WB_VERSION" == "$WB_RELEASE_VERSION" ]] || die "${WB_APP_NAME} is version '${WB_VERSION}' (CFBundleShortVersionString), expected ${WB_RELEASE_VERSION} for release ${WB_TAG}"
[[ "$WB_MIN_MACOS" =~ $WB_MIN_MACOS_RE ]] || die "unexpected LSMinimumSystemVersion '${WB_MIN_MACOS}' in ${WB_PLIST}"
[[ -n "$WB_EXE" && -f "${WB_APP}/Contents/MacOS/${WB_EXE}" ]] || die "the executable of ${WB_APP_NAME} was not found"

# the pkg is for both architectures, so the app must be too
WB_ARCHS=$(lipo -archs "${WB_APP}/Contents/MacOS/${WB_EXE}") || die "could not read the architectures of ${WB_APP_NAME}"
[[ "$WB_ARCHS" == *x86_64* && "$WB_ARCHS" == *arm64* ]] || die "${WB_APP_NAME} is not universal, its executable holds: ${WB_ARCHS}"

# the bundle is signed as a single item in step 8, so its main executable must
# be the only code in it
WB_OTHER_CODE=$(find "$WB_APP" -type f ! -path "${WB_APP}/Contents/MacOS/${WB_EXE}" -exec file {} + | grep 'Mach-O')
[[ -z "$WB_OTHER_CODE" ]] || die "${WB_APP_NAME} holds code other than its main executable, sign that first in step 8: ${WB_OTHER_CODE}"

echo "${WB_APP_NAME} ${WB_VERSION} (${WB_ARCHS}), needs macOS ${WB_MIN_MACOS} or later"

# ---------------------------------------------------------------------------
# step 8: sign the binary and the app, build the two component packages,
# combine them into one product archive (the pkg), then notarize and staple it
# ---------------------------------------------------------------------------
# sign binary
log_info "signing binary..."
codesign --options=runtime -s "$app_signature" --timestamp stackql || die "codesign failed"

# verify signature
log_info "verifying signature..."
codesign -dv --verbose=4 stackql
codesign --verify --verbose stackql || die "signature verification failed"

# clean bin dir
log_info "cleaning bin/ directory..."
rm -f "$BIN_DIR"/stackql_amd64
rm -f "$BIN_DIR"/stackql_arm64

cd "$SCRIPTPATH" || die "could not cd to ${SCRIPTPATH}"

# sign the app, replacing the ad hoc signature it was built with
log_info "signing ${WB_APP_NAME}..."
codesign --force --options=runtime --timestamp -s "$app_signature" "$WB_APP" || die "codesign of ${WB_APP_NAME} failed"

# verify signature
log_info "verifying the signature of ${WB_APP_NAME}..."
codesign -dv --verbose=4 "$WB_APP"
codesign --verify --deep --strict --verbose=2 "$WB_APP" || die "signature verification of ${WB_APP_NAME} failed"

# Notarize the app and staple its ticket before it goes into the package. A
# ticket cannot be stapled to an app that is already inside a pkg, and without
# one the installed app only passes Gatekeeper after a lookup over the network.
log_info "notarizing ${WB_APP_NAME}..."
WB_ZIP="${BUILD_DIR}/stackql-workbench.zip"
ditto -c -k --keepParent "$WB_APP" "$WB_ZIP" || die "could not zip ${WB_APP_NAME} for notarization"
notarizefile "$WB_ZIP" "$WB_BUNDLE_ID"
rm -f "$WB_ZIP"

log_info "stapling ticket to ${WB_APP_NAME}..."
staplefile "$WB_APP"
gatekeeper_check execute "$WB_APP"

# Create the stackql package from a folder that holds only the binary. bin/
# also holds .gitignore, which must not be installed.
log_info "creating the stackql package..."
cp "$BIN_DIR/stackql" "$CLI_ROOT/stackql" || die "could not copy the stackql binary to ${CLI_ROOT}"
chmod 755 "$CLI_ROOT/stackql"
codesign --verify --strict "$CLI_ROOT/stackql" || die "the stackql binary in ${CLI_ROOT} has no valid signature"
pkgbuild --identifier "$CLI_PKG_ID" \
--version "${VERSION}" \
--install-location /usr/local/bin \
--root "$CLI_ROOT" \
"$CLI_PKG" || die "pkgbuild failed"
keep_folder_permissions "$CLI_PKG"
check_payload "$CLI_PKG" "$CLI_PAYLOAD" "./stackql"

# Create the app package. The component plist sets BundleIsRelocatable to
# false, so Installer puts the app in /Applications and not where it finds
# another copy of it (the copy in build/ on this machine, for one).
log_info "creating the ${WB_APP_NAME} package..."
pkgbuild --identifier "$WB_PKG_ID" \
--version "${WB_VERSION}" \
--install-location /Applications \
--component-plist "$CONFIG_DIR/component.plist" \
--root "$WB_ROOT" \
"$WB_PKG" || die "pkgbuild of the ${WB_APP_NAME} package failed"
keep_folder_permissions "$WB_PKG"
check_payload "$WB_PKG" "$WB_PAYLOAD" "./${WB_APP_NAME}/Contents/MacOS/${WB_EXE}"

# Combine the two packages into one signed product archive. The distribution
# file installs the app only on a macOS it can run on.
log_info "creating package..."
sed "s/__WORKBENCH_MIN_MACOS__/${WB_MIN_MACOS}/g" "$CONFIG_DIR/Distribution.xml" > "$BUILD_DIR/Distribution.xml" || die "could not write ${BUILD_DIR}/Distribution.xml"
grep -q "'${WB_MIN_MACOS}'" "$BUILD_DIR/Distribution.xml" || die "the macOS version placeholder was not found in ${CONFIG_DIR}/Distribution.xml"
# the keychain may have locked again while the app was being notarized
security unlock-keychain -p "$KEYCHAIN_PASSWORD" ~/Library/Keychains/login.keychain-db || die "could not unlock the login keychain"
productbuild --distribution "$BUILD_DIR/Distribution.xml" \
--package-path "$COMPONENT_DIR" \
--sign "$inst_signature" \
--timestamp \
"$PKG_FILE" || die "productbuild failed"

# check the product archive: it is signed, and neither package in it resets
# the owner and mode of folders that already exist
log_info "checking package..."
pkgutil --check-signature "$PKG_FILE" || die "${PKG_FILE} has no valid signature"
PRODUCT_DIR="${BUILD_DIR}/product"
pkgutil --expand "$PKG_FILE" "$PRODUCT_DIR" || die "could not expand ${PKG_FILE}"
cat "$PRODUCT_DIR/Distribution"
find "$PRODUCT_DIR" -name PackageInfo -exec grep -H -o 'overwrite-permissions="[^"]*"' {} +
PRODUCT_RESETS=$(find "$PRODUCT_DIR" -name PackageInfo -exec grep -l 'overwrite-permissions="true"' {} +)
[[ -z "$PRODUCT_RESETS" ]] || die "overwrite-permissions is true in ${PRODUCT_RESETS}"
PRODUCT_KEEPS=$(find "$PRODUCT_DIR" -name PackageInfo -exec grep -l 'overwrite-permissions="false"' {} + | wc -l)
[[ "$PRODUCT_KEEPS" -eq 2 ]] || log_warn "expected 2 packages with overwrite-permissions false in ${PKG_FILE}, found ${PRODUCT_KEEPS}"
pkgutil --payload-files "$PKG_FILE" || log_warn "could not list the payload of ${PKG_FILE}"

# notarize package
log_info "notarizing package..."
notarizefile "$PKG_FILE" "com.stackql.pkg"

# staple ticket
log_info "stapling ticket..."
staplefile "$PKG_FILE"
gatekeeper_check install "$PKG_FILE"

# create versioned package
log_info "creating versioned package..."
cp "$PKG_FILE" "${TARGET_DIR}/package/stackql_${VERSION}_darwin_multiarch.pkg"

# ---------------------------------------------------------------------------
# step 8b: compute the SHA-256 sidecar of the stapled package
# ---------------------------------------------------------------------------
# Computed after stapling, since stapling changes the pkg bytes. sha256sum
# format (lowercase hex, two spaces, bare filename) so 'shasum -c' and
# 'sha256sum -c' both accept it, matching the .mcpb.sha256 sidecars.
log_info "computing the sha256 of ${PKG_NAME}..."
( cd "$(dirname "$PKG_FILE")" && shasum -a 256 "$PKG_NAME" > "$SIDECAR_NAME" ) || die "could not compute the sha256 of ${PKG_FILE}"
PKG_SHA256=$(awk '{print $1}' "$SIDECAR_FILE")
[[ "$PKG_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "unexpected sha256 output in ${SIDECAR_FILE}"
cat "$SIDECAR_FILE"

# ---------------------------------------------------------------------------
# step 9: upload the pkg and its sidecar to the release (the pkg is skipped if
# the asset already exists), then verify the digest GitHub recorded for the
# attached bytes. The sidecar is only published when the attached pkg is
# byte-identical to the local one, so it never describes other bytes.
# ---------------------------------------------------------------------------
if [[ "$UPLOAD_PKG" == "true" ]]; then
    log_info "uploading ${PKG_NAME} to release ${RELEASE_TAG}..."
    gh release upload "$RELEASE_TAG" "$PKG_FILE" --repo "$GH_REPO" || die "upload failed, the package is saved at ${PKG_FILE}"
    echo "uploaded ${PKG_NAME} to https://github.com/${GH_REPO}/releases/tag/${RELEASE_TAG}"
    verify_remote_digest
    upload_sidecar
elif [[ "$PKG_REMOTE_DIGEST" == "sha256:${PKG_SHA256}" ]]; then
    log_info "skipping upload, ${PKG_NAME} already exists in release ${RELEASE_TAG} and is byte-identical to the local package"
    upload_sidecar
else
    log_info "skipping upload, ${PKG_NAME} already exists in release ${RELEASE_TAG}"
    echo "package saved at ${PKG_FILE} for a manual update"
    log_warn "the attached ${PKG_NAME} has digest '${PKG_REMOTE_DIGEST}' but the local package is sha256:${PKG_SHA256}; not uploading ${SIDECAR_NAME} since it would not describe the attached bytes. Delete the asset from the release and re-run to replace it."
fi

log_info "DONE!!!"
