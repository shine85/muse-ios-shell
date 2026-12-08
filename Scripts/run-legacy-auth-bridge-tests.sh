#!/usr/bin/env bash
set -euo pipefail
if [[ "$(uname -s)" != "Darwin" ]]; then echo "Legacy authentication bridge tests require macOS with Xcode." >&2; exit 1; fi
repo_root="$(git rev-parse --show-toplevel)"
mkdir -p "$repo_root/tmp/native-auth-tests"
output="$(mktemp -d "$repo_root/tmp/native-auth-tests/legacy-bridge.XXXXXX")"
trap 'rm -rf -- "$output"' EXIT
python3 - "$repo_root/MuseShell/LegacyWebKitAuthBridge.swift" "$output/LegacyWebKitAuthBridge.swift" <<'PY'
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
python3 - "$repo_root/MuseShell/AuthDiagnostics.swift" "$output/AuthDiagnostics.swift" <<'PY'
from pathlib import Path
import sys
text = Path(sys.argv[1]).read_text(encoding="utf-8-sig")
for old,new in {'url.scheme == "https"':'url.scheme == fixtureOrigin.scheme', 'url.host == "muse.ai"':'url.host == fixtureOrigin.host'}.items():
    if text.count(old) != 1: raise SystemExit("Diagnostics fixture adapter mismatch: " + old)
    text = text.replace(old,new)
Path(sys.argv[2]).write_text(text,encoding="utf-8")
PY
xcrun --sdk macosx swiftc -target "$(uname -m)-apple-macosx12.0" -swift-version 5 -parse-as-library -module-cache-path "$output/module-cache" -framework WebKit "$output/AuthDiagnostics.swift" "$output/LegacyWebKitAuthBridge.swift" "$repo_root/Tests/LoopbackHTTPServer.swift" "$repo_root/Tests/LegacyWebKitAuthBridgeTests.swift" -o "$output/LegacyWebKitAuthBridgeTests"
"$output/LegacyWebKitAuthBridgeTests"
