import SwiftUI
import UIKit
import AVFoundation

/// The Scan screen's own camera. The capture session is set up and started while Scan is open,
/// so tapping Camera shows a live picture at once instead of waiting for the system camera to
/// build a session from scratch. It stops when Scan is left or the app goes to the background.
final class ShelfCameraEngine: NSObject, @unchecked Sendable {
    static let shared = ShelfCameraEngine()

    let session = AVCaptureSession()
    /// All session work happens here, off the main thread.
    private let queue = DispatchQueue(label: "shelfback.camera")
    private let photoOutput = AVCapturePhotoOutput()
    private var configured = false
    private(set) var device: AVCaptureDevice?
    /// The zoom factor that gives the ordinary 1× lens on a multi-lens camera.
    private(set) var baseZoom: CGFloat = 1
    /// Reads the phone's physical orientation, so sideways shots come out sideways. Main thread only.
    @MainActor private var rotation: AVCaptureDevice.RotationCoordinator?
    private var photoHandler: ((UIImage?) -> Void)?

    static var authorized: Bool { AVCaptureDevice.authorizationStatus(for: .video) == .authorized }

    /// Sets up and starts the session. Cheap to call again; does nothing without camera permission.
    func warmUp() {
        guard Self.authorized else { return }
        queue.async {
            self.configureIfNeeded()
            if self.configured && !self.session.isRunning { self.session.startRunning() }
        }
    }

    /// Stops the session, and the green camera indicator.
    func coolDown() {
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    private func configureIfNeeded() {
        guard !configured else { return }
        // A multi-lens camera switches to the close-focus lens by itself, like the system camera.
        let types: [AVCaptureDevice.DeviceType] = [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back).devices
        guard let device = types.lazy.compactMap({ t in found.first { $0.deviceType == t } }).first,
              let input = try? AVCaptureDeviceInput(device: device) else { return }

        session.beginConfiguration()
        session.sessionPreset = .photo
        guard session.canAddInput(input), session.canAddOutput(photoOutput) else {
            session.commitConfiguration()
            return
        }
        session.addInput(input)
        session.addOutput(photoOutput)
        photoOutput.maxPhotoQualityPrioritization = .balanced
        session.commitConfiguration()
        // About 12 megapixels: plenty to read spines, without the size of a 48 MP frame. Read after
        // the commit, so the .photo preset's format is the active one.
        applyPhotoSize(device)

        // Open at the ordinary 1× lens rather than the ultra-wide a multi-lens camera starts on.
        // Only when the virtual camera starts on the ultra-wide; a wide + telephoto dual camera
        // already starts at 1× and its first switch-over is to the telephoto.
        let startsUltraWide = device.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera }
        let base = startsUltraWide ? (device.virtualDeviceSwitchOverVideoZoomFactors.first.map { CGFloat(truncating: $0) } ?? 1) : 1
        if (try? device.lockForConfiguration()) != nil {
            device.videoZoomFactor = min(max(base, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
            device.unlockForConfiguration()
        }
        self.device = device
        self.baseZoom = base
        configured = true
        Task { @MainActor in
            self.rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        }
    }

    /// About 12 megapixels from what the active format offers. Called on `queue`.
    private func applyPhotoSize(_ device: AVCaptureDevice) {
        let dims = device.activeFormat.supportedMaxPhotoDimensions
        if let best = dims.filter({ $0.width <= 4032 }).max(by: { $0.width < $1.width }) ?? dims.first {
            photoOutput.maxPhotoDimensions = best
        }
    }

    /// Zoom relative to the 1× lens (1 = normal), within what the camera allows.
    func zoom(to factor: CGFloat) {
        queue.async {
            guard let device = self.device, (try? device.lockForConfiguration()) != nil else { return }
            let z = factor * self.baseZoom
            device.videoZoomFactor = min(max(z, device.minAvailableVideoZoomFactor), min(device.maxAvailableVideoZoomFactor, self.baseZoom * 6))
            device.unlockForConfiguration()
        }
    }

    @MainActor private var captureAngle: CGFloat { rotation?.videoRotationAngleForHorizonLevelCapture ?? 90 }

    @MainActor func capturePhoto(_ completion: @escaping @MainActor (UIImage?) -> Void) {
        let angle = captureAngle
        queue.async {
            guard self.session.isRunning, self.photoHandler == nil else {
                Task { @MainActor in completion(nil) }
                return
            }
            if let c = self.photoOutput.connection(with: .video), c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
            let settings = AVCapturePhotoSettings()
            settings.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions
            settings.photoQualityPrioritization = .balanced
            self.photoHandler = { image in Task { @MainActor in completion(image) } }
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }
}

extension ShelfCameraEngine: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let image = photo.fileDataRepresentation().flatMap { UIImage(data: $0) }
        queue.async {
            let handler = self.photoHandler
            self.photoHandler = nil
            handler?(image)
        }
    }
}

/// Live camera picture.
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.backgroundColor = .black
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspect
        // The app is portrait-only, so the picture stays upright as drawn.
        if let c = v.previewLayer.connection, c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        return v
    }

    func updateUIView(_ v: PreviewView, context: Context) {
        if let c = v.previewLayer.connection, c.isVideoRotationAngleSupported(90), c.videoRotationAngle != 90 { c.videoRotationAngle = 90 }
    }
}

/// Full-screen shelf camera. In a series, it comes back for each next shelf until Done.
struct ShelfCameraScreen: View {
    let title: String
    var hint = "Fit the whole shelf, end to end."
    /// Books or objects, switchable between shots in a series.
    @Binding var kind: ScanKind
    let onFinish: (UIImage?) -> Void

    private let engine = ShelfCameraEngine.shared
    @State private var busy = false
    @State private var flash = false
    @State private var zoom: CGFloat = 1
    @State private var pinchStart: CGFloat = 1
    @State private var done = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(session: engine.session)
                .ignoresSafeArea(edges: .horizontal)
                .gesture(MagnificationGesture()
                    .onChanged { v in
                        zoom = min(max(pinchStart * v, 1), 6)
                        engine.zoom(to: zoom)
                    }
                    .onEnded { _ in pinchStart = zoom })
            if flash { Color.white.opacity(0.6).ignoresSafeArea().allowsHitTesting(false) }

            VStack {
                HStack {
                    Button("Done") { finish(nil) }
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 60, alignment: .leading)
                    Spacer()
                    Text(title)
                        .font(Theme.mono(14, weight: .bold))
                        .foregroundStyle(Theme.signal)
                    Spacer()
                    Text(zoom > 1.05 ? String(format: "%.1f×", zoom) : "1×")
                        .font(Theme.mono(13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 60, alignment: .trailing)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(.black.opacity(0.5))
                Spacer()
                VStack(spacing: 14) {
                    Picker("Shelf holds", selection: $kind) {
                        Text("Books").tag(ScanKind.books)
                        Text("Objects").tag(ScanKind.objects)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                    .colorScheme(.dark)
                    Button(action: { shutter() }) {
                        ZStack {
                            Circle().strokeBorder(.white, lineWidth: 4).frame(width: 76, height: 76)
                            Circle().fill(.white).frame(width: 62, height: 62)
                        }
                    }
                    .disabled(busy)
                    .accessibilityLabel("Take photo of \(title)")
                    Text(hint)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.8))
                }
                .padding(.bottom, 28)
                .padding(.top, 16)
                .frame(maxWidth: .infinity)
                .background(.black.opacity(0.5))
            }
        }
        .statusBarHidden()
        .onAppear { engine.warmUp(); engine.zoom(to: 1) }
    }

    @MainActor private func shutter() {
        busy = true
        withAnimation(.easeOut(duration: 0.08)) { flash = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { withAnimation { flash = false } }
        engine.capturePhoto { image in
            busy = false
            if let image { finish(image) }
        }
    }

    private func finish(_ image: UIImage?) {
        guard !done else { return }
        done = true
        onFinish(image)
    }
}
