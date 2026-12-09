#!/usr/bin/env bash
set -euo pipefail

#
# Nexus Droid — release build & atomic installer
#
# Builds the native SwiftUI app and companion CLI for Apple Silicon, assembles
# `dist/Nexus Droid.app`, signs it inside-out (embedded CLI → main GUI binary →
# outer bundle, never the deprecated deep-signing shortcut), writes provenance
# plus SHA-256 checksums, verifies signature and checksums, then atomically
# installs to /Applications.
#
# Release checklist coverage:
#   RELEASE-P0-03  build provenance + SHA-256 checksums, verified before install
#   RELEASE-P1-04  inside-out signing without the deprecated deep flag
#   RELEASE-P2-01  --release-sign enables the Hardened Runtime and requires a
#                  non-adhoc Developer ID / local development certificate
#   RELEASE-P3-01  the ~/.local/bin symlink never clobbers a real file unless
#                  --force-cli-link is passed
#
# Unlike Nexus Menu Bar (LSUIElement=true), Nexus Droid is a full workstation
# app: it appears in the Dock and App Switcher, with an optional Menu Bar Extra.
#

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

APP_NAME="Nexus Droid"
BUNDLE_NAME="${APP_NAME}.app"
EXECUTABLE_NAME="NexusDroid"
CLI_EXECUTABLE_NAME="nexus-droid"
BUNDLE_ID="dev.nexus.droid"
CLI_BUNDLE_ID="dev.nexus.droid.cli"
SHORT_VERSION="${NEXUS_VERSION:-0.1.2}"
BUILD_VERSION="${NEXUS_BUILD:-1}"
ICON_NAME="NexusDroid"
ARCH="arm64"

INSTALL_TO_APPLICATIONS=1
RELEASE_SIGN=0
FORCE_CLI_LINK=0

usage() {
    cat <<EOF
Usage: ${0##*/} [options]

  --no-install        Assemble, sign and checksum into dist/ only.
  --release-sign      Enable the Hardened Runtime (--options runtime) and require
                      a non-adhoc Developer ID / local development certificate.
                      Fails cleanly when no such certificate is available.
  --force-cli-link    Replace ~/.local/bin/${CLI_EXECUTABLE_NAME} even when it is
                      a real file rather than a symlink.
  --version=X.Y.Z     Override CFBundleShortVersionString (default: ${SHORT_VERSION}).
  --build=N           Override CFBundleVersion (default: ${BUILD_VERSION}).
  -h, --help          Show this help.

Environment:
  NEXUS_VERSION, NEXUS_BUILD    Version / build defaults.
  NEXUS_SIGNING_IDENTITY        Preferred codesigning identity (name or SHA-1).
  CODESIGN_IDENTITY             Fallback codesigning identity.
  NEXUS_GIT_COMMIT, GITHUB_SHA  Exact build revision for exported trees without
                                .git (CI fresh copies); recorded in PROVENANCE.json.
EOF
}

for arg in "$@"; do
    case "${arg}" in
        --no-install)
            INSTALL_TO_APPLICATIONS=0
            ;;
        --release-sign)
            RELEASE_SIGN=1
            ;;
        --force-cli-link)
            FORCE_CLI_LINK=1
            ;;
        --version=*)
            SHORT_VERSION="${arg#--version=}"
            ;;
        --build=*)
            BUILD_VERSION="${arg#--build=}"
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: unknown argument '${arg}'" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [[ -z "${SHORT_VERSION}" ]]; then
    echo "Error: --version must not be empty." >&2
    exit 2
fi
if [[ -z "${BUILD_VERSION}" ]]; then
    echo "Error: --build must not be empty." >&2
    exit 2
fi

ICNS_PATH="${REPO_ROOT}/assets/${ICON_NAME}.icns"
DIST_DIR="${REPO_ROOT}/dist"
DIST_APP="${DIST_DIR}/${BUNDLE_NAME}"
PROVENANCE_JSON="${DIST_DIR}/PROVENANCE.json"
SHA256SUMS="${DIST_DIR}/SHA256SUMS.txt"
INSTALL_DIR="/Applications"
INSTALL_APP="${INSTALL_DIR}/${BUNDLE_NAME}"
LOCAL_BIN_DIR="${HOME}/.local/bin"
APP_BIN="${DIST_APP}/Contents/MacOS/${EXECUTABLE_NAME}"
CLI_BIN="${DIST_APP}/Contents/Resources/bin/${CLI_EXECUTABLE_NAME}"
EMBEDDED_PROVENANCE="${DIST_APP}/Contents/Resources/PROVENANCE.json"

# ---------------------------------------------------------------------------
# Code-signing identity resolution
# ---------------------------------------------------------------------------

IDENTITIES_RAW="$(security find-identity -v -p codesigning 2>/dev/null || true)"

identity_names() {
    printf '%s\n' "${IDENTITIES_RAW}" | sed -n 's/^.*"\([^"]*\)".*$/\1/p'
}

pick_identity() {
    local needle="$1"
    identity_names | grep -m1 -F -- "${needle}" || true
}

identity_is_available() {
    local wanted="$1"
    local fingerprints
    if [[ "${wanted}" == "-" ]]; then
        return 0
    fi
    if identity_names | grep -Fx -- "${wanted}" >/dev/null; then
        return 0
    fi
    # `codesign` also accepts the SHA-1 fingerprint printed by `security`.
    fingerprints="$(printf '%s\n' "${IDENTITIES_RAW}" \
        | sed -n 's/^[[:space:]]*[0-9]*) \([0-9A-Fa-f]\{40\}\).*$/\1/p')"
    printf '%s\n' "${fingerprints}" | grep -Fix -- "${wanted}" >/dev/null
}

SIGNING_IDENTITY=""
if [[ -n "${NEXUS_SIGNING_IDENTITY:-}" ]]; then
    SIGNING_IDENTITY="${NEXUS_SIGNING_IDENTITY}"
elif [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
    SIGNING_IDENTITY="${CODESIGN_IDENTITY}"
fi

if [[ "${RELEASE_SIGN}" -eq 1 ]]; then
    if [[ -z "${SIGNING_IDENTITY}" ]]; then
        SIGNING_IDENTITY="$(pick_identity "Developer ID Application:")"
        if [[ -z "${SIGNING_IDENTITY}" ]]; then
            SIGNING_IDENTITY="$(pick_identity "Local Development")"
        fi
        if [[ -z "${SIGNING_IDENTITY}" ]]; then
            SIGNING_IDENTITY="$(pick_identity "Apple Development:")"
        fi
    fi
    if [[ -z "${SIGNING_IDENTITY}" || "${SIGNING_IDENTITY}" == "-" ]]; then
        cat >&2 <<'EOF'
Error: --release-sign requires a non-adhoc signing certificate.

Install a "Developer ID Application: ..." certificate (or a local
"<Name> Local Development" certificate) in the login keychain, or pass the
identity explicitly:

    NEXUS_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
        ./scripts/build-and-install.sh --release-sign

Ad-hoc signing ("-") cannot be combined with the Hardened Runtime.
EOF
        security find-identity -v -p codesigning >&2 2>/dev/null || true
        exit 1
    fi
    RUNTIME_FLAGS="--options runtime"
    HARDENED_RUNTIME="true"
else
    if [[ -z "${SIGNING_IDENTITY}" ]]; then
        SIGNING_IDENTITY="$(pick_identity "Nexus Local Development")"
    fi
    if [[ -z "${SIGNING_IDENTITY}" ]]; then
        SIGNING_IDENTITY="-"
    fi
    RUNTIME_FLAGS=""
    HARDENED_RUNTIME="false"
fi

if ! identity_is_available "${SIGNING_IDENTITY}"; then
    echo "Error: signing identity '${SIGNING_IDENTITY}' is not available in the keychain." >&2
    echo "Available code-signing identities:" >&2
    printf '%s\n' "${IDENTITIES_RAW}" >&2
    exit 1
fi

# Resolve truthful signing_mode for PROVENANCE.json (never misrepresent ad-hoc
# or local development signatures as Developer ID or Apple notarization).
RESOLVED_IDENTITY_LABEL="${SIGNING_IDENTITY}"
if [[ "${SIGNING_IDENTITY}" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    MATCHED_LINE="$(printf '%s\n' "${IDENTITIES_RAW}" | grep -im1 -F -- "${SIGNING_IDENTITY}" || true)"
    MATCHED_NAME="$(printf '%s\n' "${MATCHED_LINE}" | sed -n 's/^.*"\([^"]*\)".*$/\1/p')"
    if [[ -n "${MATCHED_NAME}" ]]; then
        RESOLVED_IDENTITY_LABEL="${MATCHED_NAME}"
    fi
fi

if [[ "${SIGNING_IDENTITY}" == "-" ]]; then
    SIGNING_MODE="ad-hoc"
elif [[ "${RESOLVED_IDENTITY_LABEL}" == "Developer ID Application:"* ]]; then
    SIGNING_MODE="developer-id"
else
    SIGNING_MODE="local-development"
fi
NOTARIZED="false"

# ---------------------------------------------------------------------------
# Build provenance
# ---------------------------------------------------------------------------

# A real git worktree always wins: HEAD is the authoritative build revision and
# dirtiness comes from `git status --porcelain`. Exported source trees (CI
# `git archive` / tarball / fresh-copy builds) have no `.git`, so the caller
# supplies the exact revision through NEXUS_GIT_COMMIT or GITHUB_SHA instead of
# silently recording "uncommitted". Environment-supplied revisions are clean by
# contract. "uncommitted" is only used when neither source exists.

normalize_commit_revision() {
    local raw="${1//[[:space:]]/}"
    if [[ "${raw}" =~ ^[0-9A-Fa-f]{7,40}$ ]]; then
        printf '%s' "${raw}"
        return 0
    fi
    # Also accept an explicit ref/tag name so exported builds can record one.
    if [[ "${raw}" =~ ^[A-Za-z0-9][A-Za-z0-9._/+:@-]*$ ]]; then
        printf '%s' "${raw}"
        return 0
    fi
    return 1
}

GIT_COMMIT=""
GIT_DIRTY="false"
PROVENANCE_COMMIT_SOURCE=""

if [[ -e "${REPO_ROOT}/.git" ]] \
    && REPO_HEAD="$(git -C "${REPO_ROOT}" rev-parse --verify HEAD 2>/dev/null)" \
    && [[ "${REPO_HEAD}" =~ ^[0-9A-Fa-f]{7,40}$ ]]; then
    GIT_COMMIT="${REPO_HEAD}"
    PROVENANCE_COMMIT_SOURCE="git-worktree"
    if [[ -n "$(git -C "${REPO_ROOT}" status --porcelain 2>/dev/null || true)" ]]; then
        GIT_DIRTY="true"
    else
        GIT_DIRTY="false"
    fi
else
    ENV_COMMIT="${NEXUS_GIT_COMMIT:-${GITHUB_SHA:-}}"
    if [[ -n "${ENV_COMMIT}" ]]; then
        if ! GIT_COMMIT="$(normalize_commit_revision "${ENV_COMMIT}")"; then
            echo "Error: NEXUS_GIT_COMMIT/GITHUB_SHA '${ENV_COMMIT}' is neither a 7-40 hex commit SHA nor a valid ref name." >&2
            exit 2
        fi
        if [[ "${GIT_COMMIT}" == "uncommitted" ]]; then
            echo "Error: NEXUS_GIT_COMMIT/GITHUB_SHA must identify a concrete revision, not 'uncommitted'." >&2
            exit 2
        fi
        GIT_DIRTY="false"
        PROVENANCE_COMMIT_SOURCE="environment"
    else
        GIT_COMMIT="uncommitted"
        GIT_DIRTY="false"
        PROVENANCE_COMMIT_SOURCE="none"
        echo "Warning: ${REPO_ROOT} is not a git worktree and NEXUS_GIT_COMMIT/GITHUB_SHA is unset; PROVENANCE.json will record git_commit=\"uncommitted\"." >&2
    fi
fi
BUILT_AT_UTC="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

# Render a PROVENANCE.json from the current on-disk bundle bytes.
#
# scope=full     → dist/PROVENANCE.json, with the SHA-256 of both binaries.
# scope=embedded → Contents/Resources/PROVENANCE.json. The main executable's
#                  hash is deliberately excluded there: the outer bundle's
#                  resource seal is embedded in the main executable's own
#                  signature, so sealing the executable's hash inside the
#                  bundle it hashes is self-referential (no fixed point).
#                  The authoritative full hash map lives in dist/.
render_provenance_json() {
    local output="$1" scope="$2"
    ND_OUTPUT="${output}" \
    ND_SCOPE="${scope}" \
    ND_VERSION="${SHORT_VERSION}" \
    ND_BUILD="${BUILD_VERSION}" \
    ND_GIT_COMMIT="${GIT_COMMIT}" \
    ND_GIT_DIRTY="${GIT_DIRTY}" \
    ND_BUILT_AT="${BUILT_AT_UTC}" \
    ND_ARCH="${ARCH}" \
    ND_SIGNING_IDENTITY="${SIGNING_IDENTITY}" \
    ND_SIGNING_MODE="${SIGNING_MODE}" \
    ND_HARDENED_RUNTIME="${HARDENED_RUNTIME}" \
    ND_NOTARIZED="${NOTARIZED}" \
    ND_COMMIT_SOURCE="${PROVENANCE_COMMIT_SOURCE}" \
    ND_MAIN_REL="Contents/MacOS/${EXECUTABLE_NAME}" \
    ND_CLI_REL="Contents/Resources/bin/${CLI_EXECUTABLE_NAME}" \
    python3 - "${DIST_APP}" <<'PY'
import hashlib
import json
import os
import sys

out_path = os.environ["ND_OUTPUT"]
app_root = sys.argv[1]
scope = os.environ["ND_SCOPE"]


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


main_rel = os.environ["ND_MAIN_REL"]
cli_rel = os.environ["ND_CLI_REL"]

document = {
    "version": os.environ["ND_VERSION"],
    "build": os.environ["ND_BUILD"],
    "git_commit": os.environ["ND_GIT_COMMIT"],
    "git_dirty": os.environ["ND_GIT_DIRTY"] == "true",
    "git_commit_source": os.environ["ND_COMMIT_SOURCE"],
    "built_at_utc": os.environ["ND_BUILT_AT"],
    "arch": os.environ["ND_ARCH"],
    "signing_identity": os.environ["ND_SIGNING_IDENTITY"],
    "signing_mode": os.environ["ND_SIGNING_MODE"],
    "hardened_runtime": os.environ["ND_HARDENED_RUNTIME"] == "true",
    "notarized": os.environ["ND_NOTARIZED"] == "true",
    "sha256": {cli_rel: sha256(os.path.join(app_root, cli_rel))},
}

if scope == "full":
    document["sha256"][main_rel] = sha256(os.path.join(app_root, main_rel))
else:
    document["sha256_excluded"] = {
        main_rel: "Self-referential under the codesign resource seal; see dist/PROVENANCE.json."
    }

with open(out_path, "w", encoding="utf-8") as handle:
    json.dump(document, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY
}

echo "==> [1/8] Generating app icon (if missing)..."
if [[ ! -s "${ICNS_PATH}" ]]; then
    python3 "${SCRIPT_DIR}/generate-icon.py"
fi

echo "==> [2/8] Building ${EXECUTABLE_NAME} and ${CLI_EXECUTABLE_NAME} (release, ${ARCH})..."
cd "${REPO_ROOT}"
swift build -c release --arch "${ARCH}" --product "${EXECUTABLE_NAME}"
swift build -c release --arch "${ARCH}" --product "${CLI_EXECUTABLE_NAME}"
BIN_DIR="$(swift build -c release --arch "${ARCH}" --show-bin-path)"
BUILT_BINARY="${BIN_DIR}/${EXECUTABLE_NAME}"
BUILT_CLI_BINARY="${BIN_DIR}/${CLI_EXECUTABLE_NAME}"

if [[ ! -x "${BUILT_BINARY}" ]]; then
    echo "Error: Built app executable not found at ${BUILT_BINARY}" >&2
    exit 1
fi
if [[ ! -x "${BUILT_CLI_BINARY}" ]]; then
    echo "Error: Built CLI executable not found at ${BUILT_CLI_BINARY}" >&2
    exit 1
fi

echo "==> [3/8] Assembling ${DIST_APP}..."
rm -rf "${DIST_APP}"
rm -f "${PROVENANCE_JSON}" "${SHA256SUMS}"
mkdir -p "${DIST_APP}/Contents/MacOS" "${DIST_APP}/Contents/Resources/bin"

cp -p "${BUILT_BINARY}" "${APP_BIN}"
chmod +x "${APP_BIN}"

cp -p "${BUILT_CLI_BINARY}" "${CLI_BIN}"
chmod +x "${CLI_BIN}"

cp -p "${ICNS_PATH}" "${DIST_APP}/Contents/Resources/${ICON_NAME}.icns"

cat > "${DIST_APP}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleExecutable</key>
    <string>${EXECUTABLE_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>${ICON_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${SHORT_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_VERSION}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.developer-tools</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <!-- Full workstation app: visible in Dock + App Switcher. The optional
         Menu Bar Extra is created programmatically by the SwiftUI app. -->
    <key>LSUIElement</key>
    <false/>
    <key>NSAppleEventsUsageDescription</key>
    <string>Nexus Droid may use Apple Events only when you explicitly ask it to open Android Studio or reveal files in Finder.</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 Nexus. All rights reserved.</string>
</dict>
</plist>
EOF

echo "    Signing identity: ${SIGNING_IDENTITY} (mode: ${SIGNING_MODE}, hardened runtime: ${HARDENED_RUNTIME}, notarized: ${NOTARIZED})"
echo "    Provenance commit: ${GIT_COMMIT} (source: ${PROVENANCE_COMMIT_SOURCE}, dirty: ${GIT_DIRTY})"

echo "==> [4/8] Signing embedded CLI (identifier ${CLI_BUNDLE_ID})..."
# shellcheck disable=SC2086  # RUNTIME_FLAGS intentionally word-splits.
codesign --force --identifier "${CLI_BUNDLE_ID}" ${RUNTIME_FLAGS} \
    --sign "${SIGNING_IDENTITY}" "${CLI_BIN}"

echo "==> [5/8] Signing main GUI binary (identifier ${BUNDLE_ID})..."
# shellcheck disable=SC2086
codesign --force --identifier "${BUNDLE_ID}" ${RUNTIME_FLAGS} \
    --sign "${SIGNING_IDENTITY}" "${APP_BIN}"

echo "==> [6/8] Sealing provenance and signing the outer bundle (inside-out)..."
# The embedded copy is written before the outer signature so the seal covers it.
# It carries metadata plus the (stable) CLI hash; the main executable's hash is
# published in dist/PROVENANCE.json after signing, because sealing it inside
# the bundle it describes has no fixed point under the codesign resource seal.
render_provenance_json "${EMBEDDED_PROVENANCE}" embedded
# shellcheck disable=SC2086
codesign --force ${RUNTIME_FLAGS} --sign "${SIGNING_IDENTITY}" "${DIST_APP}"

echo "    Verifying signatures (strict)..."
codesign --verify --strict --verbose=2 "${CLI_BIN}"
codesign --verify --strict --verbose=2 "${DIST_APP}"

echo "==> [7/8] Writing SHA-256 checksums and verifying the bundle..."
render_provenance_json "${PROVENANCE_JSON}" full

(
    cd "${DIST_APP}"
    shasum -a 256 \
        "Contents/MacOS/${EXECUTABLE_NAME}" \
        "Contents/Resources/bin/${CLI_EXECUTABLE_NAME}" \
        "Contents/Info.plist" \
        "Contents/Resources/${ICON_NAME}.icns"
) > "${SHA256SUMS}"

( cd "${DIST_APP}" && shasum -a 256 -c "${SHA256SUMS}" )

if [[ "${INSTALL_TO_APPLICATIONS}" -eq 0 ]]; then
    echo "==> Done! Assembled, signed and checksummed bundle (--no-install): ${DIST_APP}"
    echo "    Version ${SHORT_VERSION} (${BUILD_VERSION}), hardened runtime: ${HARDENED_RUNTIME}"
    echo "    SHA256SUMS: ${SHA256SUMS}"
    echo "    PROVENANCE: ${PROVENANCE_JSON}"
    exit 0
fi

echo "==> [8/8] Atomically installing to ${INSTALL_APP}..."
STAGING_APP="${INSTALL_DIR}/.${BUNDLE_NAME}.staging.$$"
BACKUP_APP="${INSTALL_DIR}/.${BUNDLE_NAME}.backup.$$"
CLI_LINK_TMP=""

cleanup_staging() {
    rm -rf "${STAGING_APP}" 2>/dev/null || true
    if [[ -n "${CLI_LINK_TMP}" ]]; then
        rm -f "${CLI_LINK_TMP}" 2>/dev/null || true
    fi
}
trap cleanup_staging EXIT

ditto "${DIST_APP}" "${STAGING_APP}"
codesign --verify --strict --verbose=2 "${STAGING_APP}"
( cd "${STAGING_APP}" && shasum -a 256 -c "${SHA256SUMS}" )

if [[ -e "${INSTALL_APP}" ]]; then
    mv "${INSTALL_APP}" "${BACKUP_APP}"
    if mv "${STAGING_APP}" "${INSTALL_APP}"; then
        rm -rf "${BACKUP_APP}"
    else
        echo "Error: Swap failed, restoring previous installation..." >&2
        mv "${BACKUP_APP}" "${INSTALL_APP}" || true
        exit 1
    fi
else
    mv "${STAGING_APP}" "${INSTALL_APP}"
fi

codesign --verify --strict --verbose=2 "${INSTALL_APP}"

echo "    Atomically symlinking ${CLI_EXECUTABLE_NAME} into ${LOCAL_BIN_DIR}..."
mkdir -p "${LOCAL_BIN_DIR}"
CLI_TARGET="${INSTALL_APP}/Contents/Resources/bin/${CLI_EXECUTABLE_NAME}"
CLI_LINK="${LOCAL_BIN_DIR}/${CLI_EXECUTABLE_NAME}"

# Never clobber a real file: a non-symlink at this path may be a user's own
# script or a copy. Require --force-cli-link to replace it (RELEASE-P3-01).
if [[ -e "${CLI_LINK}" && ! -L "${CLI_LINK}" ]]; then
    if [[ "${FORCE_CLI_LINK}" -eq 1 ]]; then
        echo "    Replacing non-symlink CLI path (--force-cli-link): ${CLI_LINK}"
        rm -f "${CLI_LINK}"
    else
        echo "Error: ${CLI_LINK} exists and is not a symlink; refusing to overwrite it." >&2
        echo "       Re-run with --force-cli-link to replace it." >&2
        exit 1
    fi
fi

CLI_LINK_TMP="${LOCAL_BIN_DIR}/.${CLI_EXECUTABLE_NAME}.link.$$"
ln -s "${CLI_TARGET}" "${CLI_LINK_TMP}"
mv -f "${CLI_LINK_TMP}" "${CLI_LINK}"
CLI_LINK_TMP=""

echo "==> Done! Installed and verified: ${INSTALL_APP}"
echo "    CLI symlink: ${CLI_LINK} -> ${CLI_TARGET}"
echo "    Version ${SHORT_VERSION} (${BUILD_VERSION}), hardened runtime: ${HARDENED_RUNTIME}"
echo "    SHA256SUMS: ${SHA256SUMS}"
