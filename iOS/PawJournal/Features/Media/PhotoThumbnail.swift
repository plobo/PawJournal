import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Decodes images at display size instead of full resolution.
///
/// A phone photo is ~12 MP; decoding one into a 64pt thumbnail costs ~48 MB of RAM to throw
/// away 99% of the pixels, and five of them at once in the composer's photo strip is enough
/// to jank the scroll. `CGImageSourceCreateThumbnailAtIndex` decodes straight to the target
/// size instead, so cost tracks what's on screen rather than what's on disk.
///
/// Returns a SwiftUI `Image` rather than a `UIImage` on purpose: `Image` is `Sendable` and
/// `UIImage` is not, so this is what lets the decode run off the main actor at all.
enum ThumbnailDecoder {
    /// `maxPixel` is the longest edge, in *pixels* — pass points × `displayScale`.
    nonisolated static func decode(data: Data, maxPixel: CGFloat) -> Image? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return decode(source: source, maxPixel: maxPixel)
    }

    nonisolated static func decode(fileAt url: URL, maxPixel: CGFloat) -> Image? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return decode(source: source, maxPixel: maxPixel)
    }

    private nonisolated static func decode(source: CGImageSource, maxPixel: CGFloat) -> Image? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,   // honor the EXIF orientation
            kCGImageSourceShouldCacheImmediately: true,         // decode here, not on first draw
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        // `decorative` because the photo has no alt text of its own — the surrounding view
        // supplies the accessibility label.
        return Image(decorative: cgImage, scale: 1)
    }

    /// Full-resolution, for the zoomable detail viewer (spec §4.4).
    nonisolated static func full(fileAt url: URL) -> Image? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        return Image(decorative: cgImage, scale: 1, orientation: orientation(of: source))
    }

    /// `CGImageSourceCreateImageAtIndex` hands back the raw pixels and ignores the EXIF
    /// orientation tag, so a photo taken in portrait arrives sideways unless we reapply it.
    /// (The thumbnail path doesn't need this — `kCGImageSourceCreateThumbnailWithTransform`
    /// bakes the rotation in for us.)
    private nonisolated static func orientation(of source: CGImageSource) -> Image.Orientation {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let raw = properties?[kCGImagePropertyOrientation] as? UInt32 ?? 1
        return switch CGImagePropertyOrientation(rawValue: raw) ?? .up {
        case .up: .up
        case .upMirrored: .upMirrored
        case .down: .down
        case .downMirrored: .downMirrored
        case .leftMirrored: .leftMirrored
        case .right: .right
        case .rightMirrored: .rightMirrored
        case .left: .left
        }
    }
}

/// Decodes image bytes to a `CGImage` at full resolution, for the quality gate (§7.4).
///
/// Separate from `ThumbnailDecoder`: that one deliberately throws pixels away, and measuring
/// blur on a thumbnail would measure the downsample rather than the photo.
enum ImageDecoder {
    nonisolated static func cgImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// JPEG bytes from a captured frame, for handing to `MediaRepository.attach`.
    nonisolated static func jpegData(from image: CGImage, quality: CGFloat = 0.9) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: quality,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

/// One photo in the composer's strip or the detail view's grid.
struct PhotoThumbnail: View {
    let source: Source
    var size: CGFloat = 72
    /// Set on the composer's strip; `nil` in the read-only detail view.
    var onRemove: (() -> Void)?

    enum Source {
        case data(Data)
        case file(URL)
    }

    @Environment(\.displayScale) private var displayScale
    @State private var image: Image?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let image {
                    image
                        .resizable()
                        .scaledToFill()
                } else {
                    Rectangle()
                        .fill(.quaternary)
                        .overlay {
                            Image(systemName: "photo")
                                .foregroundStyle(.tertiary)
                        }
                }
            }
            .frame(width: size, height: size)
            .clipShape(.rect(cornerRadius: Theme.Radius.card))

            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.6))
                        .font(.title3)
                }
                .padding(2)
                .accessibilityLabel("Remove photo")
            }
        }
        .task(id: taskId) { await load() }
    }

    /// Re-decode when the photo itself changes, not when the row merely redraws.
    private var taskId: String {
        switch source {
        case .data(let data): "data-\(data.count)-\(data.hashValue)"
        case .file(let url): "file-\(url.path)"
        }
    }

    private func load() async {
        let maxPixel = size * displayScale
        let source = source
        // Off the main actor: decoding five photos inline would block the composer's first
        // frame. `Image` is Sendable, which is why this can hop back at all.
        image = await Task.detached(priority: .userInitiated) {
            switch source {
            case .data(let data): ThumbnailDecoder.decode(data: data, maxPixel: maxPixel)
            case .file(let url): ThumbnailDecoder.decode(fileAt: url, maxPixel: maxPixel)
            }
        }.value
    }
}

extension PhotoThumbnail.Source: Sendable {}
