#!/usr/bin/env bash
set -euo pipefail

expect_failure=0
legacy=0
for option in "$@"; do
  case "$option" in
    --legacy) legacy=1 ;;
    --expect-failure) expect_failure=1 ;;
    *) echo "Unknown option: $option" >&2; exit 2 ;;
  esac
done
if [[ "$expect_failure" == 1 && "$legacy" != 1 ]]; then
  echo "--expect-failure is valid only with --legacy." >&2
  exit 2
fi
if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Post-login WebKit tests require macOS with Xcode." >&2
  exit 1
fi

repo_root="$(git rev-parse --show-toplevel)"
mkdir -p "$repo_root/tmp/native-auth-tests"
output="$(mktemp -d "$repo_root/tmp/native-auth-tests/postlogin.XXXXXX")"
trap 'rm -rf -- "$output"' EXIT

# Legacy CI needs repository history (checkout fetch-depth: 0), unless its caller
# explicitly provides the saved strict-148 source. Never patch live sources.
if [[ "$legacy" == 1 ]]; then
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
  sources=("$output/LegacyAuthClient.swift" "$repo_root/MuseShell/PwdBrowser.swift")
  compiler_options=(-framework WebKit -D LEGACY_POSTLOGIN -framework CryptoKit)
else
  cp "$repo_root/MuseShell/AuthClient.swift" "$output/AuthClient.swift"
  python3 - "$output/AuthClient.swift" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
old = 'private let baseURL = URL(string: "https://muse.ai")!'
if text.count(old) != 1:
    raise SystemExit("Current AuthClient fixed endpoint did not match the loopback adapter")
path.write_text(text.replace(old, 'private let baseURL = fixtureBaseURL'), encoding="utf-8")
PY
  sources=("$output/AuthClient.swift" "$repo_root/MuseShell/PwdBrowser.swift" "$repo_root/MuseShell/BrowserLoginHandoff.swift" "$repo_root/MuseShell/AuthDiagnostics.swift")
  compiler_options=(-framework WebKit -framework CryptoKit)
fi

if ! xcrun --sdk macosx swiftc \
  -target "$(uname -m)-apple-macosx12.0" \
  -swift-version 5 -parse-as-library \
  -module-cache-path "$output/module-cache" \
  "${compiler_options[@]}" \
  "${sources[@]}" \
  "$repo_root/Tests/LoopbackHTTPServer.swift" \
  "$repo_root/Tests/PostLoginHandoffTests.swift" \
  -o "$output/PostLoginHandoffTests"; then
  echo "FAIL: post-login test compilation failed; no tests were run." >&2
  exit 1
fi
if [[ ! -x "$output/PostLoginHandoffTests" ]]; then
  echo "FAIL: post-login compiler did not produce an executable; no tests were run." >&2
  exit 1
fi

if [[ "$legacy" != 1 ]]; then
  failed=0
  for check in {0..4}; do
    if ! "$output/PostLoginHandoffTests" "$check"; then
      failed=$((failed + 1))
    fi
  done
  echo "Post-login browser checks: $((5 - failed))/5 passed"
  test "$failed" = 0
  exit $?
fi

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
