import CoreGraphics
import Foundation

/// Tier 1 (spec §7.6). One multi-head model per subject; this is the seam they plug into.
///
/// **There are no real weights, by design.** §9: "In M6, build against a stubbed classifier. Do
/// not let the ML dataset problem block the app's architecture." The dataset doesn't exist yet
/// (§11 Q1 — it needs 2–5k veterinary-labeled images per subject), so `StubClassifier` returns
/// fixed outputs and everything downstream — rules, red flags, retrieval, the card — is real,
/// tested, and ready for weights.
protocol SubjectClassifier: Sendable {
    /// Version string for `AIAnalysis.modelBundleVersion` (§7.7), so a result stays interpretable
    /// after the model changes under it.
    var version: String { get }

    func classify(image: CGImage, subject: AnalysisSubject) async throws -> VisionFindings
}

enum ClassifierError: LocalizedError, Equatable {
    case unsupportedSubject(AnalysisSubject)
    case inferenceFailed

    var errorDescription: String? {
        switch self {
        case .unsupportedSubject(let subject): "No model is available for \(subject.rawValue)."
        case .inferenceFailed: "The photo couldn't be analyzed."
        }
    }
}

/// Fixed outputs, so the pipeline can be built and tested before real weights exist (§9).
///
/// Deliberately **not** random and not image-derived: a stub that guessed would make every test
/// downstream flaky, and a stub that pretended to look at pixels would be a lie that's hard to
/// spot later. It returns whatever it's told to return.
///
/// - Important: the defaults describe a **normal, healthy** result. That's the same discipline
///   the seed data follows (`SeedDataGenerator` never fabricates a §7.9 red flag): a developer
///   who opens the app to a hard `vetNow` on stub data learns to ignore `vetNow`.
struct StubClassifier: SubjectClassifier {
    var version = "vision-stub-0.0.0"

    /// What to return. Tests override these to drive a specific pipeline path.
    var findings: VisionFindings?
    /// Set to `.absent` to exercise the gatekeeper (acceptance criterion 4).
    var presence: HeadPrediction<SubjectPresence> = .init(label: .present, confidence: 0.97)

    init(version: String = "vision-stub-0.0.0", findings: VisionFindings? = nil) {
        self.version = version
        self.findings = findings
    }

    func classify(image: CGImage, subject: AnalysisSubject) async throws -> VisionFindings {
        if var findings {
            findings.subject = subject
            return findings
        }
        return Self.healthyFindings(for: subject, presence: presence)
    }

    /// The unremarkable answer for each subject.
    static func healthyFindings(
        for subject: AnalysisSubject,
        presence: HeadPrediction<SubjectPresence> = .init(label: .present, confidence: 0.97)
    ) -> VisionFindings {
        switch subject {
        case .stool:
            VisionFindings(
                subject: .stool,
                presence: presence,
                stoolConsistency: .init(label: .three, confidence: 0.88),
                stoolColor: .init(label: .normalBrown, confidence: 0.91),
                stoolContents: []
            )
        case .vomit:
            VisionFindings(
                subject: .vomit,
                presence: presence,
                vomitType: .init(label: .undigestedFood, confidence: 0.84)
            )
        case .behavior:
            VisionFindings(
                subject: .behavior,
                presence: presence,
                posture: .init(label: .normal, confidence: 0.79),
                gumColor: .init(label: .pinkNormal, confidence: 0.86)
            )
        }
    }
}

// MARK: - Preprocessing

/// §7.2 step 1: "Vision: orient, center-crop to the detected subject, resize to model input,
/// normalize."
///
/// Only the parts that don't need a model are here. Subject *detection* — the crop that makes
/// "center-crop to the detected subject" more than a center-crop — needs the gatekeeper, and it
/// lands with the real weights. Cropping to the middle is a reasonable stand-in precisely
/// because §7.4's framing overlay already asks the user to put the subject there.
enum VisionPreprocessor {
    /// MobileNetV3 / EfficientNet-Lite0 input (§7.6).
    static let modelInputSize = 224

    /// Center-crops to a square and resizes to the model's input.
    ///
    /// Square-crops rather than squashes: a stretched stool changes shape, and shape is one of
    /// the things the consistency head is reading.
    static func prepare(_ image: CGImage, size: Int = modelInputSize) -> CGImage? {
        guard let square = centerCropSquare(image) else { return nil }
        return resize(square, to: size)
    }

    static func centerCropSquare(_ image: CGImage) -> CGImage? {
        let side = min(image.width, image.height)
        let rect = CGRect(
            x: (image.width - side) / 2,
            y: (image.height - side) / 2,
            width: side,
            height: side
        )
        return image.cropping(to: rect)
    }

    static func resize(_ image: CGImage, to size: Int) -> CGImage? {
        guard let context = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        return context.makeImage()
    }
}
