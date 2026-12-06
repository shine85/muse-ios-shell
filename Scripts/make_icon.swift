import AppKit

// Generates the 1024x1024 app icon (navy-to-blue gradient + white bold "M").
// Usage: swift make_icon.swift <output.png>
let outputPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png"
let size = NSSize(width: 1024, height: 1024)

let image = NSImage(size: size)
image.lockFocus()

let start = NSColor(calibratedRed: 27.0 / 255.0, green: 42.0 / 255.0, blue: 107.0 / 255.0, alpha: 1)
let end = NSColor(calibratedRed: 51.0 / 255.0, green: 102.0 / 255.0, blue: 230.0 / 255.0, alpha: 1)
if let gradient = NSGradient(starting: start, ending: end) {
    gradient.draw(from: NSPoint(x: 0, y: size.height), to: NSPoint(x: size.width, y: 0), options: [])
}

let text = "M" as NSString
let font = NSFont.boldSystemFont(ofSize: 560)
let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
let textSize = text.size(withAttributes: attrs)
let origin = NSPoint(x: (size.width - textSize.width) / 2, y: (size.height - textSize.height) / 2)
text.draw(at: origin, withAttributes: attrs)

image.unlockFocus()

guard let tiff = image.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else {
    fputs("failed to render icon\n", stderr)
    exit(1)
}
try png.write(to: URL(fileURLWithPath: outputPath))
print("icon written: \(outputPath)")
