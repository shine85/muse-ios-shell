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

"$output/AuthClientTransportTests"
