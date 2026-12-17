#!/usr/bin/env bash
# Build, sign, optionally notarize, and verify a macOS arm64 .pkg installer
# for KapiDesk.app with automatic preinstall/postinstall service stop/restart.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG_SCRIPTS_SRC="${SCRIPT_DIR}/macos-pkg"

APP_PATH=""
VERSION=""
OUT_PKG=""
SIGN_IDENTITY=""
TEAM_ID="Q269N74457"
NOTARY_PROFILE=""
ALLOW_UNSIGNED=0

usage() {
  cat <<'EOF'
Usage:
  build-macos-pkg.sh --app <KapiDesk.app> --version <ver> --out <output.pkg> [options]

Options:
  --app <path>             Path to signed KapiDesk.app bundle (required)
  --version <ver>          KapiDesk release version, e.g. 1.5.3-kapi.14 (required)
  --out <path>             Output .pkg file path (required)
  --sign-identity <name>   Developer ID Installer signing identity (auto-detected by Team ID if omitted)
  --team-id <id>           Apple Team ID (default: Q269N74457)
  --notary-profile <name>  xcrun notarytool keychain profile for notarization & stapling
  --allow-unsigned         Allow building an unsigned .pkg locally when no Installer cert is present
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) APP_PATH="${2:-}"; shift 2 ;;
    --version) VERSION="${2:-}"; shift 2 ;;
    --out) OUT_PKG="${2:-}"; shift 2 ;;
    --sign-identity) SIGN_IDENTITY="${2:-}"; shift 2 ;;
    --team-id) TEAM_ID="${2:-}"; shift 2 ;;
    --notary-profile) NOTARY_PROFILE="${2:-}"; shift 2 ;;
    --allow-unsigned) ALLOW_UNSIGNED=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "$APP_PATH" || -z "$VERSION" || -z "$OUT_PKG" ]]; then
  echo "Error: --app, --version, and --out are required." >&2
  usage >&2
  exit 2
fi

if [[ ! -d "$APP_PATH" || -L "$APP_PATH" ]]; then
  echo "Error: --app must be an existing non-symlink .app directory: $APP_PATH" >&2
  exit 1
fi

if [[ ! -f "${PKG_SCRIPTS_SRC}/preinstall" || ! -f "${PKG_SCRIPTS_SRC}/postinstall" ]]; then
  echo "Error: missing preinstall/postinstall scripts under ${PKG_SCRIPTS_SRC}" >&2
  exit 1
fi

/bin/sh -n "${PKG_SCRIPTS_SRC}/preinstall"
/bin/sh -n "${PKG_SCRIPTS_SRC}/postinstall"

# Verify input .app bundle metadata, architecture, and Developer ID signature.
INFO_PLIST="${APP_PATH}/Contents/Info.plist"
BUNDLE_ID="$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$INFO_PLIST")"
if [[ "$BUNDLE_ID" != "work.kapi.kapidesk" ]]; then
  echo "Error: unexpected CFBundleIdentifier '${BUNDLE_ID}' (expected work.kapi.kapidesk)" >&2
  exit 1
fi

KAPI_VER="$(/usr/bin/plutil -extract KapiReleaseVersion raw -o - "$INFO_PLIST" 2>/dev/null || true)"
SHORT_VER="$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$INFO_PLIST")"
BASE_EXPECTED="${VERSION%%[-+]*}"
if [[ -n "$KAPI_VER" ]]; then
  if [[ "$KAPI_VER" != "$VERSION" ]]; then
    echo "Error: app Info.plist KapiReleaseVersion '${KAPI_VER}' != expected '${VERSION}'" >&2
    exit 1
  fi
elif [[ "$SHORT_VER" != "$BASE_EXPECTED" ]]; then
  echo "Error: app Info.plist CFBundleShortVersionString '${SHORT_VER}' != expected '${BASE_EXPECTED}'" >&2
  exit 1
fi

ARCHS="$(/usr/bin/lipo -archs "${APP_PATH}/Contents/MacOS/RustDesk")"
if [[ " $ARCHS " != *" arm64 "* ]]; then
  echo "Error: KapiDesk binary lacks arm64 slice (found: ${ARCHS})" >&2
  exit 1
fi

echo "==> Verifying signed KapiDesk.app bundle..."
/usr/bin/codesign --verify --deep --strict "$APP_PATH"

# Auto-discover Developer ID Installer identity if not explicitly supplied.
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(/usr/bin/security find-identity -v 2>/dev/null \
    | /usr/bin/grep "Developer ID Installer:" \
    | /usr/bin/grep "(${TEAM_ID})" \
    | /usr/bin/head -n 1 \
    | /usr/bin/sed -E 's/.*"([^"]+)".*/\1/' || true)"
fi

if [[ -z "$SIGN_IDENTITY" && "$ALLOW_UNSIGNED" -ne 1 ]]; then
  cat >&2 <<EOF
Error: No 'Developer ID Installer' certificate found for Team ID ${TEAM_ID} in Keychain.
macOS .pkg signing requires a 'Developer ID Installer' certificate (distinct from 'Developer ID Application').
Import the Developer ID Installer .p12/.cer into Keychain, or pass --allow-unsigned for local testing only.
EOF
  exit 1
fi

WORK_DIR="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/kapidesk-pkg-build.XXXXXX")"
cleanup() {
  /bin/rm -rf "$WORK_DIR"
}
trap cleanup EXIT

ROOT_DIR="${WORK_DIR}/root"
SCRIPTS_DIR="${WORK_DIR}/scripts"
/bin/mkdir -p "$ROOT_DIR" "$SCRIPTS_DIR"

echo "==> Staging KapiDesk.app and installer scripts..."
export COPYFILE_DISABLE=1
/usr/bin/ditto --noextattr --norsrc "$APP_PATH" "${ROOT_DIR}/KapiDesk.app"
/usr/bin/xattr -cr "${ROOT_DIR}/KapiDesk.app" >/dev/null 2>&1 || true
/usr/bin/find "${ROOT_DIR}/KapiDesk.app" -name '._*' -delete 2>/dev/null || true
/usr/bin/codesign --verify --deep --strict "${ROOT_DIR}/KapiDesk.app"

/bin/cp -X "${PKG_SCRIPTS_SRC}/preinstall" "${SCRIPTS_DIR}/preinstall"
/bin/cp -X "${PKG_SCRIPTS_SRC}/postinstall" "${SCRIPTS_DIR}/postinstall"
/usr/bin/xattr -cr "$SCRIPTS_DIR" >/dev/null 2>&1 || true
/bin/chmod 0755 "${SCRIPTS_DIR}/preinstall" "${SCRIPTS_DIR}/postinstall"

# Write an explicit single-component plist disabling bundle relocation and
# CFBundleShortVersionString version-checking so Installer always places
# KapiDesk.app cleanly at /Applications/KapiDesk.app across -kapi.N builds.
COMPONENT_PLIST="${WORK_DIR}/components.plist"
/bin/cat > "$COMPONENT_PLIST" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<array>
  <dict>
    <key>BundleHasStrictIdentifier</key>
    <true/>
    <key>BundleIsRelocatable</key>
    <false/>
    <key>BundleIsVersionChecked</key>
    <false/>
    <key>BundleOverwriteAction</key>
    <string>upgrade</string>
    <key>RootRelativeBundlePath</key>
    <string>KapiDesk.app</string>
  </dict>
</array>
</plist>
EOF

COMPONENT_PKG="${WORK_DIR}/kapidesk-component.pkg"
echo "==> Building component package..."
/usr/bin/pkgbuild \
  --root "$ROOT_DIR" \
  --component-plist "$COMPONENT_PLIST" \
  --scripts "$SCRIPTS_DIR" \
  --identifier "work.kapi.kapidesk.pkg" \
  --version "$VERSION" \
  --install-location "/Applications" \
  "$COMPONENT_PKG"

# Escape XML special characters in VERSION defensively.
XML_VERSION="${VERSION//&/&amp;}"
XML_VERSION="${XML_VERSION//</&lt;}"
XML_VERSION="${XML_VERSION//>/&gt;}"
XML_VERSION="${XML_VERSION//\"/&quot;}"

DIST_XML="${WORK_DIR}/distribution.xml"
/bin/cat > "$DIST_XML" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
  <title>KapiDesk ${XML_VERSION}</title>
  <options customize="never" require-scripts="false" hostArchitectures="arm64"/>
  <allowed-os-versions>
    <os-version min="12.3"/>
  </allowed-os-versions>
  <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
  <choices-outline>
    <line choice="work.kapi.kapidesk.choice"/>
  </choices-outline>
  <choice id="work.kapi.kapidesk.choice" title="KapiDesk" visible="false">
    <pkg-ref id="work.kapi.kapidesk.pkg"/>
  </choice>
  <pkg-ref id="work.kapi.kapidesk.pkg" version="${XML_VERSION}" onConclusion="none">kapidesk-component.pkg</pkg-ref>
</installer-gui-script>
EOF

UNSIGNED_PKG="${WORK_DIR}/kapidesk-unsigned.pkg"
echo "==> Building product archive..."
/usr/bin/productbuild \
  --distribution "$DIST_XML" \
  --package-path "$WORK_DIR" \
  "$UNSIGNED_PKG"

OUT_DIR="$(/usr/bin/dirname "$OUT_PKG")"
/bin/mkdir -p "$OUT_DIR"

if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "==> Signing package with '${SIGN_IDENTITY}'..."
  /usr/bin/productsign \
    --timestamp \
    --sign "$SIGN_IDENTITY" \
    "$UNSIGNED_PKG" \
    "$OUT_PKG"

  echo "==> Verifying package signature..."
  SIG_INFO="$(/usr/sbin/pkgutil --check-signature "$OUT_PKG")"
  printf '%s\n' "$SIG_INFO"
  if ! printf '%s\n' "$SIG_INFO" | /usr/bin/grep -Eq "1\.[[:space:]]+Developer ID Installer:.*\(${TEAM_ID}\)"; then
    echo "Error: signed .pkg is missing Developer ID Installer certificate for Team ID ${TEAM_ID}" >&2
    exit 1
  fi

  if [[ -n "$NOTARY_PROFILE" ]]; then
    echo "==> Submitting package for Apple notarization (profile: ${NOTARY_PROFILE})..."
    /usr/bin/xcrun notarytool submit "$OUT_PKG" \
      --keychain-profile "$NOTARY_PROFILE" \
      --wait
    echo "==> Stapling notarization ticket..."
    /usr/bin/xcrun stapler staple "$OUT_PKG"
    /usr/bin/xcrun stapler validate "$OUT_PKG"
    echo "==> Assessing Gatekeeper install policy..."
    /usr/sbin/spctl --assess -vv --type install "$OUT_PKG"
  fi
else
  /bin/cp "$UNSIGNED_PKG" "$OUT_PKG"
  echo "WARNING: Built UNSIGNED package (--allow-unsigned): ${OUT_PKG}" >&2
  echo "         Do NOT publish unsigned packages to users; import Developer ID Installer (${TEAM_ID}) first." >&2
fi

SHA256="$(/usr/bin/shasum -a 256 "$OUT_PKG" | /usr/bin/awk '{print $1}')"
echo "==> Built: ${OUT_PKG}"
echo "    SHA-256: ${SHA256}"
