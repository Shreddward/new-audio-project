# New Audio Project

Status: bootstrap

## Build Policy
- CMake is source of truth
- Isolated build dirs per agent:
  - build_codex
  - build_claude
  - build_gemini

## Installer
- `UNSIGNED_TEST_ONLY=1 scripts/package-mac.sh` builds a local test `.pkg` from a Release build (VST3, AU, Standalone, docs).
- Signed + notarised release: `docs/ops/BUILD_INSTALLER.md`. The script reads every name from `CMakeLists.txt`; brand `installer/resources/` per product.
