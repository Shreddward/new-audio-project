#!/usr/bin/env bash
set -euo pipefail
# macOS release packaging for a JUCE plug-in project: sign → pkgbuild (one component per
# choice) → productbuild (installer/Distribution.xml: branding + VST3 / AU / Standalone
# choices) → productsign → notarize → staple → Gatekeeper check.
#
# Generic on purpose: every name is read from CMakeLists.txt (project(), juce_add_plugin()),
# so this file drops into any Field & Observer project unchanged. Adapted from
# LiaisonV3/scripts/package-mac.sh (itself from Pitch), read-only sources.
#
# Public release is fail-closed: it refuses to run without Developer ID identities and a
# notary keychain profile. UNSIGNED_TEST_ONLY=1 produces a clearly labelled local QA pkg.
#
# Usage (release):
#   APP_SIGN_IDENTITY="Developer ID Application: <Name> (<TEAMID>)" \
#   INSTALLER_SIGN_IDENTITY="Developer ID Installer: <Name> (<TEAMID>)" \
#   scripts/package-mac.sh
# Usage (local dry run, no certs):
#   UNSIGNED_TEST_ONLY=1 scripts/package-mac.sh
#
# Overrides (all optional): VERSION, PRODUCT_NAME, BUNDLE_ID, PLUGIN_CODE, MANUFACTURER_CODE,
# COMPANY_NAME, MIN_MACOS (default 11.0), REQUIRE_UNIVERSAL=1, INCLUDE_STANDALONE=0, KEEP_STAGING=1,
# NOTARY_PROFILE (default notary), ARTEFACTS.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CMAKE_FILE="${CMAKE_FILE:-${ROOT_DIR}/CMakeLists.txt}"

# ---- identity, from CMakeLists.txt ----------------------------------------------------------
PLUGIN_BLOCK="$(awk '/^juce_add_plugin\(/{f=1} f{print} f&&/^\)/{exit}' "$CMAKE_FILE")"
# A value written as "${VAR}" is looked up in a set(VAR "...") line (the template CMake does that).
resolve() {
  local v="$1"
  if [[ "$v" =~ ^\$\{([A-Za-z0-9_]+)\}$ ]]; then
    sed -nE "s/^[[:space:]]*set\(${BASH_REMATCH[1]}[[:space:]]+\"([^\"]+)\".*/\1/p" "$CMAKE_FILE" | head -1
  else
    printf '%s' "$v"
  fi
}
from_block() { resolve "$(sed -nE "$1" <<<"$PLUGIN_BLOCK" | head -1)"; }
PROJECT="${PROJECT:-$(sed -nE 's/^project\(([A-Za-z0-9_]+)[[:space:]]+VERSION.*/\1/p' "$CMAKE_FILE" | head -1)}"
VERSION="${VERSION:-$(sed -nE 's/^project\([A-Za-z0-9_]+[[:space:]]+VERSION[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+).*/\1/p' "$CMAKE_FILE" | head -1)}"
PRODUCT_NAME="${PRODUCT_NAME:-$(from_block 's/^[[:space:]]*PRODUCT_NAME[[:space:]]+"([^"]+)".*/\1/p')}"
BUNDLE_ID="${BUNDLE_ID:-$(from_block 's/^[[:space:]]*BUNDLE_ID[[:space:]]+"([^"]+)".*/\1/p')}"
PLUGIN_CODE="${PLUGIN_CODE:-$(from_block 's/^[[:space:]]*PLUGIN_CODE[[:space:]]+([A-Za-z0-9]{4}).*/\1/p')}"
MANUFACTURER_CODE="${MANUFACTURER_CODE:-$(from_block 's/^[[:space:]]*PLUGIN_MANUFACTURER_CODE[[:space:]]+([A-Za-z0-9]{4}).*/\1/p')}"
COMPANY_NAME="${COMPANY_NAME:-$(from_block 's/^[[:space:]]*COMPANY_NAME[[:space:]]+"([^"]+)".*/\1/p')}"
for v in PROJECT VERSION PRODUCT_NAME BUNDLE_ID PLUGIN_CODE MANUFACTURER_CODE COMPANY_NAME; do
  [[ -n "${!v}" ]] || { echo "Could not read $v from $CMAKE_FILE (set it in the environment)" >&2; exit 1; }
done

UNSIGNED_TEST_ONLY="${UNSIGNED_TEST_ONLY:-0}"
APP_SIGN_IDENTITY="${APP_SIGN_IDENTITY:-}"
INSTALLER_SIGN_IDENTITY="${INSTALLER_SIGN_IDENTITY:-}"
NOTARY_PROFILE="${NOTARY_PROFILE:-notary}"
REQUIRE_UNIVERSAL="${REQUIRE_UNIVERSAL:-0}"   # 1 = require arm64+x86_64; default builds are arm64-only
INCLUDE_STANDALONE="${INCLUDE_STANDALONE:-1}"
MIN_MACOS="${MIN_MACOS:-11.0}"                 # must match CMAKE_OSX_DEPLOYMENT_TARGET
ARTEFACTS="${ARTEFACTS:-${ROOT_DIR}/build/${PROJECT}_artefacts/Release}"
VST3_SRC="${VST3_SRC:-${ARTEFACTS}/VST3/${PRODUCT_NAME}.vst3}"
AU_SRC="${AU_SRC:-${ARTEFACTS}/AU/${PRODUCT_NAME}.component}"
APP_SRC="${APP_SRC:-${ARTEFACTS}/Standalone/${PRODUCT_NAME}.app}"
ENTITLEMENTS_DIR="${ENTITLEMENTS_DIR:-${ROOT_DIR}/build/${PROJECT}_artefacts/JuceLibraryCode}"
PKG_BASE="$(tr '[:upper:]' '[:lower:]' <<<"$BUNDLE_ID")"   # com.fieldobserver.tapetrack
PKG_ID="${PKG_BASE}.pkg"
ORG="${PKG_BASE%.*}"                                         # com.fieldobserver
STEM="$(tr -d ' ' <<<"$PRODUCT_NAME")"                       # TapeTrack
FILE="$(tr '[:upper:]' '[:lower:]' <<<"$STEM")"              # tapetrack (component pkg names)

# No AppleDouble ("._") files: cp, tar and rsync write them for extended attributes unless told
# not to, so copies here don't carry attributes, and the roots and payloads are checked
# fail-closed below. pkgbuild itself lists a "._X" entry next to every X that still has an
# attribute it cannot drop (com.apple.provenance on macOS 15+); Installer turns those back into
# attributes, no ._ file is installed. Only a "._X" with no X beside it is a real stray file.
export COPYFILE_DISABLE=1
cd "${ROOT_DIR}"

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then echo 'VERSION must be numeric major.minor.patch' >&2; exit 1; fi
if [[ "$UNSIGNED_TEST_ONLY" != 0 && "$UNSIGNED_TEST_ONLY" != 1 ]]; then echo 'UNSIGNED_TEST_ONLY must be 0 or 1' >&2; exit 1; fi

if [[ "$UNSIGNED_TEST_ONLY" == 0 ]]; then
  if [[ "$APP_SIGN_IDENTITY" != 'Developer ID Application:'* || "$INSTALLER_SIGN_IDENTITY" != 'Developer ID Installer:'* ]]; then
    echo 'Release requires APP_SIGN_IDENTITY (Developer ID Application) and INSTALLER_SIGN_IDENTITY (Developer ID Installer).' >&2
    echo 'For local packaging QA only, set UNSIGNED_TEST_ONLY=1.' >&2
    exit 1
  fi
  security find-identity -v -p codesigning | grep -F -- "$APP_SIGN_IDENTITY" >/dev/null || { echo 'Application signing identity unavailable' >&2; exit 1; }
  security find-identity -v | grep -F -- "$INSTALLER_SIGN_IDENTITY" >/dev/null || { echo 'Installer signing identity unavailable' >&2; exit 1; }
  xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null
fi

echo "Packaging ${PRODUCT_NAME} ${VERSION} (${BUNDLE_ID}, ${MANUFACTURER_CODE}/${PLUGIN_CODE}, min macOS ${MIN_MACOS})"

# ---- the bundles must be what we think they are ------------------------------------------------
BUNDLES=("$VST3_SRC" "$AU_SRC")
[[ "$INCLUDE_STANDALONE" == 1 ]] && BUNDLES+=("$APP_SRC")
for bundle in "${BUNDLES[@]}"; do
  [[ -d "$bundle" ]] || { echo "Missing bundle: $bundle (build Release first: scripts/install_local.sh)" >&2; exit 1; }
  actual=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$bundle/Contents/Info.plist")
  [[ "$actual" == "$VERSION" ]] || { echo "Version mismatch: $bundle ($actual vs $VERSION): rebuild after the CMake bump" >&2; exit 1; }
  bid=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle/Contents/Info.plist")
  [[ "$bid" == "$BUNDLE_ID" ]] || { echo "Unexpected bundle id in $bundle: $bid (expected $BUNDLE_ID)" >&2; exit 1; }
  exe="$bundle/Contents/MacOS/${PRODUCT_NAME}"
  [[ -f "$exe" ]] || { echo "Missing executable: $exe" >&2; exit 1; }
  [[ "$(lipo -archs "$exe")" == arm64 || "$REQUIRE_UNIVERSAL" == 1 ]] || { echo "Expected arm64-only binary: $exe" >&2; exit 1; }
  lipo "$exe" -verify_arch arm64 || { echo "Not an arm64 binary: $exe" >&2; exit 1; }
  if [[ "$REQUIRE_UNIVERSAL" == 1 ]]; then lipo "$exe" -verify_arch arm64 x86_64 || { echo "REQUIRE_UNIVERSAL=1 but $exe is not universal" >&2; exit 1; }; fi
  minos=$(otool -l "$exe" | awk '/LC_BUILD_VERSION/{f=1} f&&/minos/{print $2; exit}')
  [[ "$minos" == "$MIN_MACOS" ]] || { echo "Minimum macOS is $minos, expected $MIN_MACOS (CMAKE_OSX_DEPLOYMENT_TARGET not applied? reconfigure + full rebuild)" >&2; exit 1; }
done

[[ "$(/usr/libexec/PlistBuddy -c 'Print :AudioComponents:0:subtype' "$AU_SRC/Contents/Info.plist")" == "$PLUGIN_CODE" ]] || { echo "AU subtype is not $PLUGIN_CODE" >&2; exit 1; }
[[ "$(/usr/libexec/PlistBuddy -c 'Print :AudioComponents:0:manufacturer' "$AU_SRC/Contents/Info.plist")" == "$MANUFACTURER_CODE" ]] || { echo "AU manufacturer is not $MANUFACTURER_CODE" >&2; exit 1; }

# ---- installer definition (installer/) ---------------------------------------------------------
INSTALLER_DIR="${ROOT_DIR}/installer"
[[ -f "$INSTALLER_DIR/Distribution.xml" ]] || { echo 'Missing installer/Distribution.xml' >&2; exit 1; }
for r in background.png background-dark.png welcome.html conclusion.html; do
  [[ -f "$INSTALLER_DIR/resources/$r" ]] || { echo "Missing installer resource: installer/resources/$r" >&2; exit 1; }
done

mkdir -p build/package-mac dist
WORK_DIR="$(mktemp -d "${ROOT_DIR}/build/package-mac/run.XXXXXX")"
ROOTS="$WORK_DIR/roots"
# One payload root per component so the installer can offer VST3 / AU / Standalone as separate
# choices. Documentation is a hidden, always-on choice: the changelog as Release Notes, plus the
# user docs when the project has them.
DOC_DEST="$ROOTS/docs/Library/Documentation/${COMPANY_NAME}/${PRODUCT_NAME}"
mkdir -p "$DOC_DEST" "$ROOTS/vst3/Library/Audio/Plug-Ins/VST3" "$ROOTS/au/Library/Audio/Plug-Ins/Components"
[[ -f CHANGELOG.md ]] && cp -X CHANGELOG.md "$DOC_DEST/Release Notes.md"
[[ -f docs/GETTING_STARTED.md ]] && cp -X docs/GETTING_STARTED.md "$DOC_DEST/Getting Started.md"
[[ -f docs/MANUAL.md ]] && cp -X docs/MANUAL.md "$DOC_DEST/${PRODUCT_NAME} Manual.md"
[[ -f THIRD_PARTY_NOTICES.txt ]] && cp -X THIRD_PARTY_NOTICES.txt "$DOC_DEST/THIRD_PARTY_NOTICES.txt"
[[ -n "$(ls -A "$DOC_DEST")" ]] || { echo 'Nothing to install as documentation (CHANGELOG.md missing?)' >&2; exit 1; }

ditto --norsrc "$VST3_SRC" "$ROOTS/vst3/Library/Audio/Plug-Ins/VST3/${PRODUCT_NAME}.vst3"
ditto --norsrc "$AU_SRC"   "$ROOTS/au/Library/Audio/Plug-Ins/Components/${PRODUCT_NAME}.component"
STAGED=("$ROOTS/vst3/Library/Audio/Plug-Ins/VST3/${PRODUCT_NAME}.vst3" "$ROOTS/au/Library/Audio/Plug-Ins/Components/${PRODUCT_NAME}.component")
COMPONENTS=(vst3 au docs)
if [[ "$INCLUDE_STANDALONE" == 1 ]]; then
  mkdir -p "$ROOTS/app/Applications"
  ditto --norsrc "$APP_SRC" "$ROOTS/app/Applications/${PRODUCT_NAME}.app"
  STAGED+=("$ROOTS/app/Applications/${PRODUCT_NAME}.app")
  COMPONENTS+=(app)
fi

# Strip extended attributes (quarantine, Finder info), merge away AppleDouble files, refuse to go
# on if one is left.
xattr -cr "$ROOTS"
dot_clean -m "$ROOTS" 2>/dev/null || true
find "$ROOTS" -name '._*' -delete
if [[ -n "$(find "$ROOTS" -name '._*' -print -quit)" ]]; then
  echo 'AppleDouble ._ files remain in the payload roots' >&2; exit 1
fi

# ---- sign every bundle with its JUCE-generated entitlements ----------------------------------
for bundle in "${STAGED[@]}"; do
  case "$bundle" in
    *.vst3)      ent="$ENTITLEMENTS_DIR/${PROJECT}_VST3.entitlements" ;;
    *.component) ent="$ENTITLEMENTS_DIR/${PROJECT}_AU.entitlements" ;;
    *.app)       ent="$ENTITLEMENTS_DIR/${PROJECT}_Standalone.entitlements" ;;
  esac
  [[ -f "$ent" ]] || { echo "Missing entitlements: $ent" >&2; exit 1; }
  # A hardened standalone that records needs the microphone entitlement (HARDENED_RUNTIME_OPTIONS).
  if [[ "$bundle" == *.app ]]; then
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.device.audio-input' "$ent" 2>/dev/null)" == true ]] || {
      echo "Standalone is missing com.apple.security.device.audio-input in $ent (HARDENED_RUNTIME_OPTIONS in CMakeLists.txt)" >&2; exit 1;
    }
  fi
  if [[ "$UNSIGNED_TEST_ONLY" == 0 ]]; then
    codesign --force --options runtime --timestamp --entitlements "$ent" --sign "$APP_SIGN_IDENTITY" "$bundle"
  else
    # Ad-hoc hardened-runtime signature so the dry run exercises the same entitlements path.
    codesign --force --options runtime --entitlements "$ent" --sign - "$bundle"
  fi
  codesign --verify --deep --strict "$bundle"
done

# ---- one component package per choice ----------------------------------------------------------
# Non-relocatable so Installer never "finds" a user-library copy and installs over that instead
# of /Library; version check off so a lower version number still replaces a higher one.
for c in "${COMPONENTS[@]}"; do
  pkgbuild --analyze --root "$ROOTS/$c" "$WORK_DIR/$c.plist"
  python3 - "$WORK_DIR/$c.plist" <<'PY'
import plistlib,sys
p=sys.argv[1]
with open(p,'rb') as f:rows=plistlib.load(f)
for row in rows:
    row['BundleIsRelocatable']=False
    row['BundleIsVersionChecked']=False
with open(p,'wb') as f:plistlib.dump(rows,f)
PY
  pkgbuild --root "$ROOTS/$c" --component-plist "$WORK_DIR/$c.plist" \
           --identifier "${PKG_BASE}.$c" --version "$VERSION" \
           --install-location / "$WORK_DIR/${FILE}-$c.pkg"
  payload="$(pkgutil --payload-files "$WORK_DIR/${FILE}-$c.pkg")"
  [[ -n "$payload" ]] || { echo "Could not list the $c payload" >&2; exit 1; }
  strays="$(python3 -c '
import os,sys
paths=set(l.rstrip("\n") for l in sys.stdin if l.strip())
for p in sorted(paths):
    d,b=os.path.split(p)
    if b.startswith("._") and os.path.join(d,b[2:]) not in paths: print(p)
' <<<"$payload")"
  if [[ -n "$strays" ]]; then
    echo "AppleDouble ._ files in the $c payload:" >&2
    echo "$strays" >&2
    exit 1
  fi
  carriers="$(grep -c '/\._' <<<"$payload" || true)"
  [[ "$carriers" == 0 ]] || echo "Note: $c payload lists $carriers attribute carrier(s) (._X beside X; installed as attributes, not files)"
done

# ---- the product: Distribution.xml with the names filled in ----------------------------------
sed -e "s/@VERSION@/${VERSION}/g" -e "s/@PRODUCT@/${PRODUCT_NAME}/g" -e "s/@ORG@/${ORG}/g" \
    -e "s/@PKG@/${PKG_BASE}/g" -e "s/@FILE@/${FILE}/g" -e "s/@MIN_MACOS@/${MIN_MACOS}/g" \
    "$INSTALLER_DIR/Distribution.xml" > "$WORK_DIR/Distribution.xml"
if [[ "$INCLUDE_STANDALONE" != 1 ]]; then
  python3 - "$WORK_DIR/Distribution.xml" "$PKG_BASE" <<'PY'
import re,sys
p,base=sys.argv[1],sys.argv[2]; s=open(p).read()
s=re.sub(r'\s*<line choice="app"/>', '', s)
s=re.sub(r'\s*<choice id="app".*?</choice>', '', s, flags=re.S)
s=re.sub(r'\s*<pkg-ref id="'+re.escape(base)+r'\.app"[^\n]*\n', '\n', s)
open(p,'w').write(s)
PY
fi
productbuild --distribution "$WORK_DIR/Distribution.xml" --resources "$INSTALLER_DIR/resources" \
             --package-path "$WORK_DIR" --version "$VERSION" "$WORK_DIR/product.pkg"

if [[ "$UNSIGNED_TEST_ONLY" == 1 ]]; then
  FINAL="${ROOT_DIR}/dist/${STEM}-${VERSION}-UNSIGNED-TEST-ONLY.pkg"
  cp "$WORK_DIR/product.pkg" "$FINAL"
else
  FINAL="${ROOT_DIR}/dist/${STEM}-${VERSION}.pkg"
  productsign --sign "$INSTALLER_SIGN_IDENTITY" "$WORK_DIR/product.pkg" "$WORK_DIR/signed.pkg"
  pkgutil --check-signature "$WORK_DIR/signed.pkg"
  xcrun notarytool submit "$WORK_DIR/signed.pkg" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$WORK_DIR/signed.pkg"
  xcrun stapler validate "$WORK_DIR/signed.pkg"
  spctl --assess --type install --verbose=2 "$WORK_DIR/signed.pkg"
  cp "$WORK_DIR/signed.pkg" "$FINAL"
fi
shasum -a 256 "$FINAL" > "$FINAL.sha256"
# Remove the staging tree: every staged .app copy gets registered with Launch Services under the
# shipping bundle id, and stale copies make the Dock show a blank icon. KEEP_STAGING=1 keeps it.
if [[ "${KEEP_STAGING:-0}" == 1 ]]; then
  printf 'Package: %s\nStaging: %s\n' "$FINAL" "$WORK_DIR"
else
  find "$WORK_DIR" -name "*.app" -type d -prune -exec \
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u {} \; 2>/dev/null || true
  rm -rf "$WORK_DIR"
  printf 'Package: %s\n' "$FINAL"
fi
