import AppKit
import Foundation

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let copyURL = root.appendingPathComponent("app-store-screenshots/copy.json")
let copy = try JSONDecoder().decode([String: [[String]]].self, from: Data(contentsOf: copyURL))
let fm = FileManager.default
let names = ["01_History", "02_Devices", "03_Transfers", "04_Pairing", "05_Settings"]

func color(_ hex: UInt32) -> NSColor {
    NSColor(calibratedRed: CGFloat((hex >> 16) & 255)/255, green: CGFloat((hex >> 8) & 255)/255, blue: CGFloat(hex & 255)/255, alpha: 1)
}

func render(source: URL, destination: URL, width: Int, height: Int, title: String, subtitle: String, index: Int, desktop: Bool, subtitleTop: CGFloat = 0.125) throws {
    guard let input = NSImage(contentsOf: source),
          let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw CocoaError(.fileReadCorruptFile) }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    let w = CGFloat(width), h = CGFloat(height)
    let palettes: [(UInt32, UInt32)] = [(0xEAF4FF,0xAFCBFF),(0xE8F8F5,0xA6E4D8),(0xF1ECFF,0xC7B6FF),(0xFFF1E5,0xFFD0AA),(0xEAF4FF,0xB9D9FF)]
    let palette = palettes[index % palettes.count]
    NSGradient(starting: color(palette.0), ending: color(palette.1))!.draw(in: NSRect(x:0,y:0,width:w,height:h), angle: 55)
    func label(_ text: String, y: CGFloat, size: CGFloat, weight: NSFont.Weight, ink: NSColor, maxWidth: CGFloat) {
        var font = NSFont.systemFont(ofSize: size, weight: weight)
        while (text as NSString).size(withAttributes: [.font:font]).width > maxWidth && font.pointSize > 12 {
            font = NSFont.systemFont(ofSize: font.pointSize - 1, weight: weight)
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [.font:font,.foregroundColor:ink,.paragraphStyle:paragraph]
        let textHeight = font.ascender-font.descender+12
        let rect = NSRect(x:(w-maxWidth)/2,y:h-y-textHeight,width:maxWidth,height:textHeight)
        (text as NSString).draw(in:rect,withAttributes:attrs)
    }
    let unit = min(w, h)
    label("SENDCOPY", y:h*0.025, size:unit*0.024, weight:.semibold, ink:color(0x245AA8), maxWidth:w*0.9)
    label(title, y:h*0.065, size:unit*0.063, weight:.bold, ink:color(0x142B50), maxWidth:w*0.9)
    label(subtitle, y:h*subtitleTop, size:unit*0.029, weight:.medium, ink:color(0x304A70), maxWidth:w*0.9)
    let aspect = input.size.width / input.size.height
    let maxW = w * (desktop ? 0.86 : 0.89)
    let maxH = h * (desktop ? 0.73 : 0.79)
    let iw = min(maxW, maxH * aspect), ih = iw / aspect
    let rect = NSRect(x:(w-iw)/2,y:h-(h*0.19+(maxH-ih)/2)-ih,width:iw,height:ih)
    let radius = min(iw,ih) * (desktop ? 0.018 : 0.04)
    let shape = NSBezierPath(roundedRect:rect,xRadius:radius,yRadius:radius)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = color(0x294D82).withAlphaComponent(0.26)
    shadow.shadowBlurRadius = unit*0.035
    shadow.shadowOffset = NSSize(width:0,height:-unit*0.012)
    shadow.set()
    color(0xFFFFFF).setFill()
    shape.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.saveGraphicsState()
    shape.addClip()
    // Draw the source upright inside the flipped canvas.
    input.draw(in:rect,from:.zero,operation:.sourceOver,fraction:1,respectFlipped:false,hints:[.interpolation:NSImageInterpolation.high])
    NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.restoreGraphicsState()
    guard let png = bitmap.representation(using:.png,properties:[:]) else { throw CocoaError(.fileWriteUnknown) }
    try fm.createDirectory(at:destination.deletingLastPathComponent(),withIntermediateDirectories:true)
    try png.write(to:destination,options:.atomic)
}

/// The Microsoft Store shows the same pictures for every language of the package, which is English.
func renderWindows() throws {
    let lines = try JSONDecoder().decode([[String]].self, from: Data(contentsOf: root.appendingPathComponent("app-store-screenshots/copy-windows.json")))
    for (index, name) in ["01_History", "02_Devices", "03_Transfers", "04_Pairing", "05_Panel"].enumerated() {
        let destination = root.appendingPathComponent("app-store-screenshots/export/windows/en-US/\(name).png")
        try render(source:root.appendingPathComponent("screenshots/windows/en-US/\(name).png"),destination:destination,width:1920,height:1080,
                   title:lines[index][0],subtitle:lines[index][1],index:index,desktop:true,subtitleTop:0.142)
        print(destination.path)
    }
}

if CommandLine.arguments.dropFirst().first == "windows" {
    try renderWindows()
    exit(0)
}

for locale in ["en-US","tr-TR"] {
    guard let lines = copy[locale] else { continue }
    for device in ["phone","tablet","mac"] {
        // Turkish Mac captures are unavailable. Export only matching source locales.
        if device == "mac" && locale != "en-US" { continue }
        for index in 0..<(device == "mac" ? 4 : 5) {
            let name = names[index]
            let source: URL
            let folder: String
            let width: Int
            let height: Int
            let platform: String
            switch device {
            case "phone":
                source = root.appendingPathComponent("screenshots/apple/\(locale)/iPhone 17 Pro Max-\(name).png")
                folder = "APP_IPHONE_67"; width = 1320; height = 2868; platform = "ios"
            case "tablet":
                source = root.appendingPathComponent("screenshots/apple/\(locale)/iPad Pro 13-inch (M5)-\(name).png")
                folder = "APP_IPAD_PRO_3GEN_129"; width = 2064; height = 2752; platform = "ios"
            default:
                // Mac has no Pairing slide.
                let macName = index == 3 ? "04_Settings" : name
                source = root.appendingPathComponent("screenshots/apple/macos/\(locale)/\(macName).png")
                folder = "APP_DESKTOP"; width = 2880; height = 1800; platform = "macos"
            }
            let outputName = device == "mac" && index == 3 ? "04_Settings" : name
            let destination = root.appendingPathComponent("app-store-screenshots/export/\(platform)/\(locale)/\(folder)/\(outputName).png")
            let line = lines[device == "mac" && index == 3 ? 4 : index]
            try render(source:source,destination:destination,width:width,height:height,title:line[0],subtitle:line[1],index:index,desktop:device == "mac")
            print(destination.path)
        }
    }
}
