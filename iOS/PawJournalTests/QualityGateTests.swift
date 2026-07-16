import CoreGraphics
import Foundation
import Testing

@testable import PawJournal

/// Spec §7.4's quality gate, and **acceptance criterion 5**: "A blurry photo is rejected at the
/// quality gate with an actionable reason."
///
/// Everything here runs on synthetic images. That's a real limit and worth naming: these prove
/// the gate *discriminates* — that it separates sharp from blurred and correct from clipped, in
/// the right direction, with the right reason. They do **not** prove the thresholds are right
/// for a phone photo of stool on grass at dusk. Only real photos can do that (§11 Q1).
@Suite("QualityGate")
struct QualityGateTests {

    // MARK: - Blur (acceptance criterion 5)

    @Test("A sharp photo passes")
    func sharpImagePasses() throws {
        let image = try TestImage.noise(seed: 1)
        #expect(QualityGate.evaluate(image) == .pass)
    }

    @Test("A blurry photo is rejected, and the reason tells the user what to do")
    func blurryImageIsRejectedWithActionableReason() throws {
        // Acceptance criterion 5. The same content as the sharp case, blurred — so what's being
        // measured is the blur and nothing else.
        let image = try TestImage.noise(seed: 1, blurRadius: 8)
        let verdict = QualityGate.evaluate(image)

        #expect(verdict == .fail(.tooBlurry))

        // "Actionable" is the criterion's word, and it's the whole point: a bare "Too blurry"
        // leaves the user to guess. The message has to say what to *do*.
        let message = try #require(verdict.reason?.userMessage)
        #expect(message.contains("focus"))
        #expect(message.contains("hold still"))
    }

    @Test("A flat, featureless frame is rejected as blurry")
    func flatImageIsRejected() throws {
        // A mid-grey wall has no edges at all, so its Laplacian variance is ~0. There's nothing
        // to analyze, and a classifier handed this would invent something.
        let image = try TestImage.solid(gray: 128)
        #expect(QualityGate.evaluate(image) == .fail(.tooBlurry))
    }

    // MARK: - Exposure

    @Test("A photo crushed to black is rejected as too dark, not as blurry")
    func darkImageIsRejectedAsDark() throws {
        // A black frame is also low-variance, so a gate that checked blur first would tell the
        // user to hold still — when the actual fix is the torch. The reason has to name the
        // real problem.
        let image = try TestImage.solid(gray: 2)
        let verdict = QualityGate.evaluate(image)

        #expect(verdict == .fail(.tooDark))
        #expect(try #require(verdict.reason?.userMessage).contains("torch"))
    }

    @Test("A blown-out photo is rejected as too bright")
    func brightImageIsRejectedAsBright() throws {
        let image = try TestImage.solid(gray: 254)
        let verdict = QualityGate.evaluate(image)

        #expect(verdict == .fail(.tooBright))
        #expect(try #require(verdict.reason?.userMessage).contains("sun"))
    }

    @Test("Detail that survives in a dim frame still passes")
    func darkButLegibleImagePasses() throws {
        // Being dark isn't the same as being clipped. A photo taken indoors is legitimately
        // dim, and rejecting it would refuse most real captures — the gate keys on clipping,
        // which is what actually destroys detail.
        let image = try TestImage.noise(seed: 3, brightness: 0.45)
        #expect(QualityGate.evaluate(image) == .pass)
    }

    // MARK: - Burst (§7.4)

    @Test("Sharpness scores sharper images higher")
    func sharpnessOrdersImages() throws {
        let sharp = try #require(QualityGate.sharpness(try TestImage.noise(seed: 2)))
        let soft = try #require(QualityGate.sharpness(try TestImage.noise(seed: 2, blurRadius: 3)))
        let blurred = try #require(QualityGate.sharpness(try TestImage.noise(seed: 2, blurRadius: 10)))

        #expect(sharp > soft)
        #expect(soft > blurred)
    }

    @Test("The burst picks the sharpest of three frames")
    func burstPicksSharpest() throws {
        // §7.4: "Capture 3 frames in a burst and pick the sharpest." Hand-holding at macro
        // distance means one frame is usually better and the user can't tell which.
        let sharp = try TestImage.noise(seed: 4)
        let frames = [
            try TestImage.noise(seed: 4, blurRadius: 6),
            sharp,
            try TestImage.noise(seed: 4, blurRadius: 3),
        ]

        let picked = try #require(QualityGate.sharpest(of: frames))
        #expect(QualityGate.sharpness(picked) == QualityGate.sharpness(sharp))
    }

    @Test("An empty burst yields nothing rather than crashing")
    func emptyBurstIsNil() {
        #expect(QualityGate.sharpest(of: []) == nil)
    }

    // MARK: - Normalization

    @Test("The same photo scores the same regardless of its resolution")
    func sharpnessIsResolutionNormalized() throws {
        // Laplacian variance scales with resolution, so without normalizing to a fixed working
        // size a single threshold would mean different things on a 12 MP camera and a 48 MP one
        // — and the gate would quietly get stricter as phones got better.
        //
        // Both sizes are above the 512 working size, which is the real case: every phone photo
        // scales *down* onto the same ruler. Square size scales with the image so the two carry
        // identical visual content.
        let smaller = try TestImage.checkerboard(size: 1024, squareSize: 32)
        let larger = try TestImage.checkerboard(size: 2048, squareSize: 64)

        let smallerScore = try #require(QualityGate.sharpness(smaller))
        let largerScore = try #require(QualityGate.sharpness(larger))

        // Same content at 4× the pixels: the scores should be close, not 4× apart.
        let ratio = smallerScore / largerScore
        #expect(ratio > 0.7 && ratio < 1.4, "scores diverged: \(smallerScore) vs \(largerScore)")
    }

    @Test("An image below the working size is measured on the same ruler, not its own")
    func smallImagesAreUpscaledOntoTheSameRuler() throws {
        // Documents the up-scaling branch. A `min(1, …)` in the resize would leave this at its
        // native 128px and measure it on a different ruler than every other photo — so a single
        // threshold would silently mean two things.
        let tiny = try TestImage.checkerboard(size: 128, squareSize: 4)
        let score = try #require(QualityGate.sharpness(tiny))

        // Interpolation invents no detail, so this scores *lower* than the same content shot at
        // a real resolution — and being rejected is the right answer: 128px of stool hasn't got
        // enough detail to grade.
        let full = try #require(QualityGate.sharpness(try TestImage.checkerboard(size: 1024, squareSize: 32)))
        #expect(score < full)
    }

    @Test("Thresholds are configurable, so tuning doesn't mean editing the gate")
    func thresholdsAreConfigurable() throws {
        let image = try TestImage.noise(seed: 5, blurRadius: 8)
        #expect(QualityGate.evaluate(image) == .fail(.tooBlurry))

        // The defaults are placeholders pending a real dataset (§11 Q1); tuning them must not
        // require touching the gate itself.
        var lenient = QualityGate.Thresholds.default
        lenient.minimumLaplacianVariance = 0
        #expect(QualityGate.evaluate(image, thresholds: lenient) == .pass)
    }
}

// MARK: - Synthetic images

/// Generated rather than fixtured: a checked-in JPEG of a blurry dog turd would be a binary blob
/// nobody can reason about, and its "blurriness" would be an opinion. These are constructed so
/// the property under test is the only thing that varies.
private enum TestImage {

    static func solid(gray: UInt8, size: Int = 256) throws -> CGImage {
        try make(size: size) { _, _ in gray }
    }

    /// Deterministic value noise — high-frequency detail, which is what a sharp photo has and a
    /// blurred one doesn't. Seeded so a failure is reproducible.
    ///
    /// - Parameters:
    ///   - blurRadius: box-blur radius in pixels. 0 leaves it sharp.
    ///   - brightness: scales the result, for the dim-but-legible case.
    static func noise(seed: UInt64, size: Int = 256, blurRadius: Int = 0, brightness: Double = 1) throws -> CGImage {
        var random = SplitMix64(seed: seed)
        var values = (0..<(size * size)).map { _ in Double(random.next() % 256) }

        if blurRadius > 0 {
            values = boxBlur(values, size: size, radius: blurRadius)
        }

        // Brightness is applied after the blur so the two cases stay independent — scaling
        // first would change the variance too and confound what the test measures.
        let pixels = values.map { value -> UInt8 in
            UInt8(max(0, min(255, (value * brightness).rounded())))
        }
        return try make(size: size) { x, y in pixels[y * size + x] }
    }

    /// Hard edges at a known spatial frequency — `squareSize` scales with `size` so the two
    /// resolutions carry the same visual content.
    static func checkerboard(size: Int, squareSize: Int) throws -> CGImage {
        try make(size: size) { x, y in
            ((x / squareSize) + (y / squareSize)) % 2 == 0 ? 30 : 225
        }
    }

    /// Separable: a box blur is the same horizontally then vertically as it is in one 2D pass,
    /// at O(n·r) instead of O(n·r²). The naive version made this suite take ~50 seconds in a
    /// Debug build, which is long enough that people stop running it.
    private static func boxBlur(_ values: [Double], size: Int, radius: Int) -> [Double] {
        func blurRows(_ input: [Double]) -> [Double] {
            var output = [Double](repeating: 0, count: input.count)
            for y in 0..<size {
                for x in 0..<size {
                    var sum = 0.0
                    var count = 0.0
                    for dx in -radius...radius {
                        let sx = x + dx
                        guard sx >= 0, sx < size else { continue }
                        sum += input[y * size + sx]
                        count += 1
                    }
                    output[y * size + x] = sum / count
                }
            }
            return output
        }

        func transpose(_ input: [Double]) -> [Double] {
            var output = [Double](repeating: 0, count: input.count)
            for y in 0..<size {
                for x in 0..<size {
                    output[x * size + y] = input[y * size + x]
                }
            }
            return output
        }

        // Blur rows, transpose, blur rows again (= columns), transpose back.
        return transpose(blurRows(transpose(blurRows(values))))
    }

    private static func make(size: Int, pixel: (Int, Int) -> UInt8) throws -> CGImage {
        var pixels = [UInt8](repeating: 0, count: size * size)
        for y in 0..<size {
            for x in 0..<size {
                pixels[y * size + x] = pixel(x, y)
            }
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
        else {
            throw TestImageError.couldNotCreate
        }
        return image
    }

    enum TestImageError: Error { case couldNotCreate }
}

/// The same generator `SeedDataGenerator` uses, so seeded test data behaves consistently across
/// the suite.
private struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
