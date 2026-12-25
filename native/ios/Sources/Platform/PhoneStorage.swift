#if os(iOS)
import Domain
import Foundation
import Handover
import ImageIO
import Session
import UniformTypeIdentifiers

/// The folder of SendCopy in the Files app, and images of other apps.
public struct PhoneStorage: PhoneFiles {
    private let folder: VisibleFolder

    public init(_ folder: URL = .documentsDirectory) { self.folder = VisibleFolder(folder) }

    public func url(of file: StoredFile) -> URL { folder.url(of: file) }
    public func publish(_ file: URL, name: String) throws -> StoredFile { try folder.publish(file, name: name) }

    public func text(in png: Data) -> String? { PngImage.isSafe(png) ? PictureText.read(png) : "" }

    public func png(of file: SharedFile) -> Data? {
        if let data = try? Data(contentsOf: file.url, options: .mappedIfSafe), PngImage.isSafe(data) { return Data(data) }
        // Refused before the memory of the image is used.
        guard let source = CGImageSourceCreateWithURL(file.url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let values = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = values[kCGImagePropertyPixelWidth] as? Int, let height = values[kCGImagePropertyPixelHeight] as? Int, PngImage.isAcceptable(width: width, height: height),
              let image = Self.image(source, side: max(width, height))
        else { return nil }
        let result = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(result, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, nil)
        return CGImageDestinationFinalize(target) ? result as Data : nil
    }

    /// Decodes a safe PNG, and not larger than needed.
    public static func image(_ png: Data, side: Int) -> CGImage? {
        guard PngImage.isSafe(png), let source = CGImageSourceCreateWithData(png as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return image(source, side: side)
    }

    /// Photos are often stored turned. This turns them back.
    private static func image(_ source: CGImageSource, side: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: side,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }
}
#endif
