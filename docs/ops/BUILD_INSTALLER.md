# Building a signed macOS installer

The installer is a signed snapshot of one Release build, so every change that reaches testers
needs a new one. `scripts/package-mac.sh` does the whole chain: sign the app, VST3 and AU → one
component package per choice → one product package with the installer pages → sign the package
→ notarise with Apple → staple the ticket → Gatekeeper check.

The script is generic: it reads the project name, version, product name, bundle id, plug-in codes
and company from `CMakeLists.txt` (plain quoted values, or `"${VAR}"` resolved through `set(VAR "...")`).
Nothing in `scripts/package-mac.sh` or `installer/Distribution.xml` is project-specific; only the two
HTML pages and the two background images are, so replace those when you start a product.

## One-time setup (once per Mac)

- Developer ID Application and Developer ID Installer certificates for team `<TEAMID>` in
  the login keychain: `security find-identity -v | grep "Developer ID"` lists both.
- A notarytool keychain profile named `notary`: `xcrun notarytool history --keychain-profile notary`
  answers. If it is missing: `xcrun notarytool store-credentials notary --apple-id <apple-id> --team-id <TEAMID>`
  (asks for the app-specific password).

Identities and the profile never go into the repository; the script takes them from the
environment and the keychain.

## What CMakeLists.txt must carry

- `CMAKE_OSX_DEPLOYMENT_TARGET` 11.0 for Mac builds (set at the top, before project()). Without it the binaries only
  run on the SDK's macOS; the script checks `minos` on every bundle and stops.
- `HARDENED_RUNTIME_ENABLED TRUE` with `com.apple.security.device.audio-input` for the Mac
  formats (`the Mac-only options`). Notarisation requires the hardened runtime; recording
  requires the entitlement. The script checks the generated Standalone entitlements and stops.

## Every release: three commands

Run from the repository root with no DAW open.

**Bump the version first.** `project(NewAudioProject VERSION x.y.z ...)` in `CMakeLists.txt`. Never reuse
a number. Then reconfigure (`cmake -S . -B build -G Xcode`) so the bundles carry it; the script
compares and stops on a mismatch. Add the release to `CHANGELOG.md` (it ships as Release Notes).

```bash
# 1. Build Release, install locally, run every gate
cmake --build build --config Release   # or your project's build + test script

# 2. Sign, package, notarise, staple, check; writes dist/NewAudioProject-<VERSION>.pkg (+ .sha256)
APP_SIGN_IDENTITY="Developer ID Application: <Name> (<TEAMID>)" \
INSTALLER_SIGN_IDENTITY="Developer ID Installer: <Name> (<TEAMID>)" \
NOTARY_PROFILE=notary \
./scripts/package-mac.sh

# 3. Confirm
V=$(sed -nE 's/^project\(NewAudioProject VERSION ([0-9.]+).*/\1/p' CMakeLists.txt)
pkgutil --check-signature dist/NewAudioProject-$V.pkg
xcrun stapler validate dist/NewAudioProject-$V.pkg
spctl --assess --type install --verbose=2 dist/NewAudioProject-$V.pkg
```

Step 2 refuses to run without both certificates and the notary profile, and only writes the
final `.pkg` after Apple accepts the notarisation and the ticket is stapled. The notary wait is
usually one to five minutes. Step 3 should print "trusted by the Apple notary service", "The
validate action worked!" and "accepted ... source=Notarized Developer ID".

## Test package without certificates

```bash
UNSIGNED_TEST_ONLY=1 ./scripts/package-mac.sh
```

Writes `dist/NewAudioProject-<VERSION>-UNSIGNED-TEST-ONLY.pkg` with ad-hoc hardened signatures. Double-click
it to see the welcome page, the choices and the artwork; cancel at Installation Type unless you
want it installed. Installing puts the bundles in `/Library` and `/Applications`, next to the
development copies in `~/Library` and `~/Applications`, and a DAW will list both. To read the
generated installer definition: `pkgutil --expand dist/<pkg> /tmp/x` and open `/tmp/x/Distribution`.

## Installer appearance and choices

`installer/Distribution.xml` defines the window: title, background, welcome and conclusion pages,
and the three choices (VST3, Audio Unit, Standalone, all selected by default) plus a hidden
always-on Documentation component. Placeholders (`@PRODUCT@`, `@ORG@`, `@PKG@`, `@FILE@`,
`@VERSION@`, `@MIN_MACOS@`) are filled by the script.

- Artwork: `installer/resources/background.png` (light) and `background-dark.png` (dark),
  620 × 418 px, anchored bottom-left. Generated from `assets/icon/icon-1024.png` on the graphite
  base; replace the files to rebrand, keep the names.
- Text: `installer/resources/welcome.html` and `conclusion.html`.
- Documentation payload: `CHANGELOG.md` as Release Notes, plus `docs/GETTING_STARTED.md` and
  `docs/MANUAL.md` when they exist, under `/Library/Documentation/<Company>/ProjectName`.

## What to send testers

A zip with the signed `.pkg` and a short START-HERE note. Keep the `.sha256` file out of the zip.
