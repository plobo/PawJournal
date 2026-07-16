import AVFoundation
import CoreGraphics
import SwiftUI

/// The capture screen (spec §7.4): live preview, framing overlay with subject-specific guidance,
/// tap to focus and lock exposure, torch, and a shutter that fires a 3-frame burst and runs the
/// quality gate before handing anything back.
///
/// A rejected photo never becomes an entry attachment — that's the point of §7.4. The user gets
/// the specific reason and the shot they took, and decides whether to retry or use it anyway.
struct CaptureView: View {
    let subject: CaptureSubject
    /// Handed the accepted image. The caller encodes and attaches it.
    let onCapture: (CGImage) -> Void

    @State private var camera = CameraController()
    @State private var rejection: Rejection?
    @State private var focusIndicator: CGPoint?

    @Environment(\.dismiss) private var dismiss

    struct Rejection: Identifiable {
        let id = UUID()
        let image: CGImage
        let reason: QualityGate.Reason
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch camera.state {
            case .running:
                preview
            case .denied:
                permissionDenied
            case .unavailable(let message):
                unavailable(message)
            case .idle, .starting:
                ProgressView().tint(.white)
            }
        }
        .task { await camera.start() }
        .onDisappear { camera.stop() }
        .sheet(item: $rejection) { rejection in
            RejectionSheet(
                rejection: rejection,
                onRetry: { self.rejection = nil },
                onUseAnyway: {
                    onCapture(rejection.image)
                    self.rejection = nil
                    dismiss()
                }
            )
            .presentationDetents([.medium])
        }
    }

    // MARK: - Preview

    private var preview: some View {
        GeometryReader { proxy in
            ZStack {
                CameraPreview(session: camera.session) { normalizedPoint, layerPoint in
                    camera.focus(at: normalizedPoint)
                    showFocusIndicator(at: layerPoint)
                }
                .ignoresSafeArea()

                FramingOverlay(subject: subject, size: proxy.size)
                    .allowsHitTesting(false)

                if let focusIndicator {
                    FocusIndicator()
                        .position(focusIndicator)
                        .allowsHitTesting(false)
                }

                VStack {
                    guidance
                    Spacer()
                    controls
                }
            }
        }
    }

    /// §7.4: "Show a framing overlay with subject-specific guidance."
    private var guidance: some View {
        Text(subject.guidance)
            .font(Theme.Typography.entryDetail)
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(Theme.Spacing.md)
            .background(.black.opacity(0.5), in: .rect(cornerRadius: Theme.Radius.card))
            .padding(.horizontal, Theme.Spacing.xl)
            .padding(.top, Theme.Spacing.lg)
    }

    private var controls: some View {
        HStack {
            Button {
                camera.toggleTorch()
            } label: {
                Image(systemName: camera.isTorchOn ? "bolt.fill" : "bolt.slash.fill")
                    .font(.title2)
                    .foregroundStyle(camera.isTorchOn ? .yellow : .white)
                    .frame(width: 56, height: 56)
                    .background(.black.opacity(0.4), in: .circle)
            }
            .accessibilityLabel(camera.isTorchOn ? "Turn torch off" : "Turn torch on")

            Spacer()

            Button(action: capture) {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 72, height: 72)
                    Circle().fill(.white).frame(width: 60, height: 60)
                    if camera.isCapturing {
                        ProgressView().tint(.black)
                    }
                }
            }
            .disabled(camera.isCapturing)
            .accessibilityLabel("Take photo")

            Spacer()

            Button("Cancel") { dismiss() }
                .foregroundStyle(.white)
                .frame(width: 56, height: 56)
        }
        .padding(.horizontal, Theme.Spacing.xl)
        .padding(.bottom, Theme.Spacing.xl)
    }

    // MARK: - States

    private var permissionDenied: some View {
        ContentUnavailableView {
            Label("Camera access is off", systemImage: "camera.fill")
        } description: {
            Text("PawJournal needs the camera to photograph your dog's stool, vomit, or behavior. Turn it on in Settings.")
        } actions: {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("Cancel") { dismiss() }
        }
        .preferredColorScheme(.dark)
    }

    private func unavailable(_ message: String) -> some View {
        ContentUnavailableView {
            Label("Camera unavailable", systemImage: "camera.badge.ellipsis")
        } description: {
            // The simulator lands here every time: there's no camera, so the session can't
            // configure. The gallery path in the composer is the way to attach a photo there.
            Text(message)
        } actions: {
            Button("Cancel") { dismiss() }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Actions

    private func capture() {
        Task {
            guard let image = try? await camera.captureBurst() else { return }

            // §7.4: the gate runs before anything is analyzed or attached. Refusing with a
            // reason beats analyzing garbage and returning a confident wrong answer.
            switch QualityGate.evaluate(image) {
            case .pass:
                onCapture(image)
                dismiss()
            case .fail(let reason):
                rejection = Rejection(image: image, reason: reason)
            }
        }
    }

    private func showFocusIndicator(at point: CGPoint) {
        withAnimation(.snappy) { focusIndicator = point }
        Task {
            try? await Task.sleep(for: .seconds(1))
            withAnimation(.easeOut) { focusIndicator = nil }
        }
    }
}

// MARK: - Subject

/// What the user is photographing. Drives the overlay shape and the guidance copy — §7.4 wants
/// the instructions specific, because "take a photo" produces photos nothing can grade.
enum CaptureSubject: String, CaseIterable, Identifiable, Sendable {
    case stool, vomit, behavior

    var id: String { rawValue }

    var guidance: String {
        switch self {
        case .stool:
            "Fill the circle with the stool. Get close, shoot straight down, and include something for scale if you can — a coin or your shoe."
        case .vomit:
            "Fill the circle. Shoot straight down in good light, and include something for scale if you can."
        case .behavior:
            "Frame your whole dog, side-on if you can. A short, steady shot of the behavior is better than a close-up."
        }
    }

    /// Behavior needs the whole dog in frame; the other two are macro shots of a small subject.
    var usesCircularFraming: Bool {
        switch self {
        case .stool, .vomit: true
        case .behavior: false
        }
    }

    var analysisSubject: AnalysisSubject {
        switch self {
        case .stool: .stool
        case .vomit: .vomit
        case .behavior: .behavior
        }
    }

    init?(entryType: EntryType) {
        switch entryType {
        case .poop: self = .stool
        case .vomit: self = .vomit
        case .behavior: self = .behavior
        default: return nil
        }
    }
}

// MARK: - Overlay

/// §7.4's framing overlay. Dims everything outside the target so "fill the circle" is a thing
/// the user can actually do rather than a sentence they have to interpret.
private struct FramingOverlay: View {
    let subject: CaptureSubject
    let size: CGSize

    var body: some View {
        ZStack {
            Color.black.opacity(0.4)
                .reverseMask { shape.frame(width: frameSize.width, height: frameSize.height) }
            shape
                .stroke(.white.opacity(0.9), lineWidth: 2)
                .frame(width: frameSize.width, height: frameSize.height)
        }
        .ignoresSafeArea()
    }

    /// `AnyShape` rather than a `@ViewBuilder`: the target has to be *stroked* as well as used
    /// as a mask, and a `some View` from a builder is a view, not a `Shape` — it has no
    /// `stroke`.
    private var shape: AnyShape {
        subject.usesCircularFraming
            ? AnyShape(Circle())
            : AnyShape(RoundedRectangle(cornerRadius: Theme.Radius.card))
    }

    private var frameSize: CGSize {
        if subject.usesCircularFraming {
            let side = min(size.width, size.height) * 0.7
            return CGSize(width: side, height: side)
        }
        return CGSize(width: size.width * 0.9, height: size.height * 0.55)
    }
}

private extension View {
    /// Punches a hole rather than drawing on top, so the subject is seen at full brightness.
    func reverseMask(@ViewBuilder _ mask: () -> some View) -> some View {
        self.mask {
            Rectangle()
                .overlay(alignment: .center) {
                    mask().blendMode(.destinationOut)
                }
        }
    }
}

private struct FocusIndicator: View {
    @State private var isVisible = false

    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .stroke(.yellow, lineWidth: 1.5)
            .frame(width: 72, height: 72)
            .scaleEffect(isVisible ? 1 : 1.4)
            .opacity(isVisible ? 1 : 0)
            .onAppear { withAnimation(.snappy(duration: 0.2)) { isVisible = true } }
    }
}

// MARK: - Preview layer

/// `AVCaptureVideoPreviewLayer` has no SwiftUI equivalent — §2 allows UIKit exactly here.
private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    /// Reports both the normalized capture-device point (for AF/AE) and the layer point (for
    /// the indicator), because converting between them needs the layer.
    let onTap: (CGPoint, CGPoint) -> Void

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.onTap = onTap
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.onTap = onTap
    }

    final class PreviewView: UIView {
        var onTap: ((CGPoint, CGPoint) -> Void)?

        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

        var previewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleTap)))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
            let layerPoint = gesture.location(in: self)
            let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: layerPoint)
            onTap?(devicePoint, layerPoint)
        }
    }
}

// MARK: - Rejection

/// §7.4: refuse with a **specific** reason. The photo is shown alongside it — being told "too
/// blurry" without seeing the photo gives the user nothing to judge.
private struct RejectionSheet: View {
    let rejection: CaptureView.Rejection
    let onRetry: () -> Void
    let onUseAnyway: () -> Void

    var body: some View {
        VStack(spacing: Theme.Spacing.lg) {
            Image(decorative: rejection.image, scale: 1)
                .resizable()
                .scaledToFill()
                .frame(height: 140)
                .clipShape(.rect(cornerRadius: Theme.Radius.card))

            Label(rejection.reason.userMessage, systemImage: "exclamationmark.triangle.fill")
                .font(Theme.Typography.entryDetail)
                .foregroundStyle(.orange)
                .multilineTextAlignment(.center)

            VStack(spacing: Theme.Spacing.sm) {
                Button("Retake", action: onRetry)
                    .buttonStyle(.borderedProminent)

                // Attaching is always allowed — the journal is the user's, and a bad photo is
                // still a record. What's blocked is *analysis*: §7.4 refuses to grade this, and
                // M6's Analyze button keys off the same gate.
                Button("Attach anyway", action: onUseAnyway)
                    .buttonStyle(.borderless)
            }
        }
        .padding(Theme.Spacing.xl)
    }
}

