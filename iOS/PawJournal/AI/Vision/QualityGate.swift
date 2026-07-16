import Accelerate
import CoreGraphics
import Foundation

/// Refuses to analyze a photo that can't support an answer (spec §7.4).
///
/// The premise is §7.4's title — garbage in, garbage out. A blurry or blown-out photo doesn't
/// produce *no* answer from a classifier, it produces a **confident wrong** one, and a confident
/// wrong answer about a sick dog is the worst thing this app could do. So the gate runs first,
/// and failure is a specific, actionable refusal rather than a shrug.
///
/// A leaf: pure functions over a `CGImage`, no model, no store, no UI (§3's layering rule).
/// The same gate covers both the camera and the gallery path, which §7.4 requires explicitly.
enum QualityGate {

    // MARK: - Verdict

    enum Verdict: Equatable {
        case pass
        case fail(Reason)

        var isPass: Bool { self == .pass }
        var reason: Reason? {
            if case .fail(let reason) = self { return reason }
            return nil
        }
    }

    /// §7.4: "refuse with a specific reason ... rather than analyzing garbage and returning a
    /// confident wrong answer." Every message names what's wrong *and* what to do about it —
    /// "Too blurry" alone leaves the user to guess.
    enum Reason: Equatable, CaseIterable {
        case tooBlurry
        case tooDark
        case tooBright
        case unreadable

        var userMessage: String {
            switch self {
            case .tooBlurry:
                "Too blurry — tap the subject to focus, hold still, and try again."
            case .tooDark:
                "Too dark to see detail — turn on the torch or move somewhere brighter."
            case .tooBright:
                "Too bright — the detail is washed out. Move out of direct sun or shade the subject."
            case .unreadable:
                "That photo couldn't be read. Try taking another."
            }
        }
    }

    // MARK: - Thresholds

    /// - Important: **These numbers are placeholders and need tuning against real photos.**
    ///   They were chosen to separate obviously-bad images from obviously-good ones on synthetic
    ///   test data, which is not the same as being right for a phone photo of stool on grass at
    ///   dusk. Tune them when §11 Q1's labeled dataset exists — the same photos that train the
    ///   classifier are the ones that should calibrate this. Erring loose is deliberate for now:
    ///   a false reject is a mild annoyance the user can retry past, while a false accept feeds
    ///   the classifier garbage and yields a confidently wrong urgency.
    struct Thresholds: Sendable, Equatable {
        /// Variance of the Laplacian, below which we call it blurry. Scale-dependent, which is
        /// why everything is measured at `workingSize` rather than native resolution.
        var minimumLaplacianVariance: Double = 55

        /// Fraction of pixels crushed to black before we call it underexposed.
        var maximumShadowClipping: Double = 0.60
        /// Fraction of pixels blown to white before we call it overexposed.
        var maximumHighlightClipping: Double = 0.35

        /// Mean luminance bounds (0–255). Catches a flat, evenly-dim frame that clips nothing.
        var minimumMeanLuminance: Double = 25
        var maximumMeanLuminance: Double = 242

        /// The longest edge, in pixels, everything is measured at.
        ///
        /// Laplacian variance scales with resolution and with how much fine detail survives
        /// downsampling, so a threshold tuned on a 12 MP photo means nothing on a 2 MP one.
        /// Normalizing to a fixed size is what makes a single threshold defensible across
        /// devices — and it's much cheaper than convolving 12 million pixels.
        var workingSize: Int = 512

        static let `default` = Thresholds()
    }

    // MARK: - Entry point

    /// Blur and exposure only.
    ///
    /// §7.4 also asks for an "is this even a dog-relevant subject?" gatekeeper classifier — that
    /// one is a Core ML model and lands with M6, which is where acceptance criterion 4 (a photo
    /// of a *sandwich* must not return a confident stool grade) is tested. It composes in front
    /// of this: subject check first, then these. Nothing here needs to change for it.
    static func evaluate(_ image: CGImage, thresholds: Thresholds = .default) -> Verdict {
        guard let luminance = LuminanceBuffer(image: image, maxEdge: thresholds.workingSize) else {
            return .fail(.unreadable)
        }

        // Exposure before blur, deliberately. A frame that's crushed to black is also,
        // technically, low-variance — reporting "too blurry" for a photo taken in the dark sends
        // the user off to hold their hands steadier when the actual fix is the torch.
        let exposure = luminance.exposure()
        if exposure.shadowClipping > thresholds.maximumShadowClipping
            || exposure.meanLuminance < thresholds.minimumMeanLuminance {
            return .fail(.tooDark)
        }
        if exposure.highlightClipping > thresholds.maximumHighlightClipping
            || exposure.meanLuminance > thresholds.maximumMeanLuminance {
            return .fail(.tooBright)
        }

        guard let variance = luminance.laplacianVariance() else { return .fail(.unreadable) }
        if variance < thresholds.minimumLaplacianVariance {
            return .fail(.tooBlurry)
        }

        return .pass
    }

    // MARK: - Burst

    /// Variance of the Laplacian — higher is sharper. `nil` if the image can't be read.
    ///
    /// Comparable only between images measured at the same `workingSize`, which is the whole
    /// reason that's a fixed setting rather than a per-call argument.
    static func sharpness(_ image: CGImage, thresholds: Thresholds = .default) -> Double? {
        LuminanceBuffer(image: image, maxEdge: thresholds.workingSize)?.laplacianVariance()
    }

    /// §7.4: "Capture 3 frames in a burst and pick the sharpest. Cheap, meaningfully improves
    /// results." Hand-holding a phone at macro distance means one of three frames is usually
    /// noticeably better than the other two, and the user can't tell which.
    static func sharpest(of images: [CGImage], thresholds: Thresholds = .default) -> CGImage? {
        images
            .compactMap { image -> (CGImage, Double)? in
                guard let score = sharpness(image, thresholds: thresholds) else { return nil }
                return (image, score)
            }
            .max { $0.1 < $1.1 }?
            .0
    }
}

// MARK: - Luminance

/// An 8-bit grayscale copy of an image, downsampled to a fixed working size.
///
/// One conversion, reused by every measurement — decoding the image once per metric would be
/// most of the cost of the gate.
private struct LuminanceBuffer {
    let pixels: [UInt8]
    let width: Int
    let height: Int

    /// Draws the image into a grayscale context, which does the colour conversion and the
    /// resample in one step. The device grey space keeps this deterministic — a colour-managed
    /// conversion would make the numbers depend on the source image's profile, and thresholds
    /// that shift with an embedded ICC profile are not thresholds.
    ///
    /// The longest edge is scaled to `maxEdge` **in both directions**, not just downward. A
    /// `min(1, …)` here would leave anything smaller at its native size, and then a single
    /// Laplacian threshold would mean two different things depending on the source — the exact
    /// thing normalizing is supposed to prevent. Every real phone photo is larger than this and
    /// only ever scales down; the up-scaling branch exists so a small gallery import is still
    /// measured on the same ruler. Such an image legitimately scores as blurry: interpolation
    /// invents no detail, and a 320×240 photo of a stool genuinely hasn't got enough to grade.
    init?(image: CGImage, maxEdge: Int) {
        let scale = Double(maxEdge) / Double(max(image.width, image.height))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))

        var pixels = [UInt8](repeating: 0, count: width * height)
        let success: Bool = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width,
                      space: CGColorSpaceCreateDeviceGray(),
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  )
            else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }

        guard success else { return nil }
        self.pixels = pixels
        self.width = width
        self.height = height
    }

    // MARK: Exposure

    struct Exposure {
        /// Fraction of pixels at the very bottom of the range.
        var shadowClipping: Double
        /// Fraction at the very top.
        var highlightClipping: Double
        var meanLuminance: Double
    }

    /// §7.4's "exposure (histogram clipping)".
    func exposure() -> Exposure {
        var histogram = [vImagePixelCount](repeating: 0, count: 256)
        var pixels = pixels
        pixels.withUnsafeMutableBufferPointer { pixelPointer in
            var buffer = vImage_Buffer(
                data: pixelPointer.baseAddress,
                height: vImagePixelCount(height),
                width: vImagePixelCount(width),
                rowBytes: width
            )
            histogram.withUnsafeMutableBufferPointer { histogramPointer in
                _ = vImageHistogramCalculation_Planar8(
                    &buffer,
                    histogramPointer.baseAddress!,
                    vImage_Flags(kvImageNoFlags)
                )
            }
        }

        let total = Double(width * height)
        // The extremes, not the dark/light ends generally: a photo can be legitimately dark
        // without being *clipped*, and clipping is what actually destroys the detail a
        // classifier needs.
        let shadows = histogram[0...2].reduce(0, +)
        let highlights = histogram[253...255].reduce(0, +)
        let weightedSum = histogram.enumerated().reduce(into: 0.0) { sum, bin in
            sum += Double(bin.offset) * Double(bin.element)
        }

        return Exposure(
            shadowClipping: Double(shadows) / total,
            highlightClipping: Double(highlights) / total,
            meanLuminance: weightedSum / total
        )
    }

    // MARK: Blur

    /// Variance of the Laplacian — the standard cheap focus measure. A sharp image has strong
    /// second derivatives at its edges and so a wide spread; a blurred one has its edges smeared
    /// and the spread collapses.
    ///
    /// Computed in float, not `Planar8`: the Laplacian is signed, and an 8-bit convolution
    /// clamps every negative response to zero — which throws away half the signal and makes a
    /// blurry image and a sharp one look far more alike than they are.
    func laplacianVariance() -> Double? {
        let count = width * height
        guard count > 4 else { return nil }   // a kernel needs something to bite on

        var source = [Float](repeating: 0, count: count)
        vDSP_vfltu8(pixels, 1, &source, 1, vDSP_Length(count))

        var destination = [Float](repeating: 0, count: count)
        // The 4-neighbour discrete Laplacian.
        var kernel: [Float] = [
            0, 1, 0,
            1, -4, 1,
            0, 1, 0,
        ]

        let ok = source.withUnsafeMutableBufferPointer { sourcePointer -> Bool in
            destination.withUnsafeMutableBufferPointer { destinationPointer -> Bool in
                var sourceBuffer = vImage_Buffer(
                    data: sourcePointer.baseAddress,
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: width * MemoryLayout<Float>.size
                )
                var destinationBuffer = vImage_Buffer(
                    data: destinationPointer.baseAddress,
                    height: vImagePixelCount(height),
                    width: vImagePixelCount(width),
                    rowBytes: width * MemoryLayout<Float>.size
                )
                let error = vImageConvolve_PlanarF(
                    &sourceBuffer,
                    &destinationBuffer,
                    nil,
                    0, 0,
                    &kernel,
                    3, 3,
                    0,
                    vImage_Flags(kvImageEdgeExtend)
                )
                return error == kvImageNoError
            }
        }
        guard ok else { return nil }

        // Var(X) = E[X²] − E[X]². One pass each, rather than two passes and a temporary.
        let mean = vDSP.mean(destination)
        let meanSquare = vDSP.meanSquare(destination)
        return Double(meanSquare - mean * mean)
    }
}
