#if canImport(Vision)
import CoreGraphics
import Foundation
import ImageIO
import Vision

/// Reads the text in a picture for the search of the history, on the Mac and on the iPhone. It runs on the device alone.
public enum PictureText {
    /// Larger pictures use a lot of memory, and hardly anybody searches them for text.
    private static let maxPixels = 40_000_000
    /// Vision makes a large picture smaller, and then it misses text of a normal size. So it gets parts of at most this side.
    /// Parts of 2048 pixels still lost all lines of some pictures, and smaller parts take longer.
    private static let partSide = 1280
    /// Higher than a line of text, so that each line is complete in one of two parts.
    private static let overlap = 160

    /// Blocks for a moment. The first call of a new version of the app can take half a minute, because the system
    /// prepares its model then. Empty when the picture has no text, and nil when the system cannot read it now.
    public static func read(_ png: Data) -> String? {
        autoreleasepool {
            guard let picture = decode(png) else { return "" }
            var lines: [String] = []
            for y in starts(picture.height) {
                for x in starts(picture.width) {
                    guard let part = picture.cropping(to: CGRect(x: x, y: y, width: partSide, height: partSide)), let found = autoreleasepool(invoking: { recognize(part) })
                    else { return nil }
                    // Neighbours share the lines of their overlap.
                    lines += found.filter { !lines.contains($0) }
                }
            }
            return lines.joined(separator: "\n")
        }
    }

    /// Where the parts of one direction begin. The last one ends at the edge, so all have the same size.
    static func starts(_ length: Int) -> [Int] {
        guard length > partSide else { return [0] }
        let step = partSide - overlap
        let count = (length - overlap + step - 1) / step
        return (0..<count).map { $0 * (length - partSide) / (count - 1) }
    }

    private static func recognize(_ part: CGImage) -> [String]? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages((try? request.supportedRecognitionLanguages()) ?? [], for: Locale.preferredLanguages)
        // The text can also be in a language that the user did not set up.
        request.automaticallyDetectsLanguage = true
        do { try VNImageRequestHandler(cgImage: part).perform([request]) } catch { return nil }
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    /// The languages of the user that the system can read, and English, because it is on most screens.
    static func languages(_ supported: [String], for preferred: [String]) -> [String] {
        var result: [String] = []
        for language in preferred + ["en-US"] {
            let code = language.split(separator: "-").first
            let match = supported.first { language.hasPrefix($0) } ?? supported.first { $0.split(separator: "-").first == code }
            if let match, !result.contains(match) { result.append(match) }
        }
        return result
    }

    private static func decode(_ png: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(png as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= maxPixels / height
        else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}
#endif
