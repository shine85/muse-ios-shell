#!/usr/bin/env bash
set -euo pipefail

legacy=0
expect_failure=0
for option in "$@"; do
  case "$option" in
    --legacy) legacy=1 ;;
    --expect-failure) expect_failure=1 ;;
    *) echo "Unknown option: $option" >&2; exit 2 ;;
  esac
done
if [[ "$expect_failure" == 1 && "$legacy" != 1 ]]; then
  echo "--expect-failure requires --legacy." >&2
  exit 2
fi
if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "Authentication diagnostics tests require macOS with Xcode." >&2
  exit 1
fi

repo_root="$(git rev-parse --show-toplevel)"
mkdir -p "$repo_root/tmp/native-auth-tests"
output="$(mktemp -d "$repo_root/tmp/native-auth-tests/diagnostics.XXXXXX")"
trap 'rm -rf -- "$output"' EXIT

if [[ "$legacy" == 1 ]]; then
  git -C "$repo_root" show be1ebda:MuseShell/WebView.swift > "$output/LegacyWebView.swift"
  python3 - "$output/LegacyWebView.swift" "$output/LegacyDiagnosticsScript.swift" <<'PY'
from pathlib import Path
import sys
import textwrap

source = Path(sys.argv[1]).read_text(encoding="utf-8")
marker = 'let errorHook = """\n'
if source.count(marker) != 1:
    raise SystemExit("Legacy WebView errorHook marker does not match")
script = textwrap.dedent(source.split(marker, 1)[1].split('        """', 1)[0])
if '\\(' in script:
    raise SystemExit("Legacy errorHook unexpectedly depends on Swift interpolation")
Path(sys.argv[2]).write_text('let legacyDiagnosticsPageScript = #"""\n' + script + '\n"""#\n', encoding="utf-8")
PY
  sources=("$output/LegacyDiagnosticsScript.swift")
  compiler_options=(-framework WebKit -D LEGACY_AUTH_DIAGNOSTICS)
else
  sources=("$repo_root/MuseShell/AuthDiagnostics.swift")
  compiler_options=(-framework WebKit)
fi

if ! xcrun --sdk macosx swiftc \
  -target "$(uname -m)-apple-macosx12.0" \
  -swift-version 5 -parse-as-library \
  -module-cache-path "$output/module-cache" \
  "${compiler_options[@]}" "${sources[@]}" \
  "$repo_root/Tests/LoopbackHTTPServer.swift" \
  "$repo_root/Tests/AuthDiagnosticsTests.swift" \
  -o "$output/AuthDiagnosticsTests"; then
  echo "FAIL: diagnostics compilation failed; no tests were run." >&2
  exit 1
fi
if [[ ! -x "$output/AuthDiagnosticsTests" ]]; then
  echo "FAIL: diagnostics compiler produced no executable; no tests were run." >&2
  exit 1
fi
set +e
"$output/AuthDiagnosticsTests"
status=$?
set -e
if [[ "$expect_failure" == 1 ]]; then
  if [[ "$status" == 42 ]]; then
    echo "EXPECTED FAILURE CONFIRMED: legacy page hook has no authentication network diagnostics (exit 42)."
    exit 0
  fi
  echo "FAIL: expected diagnostic gap exit 42, received exit $status." >&2
  exit 1
fi
exit "$status"
