import Foundation
import ImageIO

/// The thumbnail extension's picture of a download not finished
/// ("x.jpg.part"): read by ImageIO through the file opened and checked
/// (`RegularFile.imageSource`), within the app's limits: at most
/// `largestPixels` (an Adam7-interlaced PNG is decoded whole however small
/// the thumbnail, 1 GB for 16 000 × 16 000) and `largestBytes`.
public enum DownloadPicture {
    /// The most pixels a picture may state (the app's `DecodedPicture.largestPixels`).
    public static let largestPixels = 64_000_000
    /// The largest file read (the app's `ArchiveStore.largestRead`).
    public static let largestBytes: UInt64 = 256 << 20

    /// The picture at most `width` pixels on its longest side; nil for a
    /// file that isn't a picture ImageIO reads, or beyond the limits.
    public static func thumbnail(of url: URL, width: Int) -> CGImage? {
        guard let source = RegularFile.imageSource(url, largestBytes: largestBytes), CGImageSourceGetType(source) != nil else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        guard let w = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              w > 0, h > 0, w <= largestPixels, h <= largestPixels, w * h <= largestPixels else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(width, 16)]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
