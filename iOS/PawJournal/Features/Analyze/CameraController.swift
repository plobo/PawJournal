import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UIKit

/// The custom AVFoundation capture path (spec §7.4).
///
/// `PhotosPicker` covers the gallery, and `UIImagePickerController` would have covered "take a
/// photo" — but neither can do what §7.4 requires: **close/macro focus**, exposure lock on tap,
/// a torch toggle, and a 3-frame burst. Photographing a stool means holding a phone ~15cm from
/// the ground, which is inside the wide camera's minimum focus distance on most iPhones; without
/// the macro path the photo is blurred before the quality gate ever sees it. That's the entire
/// justification for the custom camera, and §2 allows UIKit/AVFoundation here for exactly this.
///
/// - Important: **None of this is verifiable in the simulator** — there is no camera, so
///   `AVCaptureDevice.default` returns nil and `state` lands on `.unavailable`. It needs a
///   device. The quality gate it feeds is covered by `QualityGateTests`; this class is not.
@MainActor
@Observable
final class CameraController {

    enum State: Equatable {
        case idle
        case starting
        case running
        /// Permission refused. The user has to change it in Settings; we can't re-ask.
        case denied
        case unavailable(String)
    }

    private(set) var state: State = .idle
    private(set) var isTorchOn = false
    private(set) var isCapturing = false
    /// Whether the active device can actually focus close enough for a macro shot.
    private(set) var supportsMacro = false

    /// The preview layer binds to this, and `startRunning()` must be called off the main thread.
    ///
    /// `nonisolated(unsafe)` rather than a lock: `AVCaptureSession` is not `Sendable`, but it is
    /// documented as safe to use from a single queue at a time, and Apple's own guidance is to
    /// call `startRunning()`/`stopRunning()` off the main thread precisely because they block.
    /// Every access here is either on the main actor or is one of those two calls hopped onto a
    /// detached task, and they're serialized by `state`. The unsafety is the compiler's inability
    /// to see that, not a hole.
    nonisolated(unsafe) let session = AVCaptureSession()

    private let photoOutput = AVCapturePhotoOutput()
    private var deviceInput: AVCaptureDeviceInput?
    /// `AVCapturePhotoOutput` does not retain its delegate, so a capture in flight would
    /// deallocate its own callback. Keyed by settings id, dropped when the capture finishes.
    private var activeDelegates: [Int64: PhotoCaptureDelegate] = [:]

    /// §7.4: "Capture 3 frames in a burst and pick the sharpest."
    static let burstFrameCount = 3

    // MARK: - Lifecycle

    func start() async {
        guard state != .running, state != .starting else { return }
        state = .starting

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            // §8: requested at point of use, never at launch.
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                state = .denied
                return
            }
        case .denied, .restricted:
            state = .denied
            return
        @unknown default:
            state = .denied
            return
        }

        do {
            try configure()
        } catch {
            state = .unavailable(error.localizedDescription)
            return
        }

        // `startRunning` blocks until the session is up — several hundred ms. On the main actor
        // that's a visible hitch on a screen the user just opened.
        await SessionBox(session).start()
        state = .running
    }

    func stop() {
        setTorch(on: false)
        let box = SessionBox(session)
        Task.detached(priority: .utility) { box.stop() }
        state = .idle
    }

    private func configure() throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        session.sessionPreset = .photo

        guard let device = Self.bestCaptureDevice() else {
            throw CameraError.noCamera
        }
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw CameraError.cannotConfigure }
        session.addInput(input)
        deviceInput = input

        guard session.canAddOutput(photoOutput) else { throw CameraError.cannotConfigure }
        session.addOutput(photoOutput)
        photoOutput.maxPhotoQualityPrioritization = .quality

        try configureForMacro(device)
    }

    /// Prefers a virtual device that includes the ultra-wide lens.
    ///
    /// This is what makes macro work on modern iPhones: the ultra-wide focuses far closer than
    /// the wide, and a virtual device switches to it automatically as the subject gets nearer.
    /// Asking for `.builtInWideAngleCamera` directly would opt out of that and hand us a blurred
    /// frame at exactly the distance this app cares about.
    private static func bestCaptureDevice() -> AVCaptureDevice? {
        let preferred: [AVCaptureDevice.DeviceType] = [
            .builtInTripleCamera,       // wide + ultra-wide + tele — auto-switches to macro
            .builtInDualWideCamera,     // wide + ultra-wide — also auto-switches
            .builtInWideAngleCamera,    // no macro; the gate will catch the blur
        ]
        for type in preferred {
            if let device = AVCaptureDevice.default(type, for: .video, position: .back) {
                return device
            }
        }
        return AVCaptureDevice.default(for: .video)
    }

    /// §7.4: "Enable close/macro focus."
    private func configureForMacro(_ device: AVCaptureDevice) throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }

        // Tell the AF system not to hunt out to infinity. The subject is always near, and the
        // hunt is what produces a blurred frame at the moment of capture.
        if device.isAutoFocusRangeRestrictionSupported {
            device.autoFocusRangeRestriction = .near
            supportsMacro = true
        }
        if device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
        }
        if device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
        }
        // A virtual device (triple/dual-wide) only reaches macro range by switching down to the
        // ultra-wide, and it only does that at the minimum zoom factor. Leaving the zoom where
        // it started pins us to the wide lens and quietly defeats the macro path.
        if !device.constituentDevices.isEmpty {
            device.videoZoomFactor = device.minAvailableVideoZoomFactor
            supportsMacro = true
        }
    }

    // MARK: - Controls

    /// §7.4: "lock exposure on tap".
    ///
    /// - Parameter point: normalized device point (0,0 top-left … 1,1 bottom-right), which is
    ///   what `AVCaptureVideoPreviewLayer.captureDevicePointConverted(fromLayerPoint:)` yields.
    func focus(at point: CGPoint) {
        guard let device = deviceInput?.device else { return }
        try? device.lockForConfiguration()
        defer { device.unlockForConfiguration() }

        if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
            device.focusPointOfInterest = point
            device.focusMode = .autoFocus
        }
        if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.autoExpose) {
            device.exposurePointOfInterest = point
            // `.autoExpose` meters once and then locks — which is the "lock exposure on tap"
            // §7.4 asks for. `.continuousAutoExposure` would drift the moment the phone moves,
            // and a stool against grass swings the meter enough to matter.
            device.exposureMode = .autoExpose
        }
    }

    func toggleTorch() {
        setTorch(on: !isTorchOn)
    }

    /// §7.4: "torch toggle". Genuinely useful here — the phone's own shadow falls on the subject
    /// at macro distance.
    private func setTorch(on: Bool) {
        guard let device = deviceInput?.device, device.hasTorch, device.isTorchAvailable else {
            isTorchOn = false
            return
        }
        try? device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.torchMode = on ? .on : .off
        isTorchOn = on
    }

    // MARK: - Capture

    /// Captures a burst and returns the sharpest frame (§7.4).
    ///
    /// The quality gate is **not** applied here: capture and judgement are separate jobs, and the
    /// caller needs the frame in hand to show the user what was rejected.
    func captureBurst() async throws -> CGImage {
        guard state == .running else { throw CameraError.notRunning }
        guard !isCapturing else { throw CameraError.busy }
        isCapturing = true
        defer { isCapturing = false }

        var frames: [CGImage] = []
        for _ in 0..<Self.burstFrameCount {
            // Sequential, not concurrent: three simultaneous requests would share one AF/AE
            // state and produce three near-identical frames, which defeats the point of picking
            // the sharpest.
            if let frame = try? await captureFrame() {
                frames.append(frame)
            }
        }

        guard !frames.isEmpty else { throw CameraError.captureFailed }
        guard let sharpest = QualityGate.sharpest(of: frames) else {
            // Unreadable for scoring, but a frame is still a frame — hand back the first and let
            // the gate refuse it with a real reason.
            return frames[0]
        }
        return sharpest
    }

    private func captureFrame() async throws -> CGImage {
        let settings = AVCapturePhotoSettings()
        settings.photoQualityPrioritization = .quality
        if let device = deviceInput?.device, device.hasTorch, isTorchOn {
            settings.flashMode = .off   // the torch is already on continuously; don't also flash
        }

        // Read out of the non-Sendable settings object *before* the closure, so what crosses
        // into it is an Int64 rather than the AVCapturePhotoSettings itself.
        let captureID = settings.uniqueID
        return try await withCheckedThrowingContinuation { continuation in
            let delegate = PhotoCaptureDelegate { [weak self] result in
                Task { @MainActor in
                    self?.activeDelegates[captureID] = nil
                    continuation.resume(with: result)
                }
            }
            activeDelegates[captureID] = delegate
            photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
    }

    enum CameraError: LocalizedError {
        case noCamera
        case cannotConfigure
        case notRunning
        case busy
        case captureFailed

        var errorDescription: String? {
            switch self {
            case .noCamera: "This device doesn't have a usable camera."
            case .cannotConfigure: "The camera couldn't be set up."
            case .notRunning: "The camera isn't running."
            case .busy: "A photo is already being taken."
            case .captureFailed: "The photo couldn't be captured. Try again."
            }
        }
    }
}

// MARK: - Session box

/// Carries the session across to a background task for the two calls that must not run on the
/// main thread.
///
/// `@unchecked Sendable` because `AVCaptureSession` isn't `Sendable` and can't be made so from
/// here. It is, however, documented as safe to drive from one queue at a time, and Apple's own
/// guidance is to call `startRunning()`/`stopRunning()` off the main thread because they block.
/// The box is deliberately tiny and exposes only those two calls, so the unchecked surface is
/// two lines rather than the whole session.
private struct SessionBox: @unchecked Sendable {
    private let session: AVCaptureSession

    init(_ session: AVCaptureSession) { self.session = session }

    func start() async {
        await Task.detached(priority: .userInitiated) { session.startRunning() }.value
    }

    func stop() { session.stopRunning() }
}

// MARK: - Delegate

/// Bridges `AVCapturePhotoCaptureDelegate`'s callback to an `async` result.
///
/// `@unchecked Sendable`: AVFoundation calls back on its own queue, and the only mutable state
/// here is the completion handler, which is consumed exactly once and guarded by the lock. The
/// hop back to the main actor happens in the handler itself.
private final class PhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var completion: (@Sendable (Result<CGImage, any Error>) -> Void)?

    init(completion: @escaping @Sendable (Result<CGImage, any Error>) -> Void) {
        self.completion = completion
    }

    /// Fires exactly once, even if AVFoundation reports both an error and a photo.
    private func finish(_ result: Result<CGImage, any Error>) {
        let handler: (@Sendable (Result<CGImage, any Error>) -> Void)? = lock.withLock {
            defer { completion = nil }
            return completion
        }
        handler?(result)
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: (any Error)?
    ) {
        if let error {
            finish(.failure(error))
            return
        }
        guard let cgImage = photo.cgImageRepresentation() else {
            finish(.failure(CameraController.CameraError.captureFailed))
            return
        }
        finish(.success(cgImage))
    }
}
