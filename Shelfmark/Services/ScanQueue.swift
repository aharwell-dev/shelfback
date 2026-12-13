import SwiftUI
import SwiftData
import UIKit

/// What the user said a shelf holds. Objects skip spine reading and the catalog: one cheap look.
enum ScanKind: String, Codable, Sendable {
    case books, objects
}

/// One captured shelf waiting for, or going through, recognition.
@MainActor
@Observable
final class ScanJob: Identifiable {
    let id: UUID
    let shelfID: PersistentIdentifier
    let shelfLabel: String
    let mode: SaveMode
    let kind: ScanKind
    let input: ScanInput
    let thumbnail: UIImage?
    let createdAt: Date
    let pipeline = ScanPipeline()
    var task: Task<Void, Never>?

    init(shelf: Shelf, mode: SaveMode, input: ScanInput, kind: ScanKind = .books,
         id: UUID = UUID(), createdAt: Date = .now) {
        self.id = id
        self.createdAt = createdAt
        self.shelfID = shelf.persistentModelID
        self.shelfLabel = shelf.label
        self.mode = mode
        self.kind = kind
        self.input = input
        if case .photos(let photos) = input, let first = photos.first {
            self.thumbnail = first.preparingThumbnail(of: CGSize(width: 240, height: 180)) ?? first
        } else {
            self.thumbnail = nil
        }
        pipeline.objectsOnly = kind == .objects
        // A rescan that replaces the shelf can keep the books it finds again.
        if mode == .replace { pipeline.known = KnownBook.onShelf(shelf) }
        // Books not on a shelf, or on other shelves, can turn up here: check them before cataloging.
        if kind == .books { pipeline.pool = LibraryPool.around(shelf) }
    }

    var isRunning: Bool { task != nil && !pipeline.stage.isFinished }
    var isWaiting: Bool { task == nil }
    var isReady: Bool { pipeline.stage == .review }
    var isFailed: Bool { if case .failed = pipeline.stage { return true }; return false }
}

/// Processes captured shelves in the background so the user can keep photographing.
/// Up to two shelves are read at once; finished shelves wait for review and saving.
@MainActor
@Observable
final class ScanQueue {
    private(set) var jobs: [ScanJob] = []
    let maxConcurrent = 2
    /// The library the queue is working for; saved with each job so it comes back in the right one.
    var libraryID = LibraryInfo.defaultID

    var readyCount: Int { jobs.filter(\.isReady).count }
    var activeCount: Int { jobs.filter { $0.isRunning || $0.isWaiting }.count }

    func enqueue(shelf: Shelf, mode: SaveMode, input: ScanInput, kind: ScanKind = .books) {
        let job = ScanJob(shelf: shelf, mode: mode, input: input, kind: kind)
        jobs.append(job)
        pump()
        let record = ScanQueueStore.Record(id: job.id, library: libraryID, shelf: shelf.persistentModelID,
                                           shelfUID: shelf.uid, label: shelf.label, mode: mode.rawValue,
                                           createdAt: job.createdAt, kind: kind.rawValue)
        Task {
            await ScanQueueStore.write(record, input: input)
            // Removed (or saved) while its photos were being written: don't leave it behind.
            if !jobs.contains(where: { $0.id == record.id }) { ScanQueueStore.delete(record.id) }
        }
    }

    /// Puts back the scans that were queued when the app last closed (an update, or iOS ending it
    /// in the background), for the library now open. Each starts again from its photos; sections
    /// already read come from the reading cache, so Claude isn't asked twice.
    func restore(context: ModelContext, library: String) {
        libraryID = library
        let known = Set(jobs.map(\.id))
        for (record, input) in ScanQueueStore.load(library: libraryID) where !known.contains(record.id) {
            // Fetched rather than `context.model(for:)`, which hands back a placeholder for a shelf
            // deleted since, and touching that traps.
            var shelf: Shelf?
            if !record.shelfUID.isEmpty {
                let uid = record.shelfUID
                shelf = try? context.fetch(FetchDescriptor<Shelf>(predicate: #Predicate { $0.uid == uid })).first
            }
            if shelf == nil {
                let pid = record.shelf
                shelf = try? context.fetch(FetchDescriptor<Shelf>(predicate: #Predicate { $0.persistentModelID == pid })).first
            }
            guard let shelf, !shelf.isDeleted else {
                ScanQueueStore.delete(record.id)     // its shelf is gone
                continue
            }
            jobs.append(ScanJob(shelf: shelf, mode: SaveMode(rawValue: record.mode) ?? .replace, input: input,
                                kind: record.kind.flatMap(ScanKind.init(rawValue:)) ?? .books,
                                id: record.id, createdAt: record.createdAt))
        }
        jobs.sort { $0.createdAt < $1.createdAt }
        pump()
    }

    /// Position in line for a job that hasn't started yet.
    func place(of job: ScanJob) -> Int {
        (jobs.filter(\.isWaiting).firstIndex { $0.id == job.id } ?? 0) + 1
    }

    func retry(_ job: ScanJob) {
        job.task?.cancel()
        job.task = nil
        job.pipeline.reset()
        pump()
    }

    func remove(_ job: ScanJob) {
        job.task?.cancel()
        jobs.removeAll { $0.id == job.id }
        ScanQueueStore.delete(job.id)
        pump()
    }

    /// Saves a finished job to its shelf and removes it from the queue.
    func save(_ job: ScanJob, context: ModelContext, router: Router) {
        guard let shelf = context.model(for: job.shelfID) as? Shelf else { return }
        if job.mode == .replace, router.highlighted?.shelf == shelf { router.highlighted = nil }
        job.pipeline.save(to: shelf, mode: job.mode, context: context)
        remove(job)
    }

    private func pump() {
        var running = jobs.filter(\.isRunning).count
        for job in jobs where job.isWaiting && running < maxConcurrent {
            running += 1
            start(job)
        }
    }

    private func start(_ job: ScanJob) {
        // Ask iOS for extra time so a scan in progress survives a brief switch to another app.
        let token = BackgroundTaskToken()
        token.id = UIApplication.shared.beginBackgroundTask(withName: "Shelf scan \(job.shelfLabel)") {
            token.end()
        }
        job.task = Task { [weak self] in
            await job.pipeline.run(job.input)
            token.end()
            self?.pump()
        }
    }
}

@MainActor
private final class BackgroundTaskToken {
    var id: UIBackgroundTaskIdentifier = .invalid
    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// Queued scans kept on disk (Application Support/ScanQueue/<id>/), so an app update or iOS
/// closing the app doesn't lose them: the photos as JPEG (or the video file) and a small record.
enum ScanQueueStore {
    struct Record: Codable, Sendable {
        let id: UUID
        let library: String
        let shelf: PersistentIdentifier
        let shelfUID: String
        let label: String
        let mode: String
        let createdAt: Date
        /// Absent in records written before objects scans existed: books.
        var kind: String?
        var photos: [String] = []
        var video: String?
        var band: CGRect?
    }

    static var root: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ScanQueue", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    /// Writes the job's photos and record, off the main thread.
    static func write(_ record: Record, input: ScanInput) async {
        let dir = folder(record.id)
        let ok: Bool = await offMain {
            var saved = record
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                switch input {
                case .photos(let photos):
                    for (i, photo) in photos.enumerated() {
                        guard let data = photo.jpegData(compressionQuality: 0.92) else { continue }
                        let name = "photo-\(i).jpg"
                        try data.write(to: dir.appendingPathComponent(name), options: .atomic)
                        saved.photos.append(name)
                    }
                case .video(let url, let band):
                    let name = "video." + (url.pathExtension.isEmpty ? "mov" : url.pathExtension)
                    let dest = dir.appendingPathComponent(name)
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.copyItem(at: url, to: dest)
                    saved.video = name
                    saved.band = band
                }
                // The record goes last: a folder without one is an interrupted write, and is ignored.
                try JSONEncoder().encode(saved).write(to: dir.appendingPathComponent("job.json"), options: .atomic)
                return true
            } catch {
                return false
            }
        }
        if !ok { try? FileManager.default.removeItem(at: dir) }
    }

    /// The saved jobs for a library, oldest first, with their inputs.
    static func load(library: String) -> [(Record, ScanInput)] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        var out: [(Record, ScanInput)] = []
        for dir in dirs {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("job.json")),
                  let record = try? JSONDecoder().decode(Record.self, from: data) else {
                // No record: a write still going on, or one cut short. Clear it only once it's old.
                let made = (try? fm.attributesOfItem(atPath: dir.path)[.creationDate] as? Date) ?? .distantPast
                if made < Date().addingTimeInterval(-600) { try? fm.removeItem(at: dir) }
                continue
            }
            guard record.library == library else { continue }
            if let video = record.video {
                out.append((record, .video(dir.appendingPathComponent(video), band: record.band)))
            } else {
                let photos = record.photos.compactMap { UIImage(contentsOfFile: dir.appendingPathComponent($0).path) }
                guard !photos.isEmpty else { try? fm.removeItem(at: dir); continue }
                out.append((record, .photos(photos)))
            }
        }
        return out.sorted { $0.0.createdAt < $1.0.createdAt }
    }

    static func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: folder(id))
    }
}
