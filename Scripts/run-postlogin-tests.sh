#!/usr/bin/env bash
set -euo pipefail

expect_failure=0
for option in "$@"; do
  case "$option" in
    --legacy) ;;
    --expect-failure) expect_failure=1 ;;
    *) echo "Unknown option: $option" >&2; exit 2 ;;
  esac
done
if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Post-login WebKit tests require macOS with Xcode." >&2
  exit 1
fi

repo_root="$(git rev-parse --show-toplevel)"
mkdir -p "$repo_root/tmp/native-auth-tests"
output="$(mktemp -d "$repo_root/tmp/native-auth-tests/postlogin.XXXXXX")"
trap 'rm -rf -- "$output"' EXIT

# Fetch-depth 1 in CI is sufficient: the tested historical source is embedded in
# the commit when explicitly requested through POSTLOGIN_LEGACY_SOURCE, otherwise
# obtain the strict-148 object from the local repository. Never patch live sources.
if [[ -n "${POSTLOGIN_LEGACY_SOURCE:-}" ]]; then
  cp "$POSTLOGIN_LEGACY_SOURCE" "$output/LegacyAuthClient.swift"
else
  git -C "$repo_root" show d2edbc3:MuseShell/AuthClient.swift > "$output/LegacyAuthClient.swift"
fi
python3 - "$output/LegacyAuthClient.swift" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
replacements = {
    'final class AuthClient {': '@MainActor\nfinal class AuthClient {',
    'private init() {': 'init() {',
    'private func handleAuthResponse(': 'func handleAuthResponse(',
    'private let baseURL = URL(string: "https://muse.ai")!': 'private let baseURL = fixtureBaseURL',
    'let url = URL(string: "https://auth.meta.com/hatch/session/bootstrap/")!': 'let url = fixtureBootstrapURL',
}
for old, new in replacements.items():
    if text.count(old) != 1:
        raise SystemExit(f"Legacy source does not match the strict-148 fixture adapter: {old}")
    text = text.replace(old, new)
path.write_text(text, encoding="utf-8")
PY

xcrun --sdk macosx swiftc \
  -target "$(uname -m)-apple-macosx12.0" \
  -swift-version 5 -parse-as-library \
  -module-cache-path "$output/module-cache" \
  -framework WebKit -framework CryptoKit \
  "$output/LegacyAuthClient.swift" \
  "$repo_root/MuseShell/PwdBrowser.swift" \
  "$repo_root/Tests/LoopbackHTTPServer.swift" \
  "$repo_root/Tests/PostLoginHandoffTests.swift" \
  -o "$output/PostLoginHandoffTests"

set +e
"$output/PostLoginHandoffTests"
status=$?
set -e
if [[ "$expect_failure" == 1 ]]; then
  if [[ "$status" == 42 ]]; then
    echo "EXPECTED FAILURE CONFIRMED: strict-148 native bootstrap skipped browser continuation (exit 42)."
    exit 0
  fi
  echo "FAIL: expected the specific post-login regression (exit 42), received exit $status." >&2
  exit 1
fi
exit "$status"
