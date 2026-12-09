#!/usr/bin/env bash
set -euo pipefail

#
# Nexus Droid — Verified macOS Apple Silicon Installer
#
# Performs a 6-step fail-closed installation:
#   1. Verifies macOS >= 15 on Apple Silicon (arm64).
#   2. Downloads release zip + SHA256SUMS.txt into a private 0700 temp directory.
#   3. Verifies SHA-256 checksum strictly BEFORE extraction (plus optional
#      `gh attestation verify` SLSA v1.0 provenance check).
#   4. Extracts with `ditto` and runs `codesign --verify --strict` on both
#      the embedded CLI and outer .app bundle BEFORE touching /Applications.
#   5. Atomically swaps /Applications/Nexus Droid.app (with backup rollback)
#      and clears com.apple.quarantine ONLY on that verified target .app.
#   6. Atomically symlinks ~/.local/bin/nexus-droid without clobbering real files.
#

REPO="DestroyedTeam/NexusDroid"
VERSION=""
INSTALL_DIR="/Applications"
BIN_DIR="${HOME}/.local/bin"
VERIFY_ATTESTATION=0
FORCE_CLI_LINK=0
SKIP_QUARANTINE_CLEAR=0
FROM_LOCAL_DIR=""

APP_NAME="Nexus Droid"
BUNDLE_NAME="${APP_NAME}.app"
CLI_NAME="nexus-droid"

usage() {
    cat <<EOF
Usage: ${0##*/} [options]

Options:
  --version vX.Y.Z        Install a specific release tag (default: latest GitHub Release).
  --repo OWNER/NAME       GitHub repository (default: ${REPO}).
  --install-dir DIR       Target Applications directory (default: ${INSTALL_DIR}).
  --bin-dir DIR           Target CLI symlink directory (default: ${BIN_DIR}).
  --verify-attestation    Verify GitHub SLSA v1.0 provenance via 'gh attestation verify'.
  --force-cli-link        Replace an existing non-symlink file at <bin-dir>/${CLI_NAME}.
  --skip-quarantine-clear Do not clear com.apple.quarantine after installation.
  --from-local-dir DIR    Install from a local directory containing the release zip and
                          SHA256SUMS.txt (used for offline verification & CI testing).
  -h, --help              Show this help message.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)
            [[ $# -ge 2 ]] || { echo "Error: --version requires a value." >&2; exit 2; }
            VERSION="$2"
            shift 2
            ;;
        --version=*)
            VERSION="${1#--version=}"
            shift
            ;;
        --repo)
            [[ $# -ge 2 ]] || { echo "Error: --repo requires a value." >&2; exit 2; }
            REPO="$2"
            shift 2
            ;;
        --repo=*)
            REPO="${1#--repo=}"
            shift
            ;;
        --install-dir)
            [[ $# -ge 2 ]] || { echo "Error: --install-dir requires a value." >&2; exit 2; }
            INSTALL_DIR="$2"
            shift 2
            ;;
        --install-dir=*)
            INSTALL_DIR="${1#--install-dir=}"
            shift
            ;;
        --bin-dir)
            [[ $# -ge 2 ]] || { echo "Error: --bin-dir requires a value." >&2; exit 2; }
            BIN_DIR="$2"
            shift 2
            ;;
        --bin-dir=*)
            BIN_DIR="${1#--bin-dir=}"
            shift
            ;;
        --from-local-dir)
            [[ $# -ge 2 ]] || { echo "Error: --from-local-dir requires a value." >&2; exit 2; }
            FROM_LOCAL_DIR="$2"
            shift 2
            ;;
        --from-local-dir=*)
            FROM_LOCAL_DIR="${1#--from-local-dir=}"
            shift
            ;;
        --verify-attestation)
            VERIFY_ATTESTATION=1
            shift
            ;;
        --force-cli-link)
            FORCE_CLI_LINK=1
            shift
            ;;
        --skip-quarantine-clear)
            SKIP_QUARANTINE_CLEAR=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: unknown argument '$1'" >&2
            usage >&2
            exit 2
            ;;
    esac
done

# Step 1: Verify macOS >= 15 on Apple Silicon (arm64)
if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Error: Nexus Droid requires macOS (detected $(uname -s))." >&2
    exit 1
fi
if [[ "$(uname -m)" != "arm64" ]]; then
    echo "Error: Nexus Droid requires Apple Silicon arm64 (detected $(uname -m))." >&2
    exit 1
fi
MACOS_VERSION="$(sw_vers -productVersion)"
MACOS_MAJOR="${MACOS_VERSION%%.*}"
if [[ ! "${MACOS_MAJOR}" =~ ^[0-9]+$ ]] || (( MACOS_MAJOR < 15 )); then
    echo "Error: Nexus Droid requires macOS 15 (Sequoia) or newer (detected ${MACOS_VERSION})." >&2
    exit 1
fi

if [[ ! "${REPO}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    echo "Error: invalid repository '${REPO}'." >&2
    exit 2
fi

# Resolve latest tag when --version is omitted
if [[ -z "${VERSION}" ]]; then
    if [[ -n "${FROM_LOCAL_DIR}" ]]; then
        echo "Error: --version vX.Y.Z is required when using --from-local-dir." >&2
        exit 2
    fi
    echo "==> Resolving latest release tag from https://api.github.com/repos/${REPO}/releases/latest ..."
    LATEST_JSON="$(curl -fsSL -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/${REPO}/releases/latest")"
    VERSION="$(printf '%s' "${LATEST_JSON}" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("tag_name",""))')"
fi

if [[ "${VERSION}" != v* ]]; then
    VERSION="v${VERSION}"
fi
if [[ ! "${VERSION}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([-.][A-Za-z0-9.]+)?$ ]]; then
    echo "Error: invalid release tag '${VERSION}'. Expected vX.Y.Z." >&2
    exit 2
fi

ZIP_NAME="Nexus-Droid-${VERSION}-arm64-macos.zip"

# Step 2: Create private 0700 temp directory with guaranteed cleanup
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/nexus-droid-install.XXXXXX")"
chmod 700 "${WORK_DIR}"
STAGING_APP=""
CLI_LINK_TMP=""

cleanup() {
    rm -rf "${WORK_DIR}" 2>/dev/null || true
    if [[ -n "${STAGING_APP}" ]]; then
        rm -rf "${STAGING_APP}" 2>/dev/null || true
    fi
    if [[ -n "${CLI_LINK_TMP}" ]]; then
        rm -f "${CLI_LINK_TMP}" 2>/dev/null || true
    fi
}
trap cleanup EXIT

ARCHIVE_PATH="${WORK_DIR}/${ZIP_NAME}"
CHECKSUMS_PATH="${WORK_DIR}/SHA256SUMS.txt"

if [[ -n "${FROM_LOCAL_DIR}" ]]; then
    echo "==> [1/6] Staging release files from local directory ${FROM_LOCAL_DIR}..."
    if [[ ! -f "${FROM_LOCAL_DIR}/${ZIP_NAME}" || ! -f "${FROM_LOCAL_DIR}/SHA256SUMS.txt" ]]; then
        echo "Error: ${FROM_LOCAL_DIR} must contain ${ZIP_NAME} and SHA256SUMS.txt." >&2
        exit 1
    fi
    cp -p "${FROM_LOCAL_DIR}/${ZIP_NAME}" "${ARCHIVE_PATH}"
    cp -p "${FROM_LOCAL_DIR}/SHA256SUMS.txt" "${CHECKSUMS_PATH}"
else
    BASE_URL="https://github.com/${REPO}/releases/download/${VERSION}"
    echo "==> [1/6] Downloading Nexus Droid ${VERSION} and SHA256SUMS.txt over HTTPS..."
    curl -fsSL --proto '=https' --tlsv1.2 "${BASE_URL}/SHA256SUMS.txt" -o "${CHECKSUMS_PATH}"
    curl -fsSL --proto '=https' --tlsv1.2 "${BASE_URL}/${ZIP_NAME}" -o "${ARCHIVE_PATH}"
fi

# Step 3: Strict SHA-256 verification BEFORE extraction
echo "==> [2/6] Verifying SHA-256 checksum for ${ZIP_NAME}..."
EXPECTED_LINE="$(grep -E "^[0-9a-fA-F]{64}[[:space:]]+\*?${ZIP_NAME}$" "${CHECKSUMS_PATH}" || true)"
if [[ -z "${EXPECTED_LINE}" ]]; then
    echo "Error: ${ZIP_NAME} not found in SHA256SUMS.txt; aborting without installing." >&2
    exit 1
fi
EXPECTED_FILE="${WORK_DIR}/expected.sha256"
printf '%s\n' "${EXPECTED_LINE}" > "${EXPECTED_FILE}"
if ! ( cd "${WORK_DIR}" && shasum -a 256 -c "${EXPECTED_FILE}" ); then
    echo "Error: SHA-256 verification FAILED for ${ZIP_NAME}; refusing to extract or install." >&2
    exit 1
fi

if [[ "${VERIFY_ATTESTATION}" -eq 1 ]]; then
    echo "==> [3/6] Verifying GitHub SLSA v1.0 build provenance attestation..."
    if ! command -v gh >/dev/null 2>&1; then
        echo "Error: --verify-attestation requested, but GitHub CLI ('gh') is not installed." >&2
        exit 1
    fi
    gh attestation verify "${ARCHIVE_PATH}" --repo "${REPO}"
else
    echo "==> [3/6] Skipping online SLSA attestation check (pass --verify-attestation to enforce)."
fi

# Step 4: Extract into private temp directory and verify strict codesign BEFORE touching /Applications
echo "==> [4/6] Extracting archive and verifying strict code signatures..."
UNPACK_DIR="${WORK_DIR}/unpack"
mkdir -p "${UNPACK_DIR}"
ditto -x -k "${ARCHIVE_PATH}" "${UNPACK_DIR}"

UNPACKED_APP="${UNPACK_DIR}/${BUNDLE_NAME}"
UNPACKED_CLI="${UNPACKED_APP}/Contents/Resources/bin/${CLI_NAME}"
if [[ ! -d "${UNPACKED_APP}" || ! -x "${UNPACKED_CLI}" ]]; then
    echo "Error: archive does not contain a valid ${BUNDLE_NAME} and embedded ${CLI_NAME} CLI." >&2
    exit 1
fi

codesign --verify --strict --verbose=2 "${UNPACKED_CLI}"
codesign --verify --strict --verbose=2 "${UNPACKED_APP}"

# Step 5: Atomic swap into INSTALL_DIR + targeted quarantine clear ONLY on installed .app
echo "==> [5/6] Atomically installing to ${INSTALL_DIR}/${BUNDLE_NAME}..."
mkdir -p "${INSTALL_DIR}"
INSTALL_APP="${INSTALL_DIR}/${BUNDLE_NAME}"
STAGING_APP="${INSTALL_DIR}/.${BUNDLE_NAME}.staging.$$"
BACKUP_APP="${INSTALL_DIR}/.${BUNDLE_NAME}.backup.$$"

ditto "${UNPACKED_APP}" "${STAGING_APP}"
codesign --verify --strict --verbose=2 "${STAGING_APP}"

if [[ -e "${INSTALL_APP}" ]]; then
    mv "${INSTALL_APP}" "${BACKUP_APP}"
    if mv "${STAGING_APP}" "${INSTALL_APP}"; then
        STAGING_APP=""
        rm -rf "${BACKUP_APP}"
    else
        echo "Error: Atomic swap failed; restoring previous installation..." >&2
        mv "${BACKUP_APP}" "${INSTALL_APP}" || true
        exit 1
    fi
else
    mv "${STAGING_APP}" "${INSTALL_APP}"
    STAGING_APP=""
fi

if [[ "${SKIP_QUARANTINE_CLEAR}" -eq 0 ]]; then
    # Targeted exclusively to the freshly verified app bundle path.
    # Use /usr/bin/xattr directly so Python's pip 'xattr' CLI on PATH never shadows macOS xattr -r.
    /usr/bin/xattr -dr com.apple.quarantine "${INSTALL_APP}" 2>/dev/null || true
fi
codesign --verify --strict --verbose=2 "${INSTALL_APP}"

# Step 6: Atomic CLI symlink without clobbering real files
echo "==> [6/6] Linking CLI into ${BIN_DIR}/${CLI_NAME}..."
mkdir -p "${BIN_DIR}"
CLI_TARGET="${INSTALL_APP}/Contents/Resources/bin/${CLI_NAME}"
CLI_LINK="${BIN_DIR}/${CLI_NAME}"

if [[ -e "${CLI_LINK}" && ! -L "${CLI_LINK}" ]]; then
    if [[ "${FORCE_CLI_LINK}" -eq 1 ]]; then
        rm -f "${CLI_LINK}"
    else
        echo "Error: ${CLI_LINK} exists and is not a symlink; refusing to overwrite." >&2
        echo "       Re-run with --force-cli-link to replace it." >&2
        exit 1
    fi
fi

CLI_LINK_TMP="${BIN_DIR}/.${CLI_NAME}.link.$$"
ln -s "${CLI_TARGET}" "${CLI_LINK_TMP}"
mv -f "${CLI_LINK_TMP}" "${CLI_LINK}"
CLI_LINK_TMP=""

echo ""
echo "==> Nexus Droid ${VERSION} installed and verified!"
echo "    App : ${INSTALL_APP}"
echo "    CLI : ${CLI_LINK} -> ${CLI_TARGET}"
echo "    Next: open \"${INSTALL_APP}\"  or run  nexus-droid doctor"
