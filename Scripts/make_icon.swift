import Foundation

// Writes the app icon PNG from the embedded base64 copy of the official Muse logo.
// Usage: swift make_icon.swift <output.png>
// Reads Scripts/icon_base64.txt under $SRCROOT (set by Xcode during the build).
let outputPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png"
let srcRoot = ProcessInfo.processInfo.environment["SRCROOT"] ?? "."
let b64Path = srcRoot + "/Scripts/icon_base64.txt"

let b64 = try String(contentsOfFile: b64Path, encoding: .utf8)
    .trimmingCharacters(in: .whitespacesAndNewlines)
guard let data = Data(base64Encoded: b64) else {
    fputs("icon base64 decode failed\n", stderr)
    exit(1)
}
try data.write(to: URL(fileURLWithPath: outputPath))
print("icon written: \(outputPath)")
