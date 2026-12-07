#!/usr/bin/env bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Native AuthClient transport tests require macOS with Xcode." >&2
  exit 1
fi

repo_root="$(git rev-parse --show-toplevel)"
output="$repo_root/tmp/native-auth-tests"
mkdir -p "$output"

xcrun --sdk macosx swiftc \
  -target "$(uname -m)-apple-macosx12.0" \
  -swift-version 5 \
  -parse-as-library \
  -module-cache-path "$output/module-cache" \
  -framework WebKit \
  -framework CryptoKit \
  "$repo_root/MuseShell/AuthClient.swift" \
  "$repo_root/MuseShell/PwdBrowser.swift" \
  "$repo_root/Tests/LoopbackHTTPServer.swift" \
  "$repo_root/Tests/AuthClientTransportTests.swift" \
  -o "$output/AuthClientTransportTests"

failed=0
for check in {0..8}; do
  if ! "$output/AuthClientTransportTests" "$check"; then
    xcrun lldb --batch -o run -o "thread backtrace all" -- "$output/AuthClientTransportTests" "$check" || true
    failed=$((failed + 1))
  fi
done
echo "Native AuthClient checks: $((9 - failed))/9 passed"
test "$failed" = 0
