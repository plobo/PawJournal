#if DEBUG
import CoreGraphics
import Foundation

/// Synthetic photos for the debug probes.
///
/// Generated rather than bundled: a checked-in JPEG of a dog turd would be a binary blob nobody
/// can reason about, and whether it's "sharp enough" would be an opinion rather than a property.
/// This produces high-frequency detail at a mid exposure, which is what §7.4's gate measures.
///
/// `DEBUG` only — it must never be reachable from a shipping build.
enum DebugImageFactory {

    /// A photo that passes the quality gate: plenty of edges, nothing clipped.
    static func sharpJPEG(size: Int = 512) -> Data? {
        // Deterministic, so a probe failure is reproducible rather than a coin toss.
        var state: UInt64 = 20_260_715
        var pixels = [UInt8](repeating: 0, count: size * size)
        for index in pixels.indices {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            // Held to roughly 40–215 so neither the shadow nor the highlight clipping check
            // trips. The gate is doing its job; the probe just shouldn't fight it.
            pixels[index] = UInt8(40 + (state >> 33) % 176)
        }

        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(
                  width: size,
                  height: size,
                  bitsPerComponent: 8,
                  bitsPerPixel: 8,
                  bytesPerRow: size,
                  space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              )
        else { return nil }

        return ImageDecoder.jpegData(from: image)
    }
}
#endif
