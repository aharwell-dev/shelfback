import Vision
import CoreGraphics

/// On-device text recognition used as a "hint layer" for the vision model.
/// Spine lettering usually runs vertically, so the image is read three ways:
/// upright, rotated clockwise, and rotated counter-clockwise.
enum SpineOCR {
    struct Fragment: Hashable {
        let text: String
        /// Approximate horizontal center in the upright image, 0–1.
        let x: Double
    }

    /// At most two images are read at once across every scan in progress, each at most 2000
    /// pixels on its long edge and for at most 20 seconds: these are hints for Claude, not the
    /// reading itself, and full-resolution passes on several shelves at once could take minutes.
    static func recognize(in image: CGImage) async -> [Fragment] {
        await gate.acquire()
        let small = await offMain { ImageUtils.scaled(image, maxEdge: 2000) }
        let found = await withTimeLimit(seconds: 20) { await read(small) }
        await gate.release()
        return found ?? []
    }

    private static let gate = AsyncGate(2)

    private static func read(_ image: CGImage) async -> [Fragment] {
        await withTaskGroup(of: [Fragment].self) { group in
            for orientation in [CGImagePropertyOrientation.up, .right, .left] {
                group.addTask { await recognize(image, orientation: orientation) }
            }
            var all: [Fragment] = []
            for await part in group { all.append(contentsOf: part) }
            // De-duplicate by text, keep left-to-right order.
            var seen = Set<String>()
            return all.sorted { $0.x < $1.x }.filter { seen.insert($0.text.lowercased()).inserted }
        }
    }

    /// Vision's text reading blocks its thread for seconds, so it runs on its own queue: on Swift's
    /// shared task threads, a few of these at once left no thread for anything else in the app.
    private static let visionQueue = DispatchQueue(label: "shelfmark.spine-ocr", qos: .userInitiated,
                                                   attributes: .concurrent)

    private static func recognize(_ image: CGImage, orientation: CGImagePropertyOrientation) async -> [Fragment] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.minimumTextHeight = 0.01
        let handler = VNImageRequestHandler(cgImage: image, orientation: orientation)
        // Vision ignores task cancellation; cancel the request itself so the time limit can end it.
        let observations: [VNRecognizedTextObservation] = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                visionQueue.async {
                    do { try handler.perform([request]) } catch { continuation.resume(returning: []); return }
                    continuation.resume(returning: request.results ?? [])
                }
            }
        } onCancel: {
            request.cancel()
        }
        return observations.compactMap { obs in
            guard let candidate = obs.topCandidates(1).first, candidate.confidence > 0.35 else { return nil }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 2 else { return nil }
            // Bounding boxes are in the oriented image's normalized space (origin bottom-left).
            // Map the box center back to an x position in the upright image.
            let c = CGPoint(x: obs.boundingBox.midX, y: obs.boundingBox.midY)
            let x: Double
            switch orientation {
            case .right: x = 1 - c.y     // rotated 90° CW for reading
            case .left:  x = c.y         // rotated 90° CCW for reading
            default:     x = c.x
            }
            return Fragment(text: text, x: x)
        }
    }
}

/// Lets at most `limit` callers through at once; the rest wait their turn.
actor AsyncGate {
    private var available: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(_ limit: Int) { available = limit }

    func acquire() async {
        if available > 0 { available -= 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        if waiting.isEmpty { available += 1 } else { waiting.removeFirst().resume() }
    }
}
