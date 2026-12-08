#!/usr/bin/env bash
set -euo pipefail
legacy_wake=0
expect_failure=0
for option in "$@"; do
  case "$option" in
    --legacy-wake) legacy_wake=1 ;;
    --expect-failure) expect_failure=1 ;;
    *) echo "Unknown option: $option" >&2; exit 2 ;;
  esac
done
if [[ "$expect_failure" == 1 && "$legacy_wake" != 1 ]]; then echo "--expect-failure requires --legacy-wake." >&2; exit 2; fi
if [[ "$(uname -s)" != "Darwin" ]]; then echo "Legacy authentication bridge tests require macOS with Xcode." >&2; exit 1; fi
repo_root="$(git rev-parse --show-toplevel)"
mkdir -p "$repo_root/tmp/native-auth-tests"
output="$(mktemp -d "$repo_root/tmp/native-auth-tests/legacy-bridge.XXXXXX")"
trap 'rm -rf -- "$output"' EXIT
bridge_source="$repo_root/MuseShell/LegacyWebKitAuthBridge.swift"
diagnostics_source="$repo_root/MuseShell/AuthDiagnostics.swift"
compiler_options=(-framework WebKit)
if [[ "$legacy_wake" == 1 ]]; then
  git -C "$repo_root" show 8c63f48:MuseShell/LegacyWebKitAuthBridge.swift > "$output/LegacyBridge.swift"
  git -C "$repo_root" show 8c63f48:MuseShell/AuthDiagnostics.swift > "$output/LegacyDiagnostics.swift"
  bridge_source="$output/LegacyBridge.swift"
  diagnostics_source="$output/LegacyDiagnostics.swift"
  compiler_options+=(-D LEGACY_VM_WAKE_ROUTES)
fi
python3 - "$bridge_source" "$output/LegacyWebKitAuthBridge.swift" <<'PY'
from pathlib import Path
import sys
text = Path(sys.argv[1]).read_text(encoding="utf-8-sig")
replacements = {
    'static let origin = URL(string: "https://muse.ai")!': 'static var origin: URL { fixtureOrigin }',
    'securityOrigin.protocol == "https"': 'securityOrigin.protocol == fixtureOrigin.scheme!',
    'securityOrigin.host == "muse.ai"': 'securityOrigin.host == fixtureOrigin.host!',
    '[0, 443].contains(securityOrigin.port)': 'securityOrigin.port == fixtureOrigin.port!',
}
for old,new in replacements.items():
    if text.count(old) != 1: raise SystemExit("Bridge fixture adapter mismatch: " + old)
    text = text.replace(old,new)
Path(sys.argv[2]).write_text(text,encoding="utf-8")
PY
python3 - "$diagnostics_source" "$output/AuthDiagnostics.swift" <<'PY'
from pathlib import Path
import sys
text = Path(sys.argv[1]).read_text(encoding="utf-8-sig")
for old,new in {'url.scheme == "https"':'url.scheme == fixtureOrigin.scheme', 'url.host == "muse.ai"':'url.host == fixtureOrigin.host'}.items():
    if text.count(old) != 1: raise SystemExit("Diagnostics fixture adapter mismatch: " + old)
    text = text.replace(old,new)
Path(sys.argv[2]).write_text(text,encoding="utf-8")
PY
xcrun --sdk macosx swiftc -target "$(uname -m)-apple-macosx12.0" -swift-version 5 -parse-as-library -module-cache-path "$output/module-cache" "${compiler_options[@]}" "$output/AuthDiagnostics.swift" "$output/LegacyWebKitAuthBridge.swift" "$repo_root/Tests/LoopbackHTTPServer.swift" "$repo_root/Tests/LegacyWebKitAuthBridgeTests.swift" -o "$output/LegacyWebKitAuthBridgeTests"
set +e
"$output/LegacyWebKitAuthBridgeTests"
status=$?
set -e
if [[ "$expect_failure" == 1 ]]; then
  if [[ "$status" == 42 ]]; then echo "EXPECTED FAILURE CONFIRMED: previous route set bypasses native wake transport (exit 42)."; exit 0; fi
  echo "FAIL: expected wake transport exit 42, received $status." >&2; exit 1
fi
exit "$status"
