import SwiftUI
import SwiftData
import UIKit

/// A book found during a scan, before it is saved to the catalog.
struct DraftBook: Identifiable, Hashable {
    let id = UUID()
    /// Changing what the spine says or its record makes it a new book, not the earlier one.
    var reading: SpineReading {
        didSet { if reading.title != oldValue.title || reading.authors != oldValue.authors { existing = nil } }
    }
    /// Normalized spine bounds in the segment image (top-left origin).
    var box: CGRect
    var measuredColorHex: String?
    var catalog: CatalogRecord? {
        didSet {
            if catalog?.title != oldValue?.title || catalog?.isbn != oldValue?.isbn
                || catalog?.lcCallNumber != oldValue?.lcCallNumber { existing = nil }
        }
    }
    var include = true
    /// On a rescan, the book already on the shelf that this spine is. Saving keeps that book and its
    /// record, and only moves it to its place in the new photo.
    var existing: PersistentIdentifier? {
        didSet { if existing == nil { origin = nil } }
    }
    /// Where an existing book found by this scan came from, when it wasn't on this shelf.
    var origin: Origin?

    enum Origin: Hashable {
        /// Back from "Not on shelf"; its last address.
        case offShelf(String)
        /// On another shelf until now; that shelf's address for it.
        case moved(String)
    }

    init(reading: SpineReading, box: CGRect) {
        self.reading = reading
        self.box = box
    }

    var displayTitle: String { catalog?.title.nilIfEmpty ?? reading.title.nilIfEmpty ?? "Unidentified spine" }
    var displayAuthors: String {
        let a = (catalog?.authors.isEmpty == false ? catalog!.authors : reading.authors)
        return a.joined(separator: ", ")
    }
    var colorHex: String { measuredColorHex ?? reading.primaryColor }

    static func == (l: DraftBook, r: DraftBook) -> Bool { l.id == r.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

/// One photo (or stitched panorama) of a shelf and the books found in it.
struct DraftSegment: Identifiable {
    let id = UUID()
    let image: CGImage
    let jpeg: Data
    let fromVideo: Bool
    var books: [DraftBook]
    /// Where the shelf begins and ends in the image (fractions of its width).
    var shelfX0: Double = 0
    var shelfX1: Double = 1
    /// Things that aren't books, read when "Draw objects" is on.
    var objects: [DraftObject] = []
    /// Claude's words for what the shelf holds when there are no books.
    var contents: [String] = []
}

/// Something other than a book found in a photo, with its box in the photo's coordinates.
struct DraftObject: Hashable, Sendable {
    var label: String
    var box: CGRect
    var colorHex: String
    var round: Bool
}

/// The spines found in one photo, and the shelf's ends where Claude could see them.
struct SegmentReading {
    var books: [DraftBook] = []
    var left: CGFloat?
    var right: CGFloat?
    var objects: [DraftObject] = []
    var contents: [String] = []
}

enum ScanInput {
    /// Photos already cropped to the shelf the user framed.
    case photos([UIImage])
    /// A video pan, with the vertical band (normalized, top-left origin) framing the shelf.
    case video(URL, band: CGRect?)
}

enum SaveMode: String, CaseIterable, Identifiable {
    case replace = "Replace shelf"
    case append = "Add to right end"
    var id: String { rawValue }
    /// Shown in the Scan screen's picker (the raw value is kept for queued scans saved earlier).
    var label: String { self == .replace ? "Check for changes" : "Add to right end" }
}

/// Live state of one section of a shelf photo while Claude reads it.
struct TileProgress: Identifiable {
    enum Phase: Equatable { case queued, ocr, uploading, thinking, writing, done, failed }

    let id: Int
    let segment: Int
    var phase: Phase = .queued
    var ocrFragments = 0
    var titles: [String] = []
    var thought = ""
    var note = ""
    var startedAt: Date?
    var writingStartedAt: Date?
    var finishedAt: Date?

    /// Rough completion of this tile, 0–1. Claude's thinking time can't be measured directly,
    /// so it eases toward the halfway mark; writing advances with each title received.
    func fraction(at now: Date) -> Double {
        switch phase {
        case .queued: return 0
        case .ocr: return 0.04
        case .uploading: return 0.08
        case .thinking:
            let t = now.timeIntervalSince(startedAt ?? now)
            return 0.1 + 0.4 * (1 - exp(-t / 45))
        case .writing: return 0.5 + 0.45 * (1 - exp(-Double(titles.count) / 14))
        case .done, .failed: return 1
        }
    }
}

struct ActivityLine: Identifiable {
    let id = UUID()
    let time: Date
    let text: String
}

@MainActor
@Observable
final class ScanPipeline {
    enum Stage: Equatable {
        case idle, preparing, stitching, identifying, cataloging, review, failed(String)

        var title: String {
            switch self {
            case .idle: return "Waiting"
            case .preparing: return "Preparing photo"
            case .stitching: return "Stitching video"
            case .identifying: return "Identifying books"
            case .cataloging: return "Finding LC records"
            case .review: return "Ready to review"
            case .failed: return "Scan failed"
            }
        }

        var isFinished: Bool {
            switch self { case .review, .failed: return true; default: return false }
        }
    }

    var stage: Stage = .idle
    var detail: String = ""
    var segments: [DraftSegment] = []
    var tiles: [TileProgress] = []
    var catalogDone = 0
    var catalogTotal = 0
    var catalogInFlight: [String] = []
    var startedAt: Date?
    var finishedAt: Date?
    /// Last time anything happened: a stream event, a finished step. Drives the "live" indicator.
    var lastActivity: Date = .now
    var activity: [ActivityLine] = []
    var warnings: [String] = []

    private let claude = ClaudeVisionService()
    private let catalog = CatalogService()
    /// Books already on the shelf (set for a replacing rescan), offered to Claude for matching.
    var known: [KnownBook] = []
    /// The user said this shelf holds objects, not books: one cheap look, no spines or catalog.
    var objectsOnly = false
    /// The rest of the library, checked before any catalog lookup (set when the scan is queued).
    var pool = LibraryPool()
    /// Whether this scan reads spine text on the device first (a Settings choice, fixed at start).
    private(set) var readsTextOnDevice = AppSettings.readTextOnDevice

    var allBooks: [DraftBook] { segments.flatMap(\.books) }
    var spinesSoFar: Int { tiles.reduce(0) { $0 + $1.titles.count } }

    /// Overall completion, 0–1, weighted roughly by how long each step takes.
    func progress(at now: Date = .now) -> Double {
        switch stage {
        case .idle: return 0
        case .preparing, .stitching: return 0.04
        case .identifying:
            guard !tiles.isEmpty else { return 0.08 }
            let f = tiles.reduce(0) { $0 + $1.fraction(at: now) } / Double(tiles.count)
            return 0.08 + 0.7 * f
        case .cataloging:
            return 0.78 + 0.22 * (catalogTotal == 0 ? 1 : Double(catalogDone) / Double(catalogTotal))
        case .review: return 1
        case .failed: return 0
        }
    }

    func elapsed(at now: Date = .now) -> TimeInterval {
        guard let startedAt else { return 0 }
        return (finishedAt ?? now).timeIntervalSince(startedAt)
    }

    private func log(_ text: String) {
        lastActivity = .now
        activity.append(ActivityLine(time: .now, text: text))
        if activity.count > 60 { activity.removeFirst(activity.count - 60) }
    }

    func reset() {
        stage = .idle; detail = ""; segments = []; tiles = []
        catalogDone = 0; catalogTotal = 0; catalogInFlight = []
        startedAt = nil; finishedAt = nil; activity = []; warnings = []
    }

    func run(_ input: ScanInput) async {
        reset()
        UsageMeter.shared.countScan()
        startedAt = .now
        lastActivity = .now
        do {
            var images: [(CGImage, Bool)] = []
            switch input {
            case .photos(let photos):
                stage = .preparing
                detail = photos.count == 1 ? "Straightening and sizing the photo" : "Preparing \(photos.count) photos"
                log("Started scan of \(photos.count) photo\(photos.count == 1 ? "" : "s")")
                images = await offMain { photos.compactMap { ImageUtils.normalized($0).map { ($0, false) } } }
            case .video(let url, let band):
                stage = .stitching
                detail = "Aligning video frames into one panorama"
                log("Started stitching video")
                images = [(try await VideoStitcher.panorama(from: url, band: band), true)]
                log("Panorama ready")
            }
            try Task.checkCancellation()

            if objectsOnly {
                try await readObjects(images)
                stage = .review
                detail = "\(allObjects.count) objects found"
                finishedAt = .now
                log("Finished in \(Int(elapsed()))s")
                return
            }

            // Split every photo into sections up front so all of them can be read in parallel.
            var allTiles: [(segment: Int, image: CGImage, x0: CGFloat, x1: CGFloat)] = []
            for (s, (image, _)) in images.enumerated() {
                let parts = await offMain { ImageUtils.horizontalTiles(image) }
                allTiles += parts.map { (segment: s, image: $0.image, x0: $0.x0, x1: $0.x1) }
            }
            tiles = allTiles.enumerated().map { TileProgress(id: $0.offset, segment: $0.element.segment) }
            log("Divided into \(tiles.count) section\(tiles.count == 1 ? "" : "s") for reading")

            stage = .identifying
            detail = "Sending to Claude"
            let perSegment = try await identify(allTiles, segmentCount: images.count)

            // Shared across photos, so overlapping photos can't both claim the same earlier book.
            var usedKnown = Set<Int>()
            var usedPool = Set<PersistentIdentifier>()
            for (s, (image, fromVideo)) in images.enumerated() {
                var matched = Self.mergeOverlaps(perSegment[s].books)
                KnownBook.match(&matched, to: known, used: &usedKnown)
                pool.match(&matched, used: &usedPool)
                let merged = matched
                let (colored, jpeg) = await offMain { () -> ([DraftBook], Data?) in
                    var books = merged
                    for i in books.indices {
                        books[i].measuredColorHex = ImageUtils.averageColorHex(image, normalized: books[i].box)
                    }
                    return (books, ImageUtils.jpegData(ImageUtils.scaled(image, maxEdge: 6000)))
                }
                guard let jpeg else { continue }
                var segment = DraftSegment(image: image, jpeg: jpeg, fromVideo: fromVideo, books: colored)
                segment.objects = perSegment[s].objects.sorted { $0.box.minX < $1.box.minX }
                segment.contents = perSegment[s].contents
                (segment.shelfX0, segment.shelfX1) = Self.shelfEnds(perSegment[s], books: colored)
                segments.append(segment)
            }
            log("Found \(allBooks.count) spines")
            if allBooks.isEmpty && !allObjects.isEmpty { log("Found \(allObjects.count) objects and no books") }
            let kept = allBooks.filter { $0.existing != nil }.count
            let back = allBooks.filter { if case .offShelf? = $0.origin { return true }; return false }.count
            let moved = allBooks.filter { if case .moved? = $0.origin { return true }; return false }.count
            let stayed = kept - back - moved
            if stayed > 0 { log("\(stayed) were already cataloged on this shelf; their records are kept") }
            if back > 0 { log("\(back) matched books in Not on shelf; their records are kept") }
            if moved > 0 { log("\(moved) look like books moved from other shelves; their records are kept") }
            if !missing.isEmpty { log("\(missing.count) earlier books weren't found again; saving moves them to Not on shelf") }

            try await catalogAll()
            stage = .review
            detail = "\(allBooks.count) books found"
            finishedAt = .now
            log("Finished in \(Int(elapsed()))s")
        } catch is CancellationError {
            stage = .failed("Cancelled.")
            finishedAt = .now
        } catch {
            stage = .failed(error.localizedDescription)
            finishedAt = .now
            log("Failed: \(error.localizedDescription)")
        }
    }

    // MARK: Objects

    /// A shelf of objects: each photo is looked at once, whole, by the simple-task model.
    private func readObjects(_ images: [(CGImage, Bool)]) async throws {
        stage = .identifying
        detail = "Looking at the objects on the shelf"
        log("Reading objects (no books expected)")
        let reader = ShelfObjectReader()
        for (image, fromVideo) in images {
            let (small, jpeg) = await offMain { () -> (Data?, Data?) in
                (ImageUtils.jpegData(ImageUtils.scaled(image, maxEdge: 1568), quality: 0.85),
                 ImageUtils.jpegData(ImageUtils.scaled(image, maxEdge: 6000)))
            }
            guard let small, let jpeg else { continue }
            lastActivity = .now
            let scan = try await reader.read(jpeg: small)
            lastActivity = .now
            let objects = (scan.objects ?? []).map { o in
                let x0 = CGFloat(min(o.xStart, o.xEnd).clamped01), x1 = CGFloat(max(o.xStart, o.xEnd).clamped01)
                let y0 = CGFloat(min(o.yTop, o.yBottom).clamped01), y1 = CGFloat(max(o.yTop, o.yBottom).clamped01)
                return DraftObject(label: o.label, box: CGRect(x: x0, y: y0, width: max(x1 - x0, 0.004), height: max(y1 - y0, 0.05)),
                                   colorHex: o.primaryColor, round: o.round)
            }.sorted { $0.box.minX < $1.box.minX }
            var segment = DraftSegment(image: image, jpeg: jpeg, fromVideo: fromVideo, books: [])
            segment.objects = objects
            segment.contents = (scan.contents ?? "").isEmpty ? [] : [scan.contents ?? ""]
            let reading = SegmentReading(books: [], left: scan.shelfLeft.map { CGFloat($0) },
                                         right: scan.shelfRight.map { CGFloat($0) }, objects: objects)
            (segment.shelfX0, segment.shelfX1) = Self.shelfEnds(reading, books: [])
            segments.append(segment)
            log("Found \(objects.count) objects")
        }
    }

    // MARK: Identification

    private func identify(_ allTiles: [(segment: Int, image: CGImage, x0: CGFloat, x1: CGFloat)],
                          segmentCount: Int) async throws -> [SegmentReading] {
        let claude = self.claude
        let knownLines = known.map(\.line)
        // Each section is read once, at the effort chosen in Settings (low unless changed).
        let careful = AppSettings.spineEffort
        let useOCR = readsTextOnDevice
        let withObjects = AppSettings.drawObjects
        var results = Array(repeating: SegmentReading(), count: segmentCount)
        var failures: [String] = []

        await withTaskGroup(of: (Int, Result<SegmentReading, Error>).self) { group in
            var next = 0
            func addTile(_ i: Int) {
                let tile = allTiles[i]
                group.addTask {
                    do {
                        let started = Date()
                        await self.update(i) { $0.phase = useOCR ? .ocr : .uploading; $0.startedAt = .now }
                        let readings: [SpineReading]
                        var ends: (left: Double?, right: Double?) = (nil, nil)
                        var objectReadings: [ObjectReading] = []
                        var contents = ""
                        // A cached reading made without objects can't stand in when objects are wanted.
                        if let cached = TileReadingCache.shared.lookup(tile.image), !withObjects || cached.objects != nil {
                            readings = cached.books
                            ends = (cached.shelfLeft, cached.shelfRight)
                            objectReadings = cached.objects ?? []
                            contents = cached.contents ?? ""
                            await self.update(i, log: "Section \(i + 1): same picture as an earlier scan; reused its \(cached.books.count) spines") { _ in }
                        } else {
                            let hints = useOCR ? await SpineOCR.recognize(in: tile.image).map(\.text) : []
                            await self.update(i, log: useOCR ? "Section \(i + 1): read \(hints.count) text fragments on device" : nil) {
                                $0.ocrFragments = hints.count; $0.phase = .uploading
                            }
                            // Large enough for small spine type in a single read.
                            let small = ImageUtils.scaled(tile.image, maxEdge: 2000)
                            guard let jpeg = ImageUtils.jpegData(small, quality: 0.85) else { return (i, .success(SegmentReading())) }

                            let scan = try await claude.readSpines(jpeg: jpeg, ocrHints: hints, effort: careful, known: knownLines,
                                                                objects: withObjects) { event in
                                Task { @MainActor in self.handle(event, tile: i) }
                            }
                            let checked = scan.books
                            ends = (scan.shelfLeft, scan.shelfRight)
                            objectReadings = scan.objects ?? []
                            contents = scan.contents ?? ""
                            TileReadingCache.shared.store(tile.image, scan: SpineScan(books: checked, shelfLeft: ends.left, shelfRight: ends.right,
                                                                                       objects: withObjects ? objectReadings : nil,
                                                                                       contents: withObjects ? contents : nil))
                            readings = checked
                        }
                        let span = tile.x1 - tile.x0
                        let books = readings.map { r in
                            let x0 = tile.x0 + CGFloat(min(r.xStart, r.xEnd).clamped01) * span
                            let x1 = tile.x0 + CGFloat(max(r.xStart, r.xEnd).clamped01) * span
                            let y0 = CGFloat(min(r.yTop, r.yBottom).clamped01)
                            let y1 = CGFloat(max(r.yTop, r.yBottom).clamped01)
                            return DraftBook(reading: r, box: CGRect(x: x0, y: y0, width: max(x1 - x0, 0.002), height: max(y1 - y0, 0.05)))
                        }
                        let objects = objectReadings.map { o in
                            let x0 = tile.x0 + CGFloat(min(o.xStart, o.xEnd).clamped01) * span
                            let x1 = tile.x0 + CGFloat(max(o.xStart, o.xEnd).clamped01) * span
                            let y0 = CGFloat(min(o.yTop, o.yBottom).clamped01)
                            let y1 = CGFloat(max(o.yTop, o.yBottom).clamped01)
                            return DraftObject(label: o.label, box: CGRect(x: x0, y: y0, width: max(x1 - x0, 0.004), height: max(y1 - y0, 0.05)),
                                               colorHex: o.primaryColor, round: o.round)
                        }
                        let took = Int(Date().timeIntervalSince(started))
                        await self.update(i, log: "Section \(i + 1): \(books.count) spines identified in \(took)s") {
                            $0.phase = .done; $0.finishedAt = .now; $0.titles = readings.map(\.title)
                        }
                        // The shelf's ends, in the photo's coordinates, taken only from the sections at
                        // the photo's own edges (a middle section can mistake a divider for a side).
                        let reading = SegmentReading(books: books,
                                                     left: tile.x0 < 0.01 ? ends.left.map { tile.x0 + CGFloat($0) * span } : nil,
                                                     right: tile.x1 > 0.99 ? ends.right.map { tile.x0 + CGFloat($0) * span } : nil,
                                                     objects: objects,
                                                     contents: contents.trimmingCharacters(in: .whitespaces).isEmpty ? [] : [contents])
                        return (i, .success(reading))
                    } catch {
                        let message = error.localizedDescription
                        await self.update(i, log: "Section \(i + 1) failed: \(message)") {
                            $0.phase = .failed; $0.finishedAt = .now; $0.note = message
                        }
                        return (i, .failure(error))
                    }
                }
            }
            // At most four sections in flight to stay within rate limits.
            while next < min(4, allTiles.count) { addTile(next); next += 1 }
            for await (i, result) in group {
                switch result {
                case .success(let r):
                    let s = allTiles[i].segment
                    results[s].books.append(contentsOf: r.books)
                    results[s].objects.append(contentsOf: r.objects)
                    results[s].contents.append(contentsOf: r.contents)
                    if let l = r.left { results[s].left = min(results[s].left ?? l, l) }
                    if let rt = r.right { results[s].right = max(results[s].right ?? rt, rt) }
                case .failure(let error): failures.append(error.localizedDescription)
                }
                if next < allTiles.count { addTile(next); next += 1 }
            }
        }

        if failures.count == allTiles.count, let first = failures.first {
            throw ClaudeError.badResponse(first)
        }
        if !failures.isEmpty {
            warnings.append("\(failures.count) of \(allTiles.count) sections couldn't be read. Books in those parts of the shelf may be missing.")
        }
        return results
    }

    /// The shelf's ends in a photo: where Claude saw them, never inside the outermost books, and
    /// the photo's edges where the shelf runs on (or the ends look implausible).
    static func shelfEnds(_ r: SegmentReading, books: [DraftBook]) -> (Double, Double) {
        var x0 = r.left ?? 0, x1 = r.right ?? 1
        let boxes = books.map(\.box) + r.objects.map(\.box)
        if let lo = boxes.map(\.minX).min() { x0 = min(x0, lo) }
        if let hi = boxes.map(\.maxX).max() { x1 = max(x1, hi) }
        x0 = max(0, x0); x1 = min(1, x1)
        return x1 - x0 < 0.1 ? (0, 1) : (Double(x0), Double(x1))
    }

    private func update(_ tile: Int, log message: String? = nil, _ change: @Sendable (inout TileProgress) -> Void) {
        guard tiles.indices.contains(tile) else { return }
        change(&tiles[tile])
        lastActivity = .now
        if let message { log(message) }
    }

    private func handle(_ event: SpineStreamEvent, tile i: Int) {
        guard tiles.indices.contains(i), tiles[i].phase != .done, tiles[i].phase != .failed else { return }
        lastActivity = .now
        switch event {
        case .uploading(let bytes):
            tiles[i].phase = .uploading
            log("Section \(i + 1): sending \(bytes / 1024) KB photo to Claude")
        case .retrying(let attempt, let total, let reason):
            tiles[i].note = "Claude is \(reason); retrying (\(attempt)/\(total))"
            log("Section \(i + 1): \(tiles[i].note)")
        case .connected:
            tiles[i].phase = .thinking
            tiles[i].note = ""
            log("Section \(i + 1): Claude is examining the spines")
        case .heartbeat:
            break
        case .thinking(let text):
            if tiles[i].phase == .uploading { tiles[i].phase = .thinking }
            tiles[i].thought = text
        case .writing(let titles):
            if tiles[i].phase != .writing {
                tiles[i].phase = .writing
                tiles[i].writingStartedAt = .now
                log("Section \(i + 1): writing results")
            }
            tiles[i].titles = titles
            detail = "\(spinesSoFar) spines identified so far"
        case .fellBack:
            log("Section \(i + 1): switched to a fallback model")
        }
    }

    /// Tiles overlap, so the same spine can be read twice. Keep the better reading.
    static func mergeOverlaps(_ books: [DraftBook]) -> [DraftBook] {
        var result: [DraftBook] = []
        for book in books.sorted(by: { $0.box.midX < $1.box.midX }) {
            if let last = result.last {
                let overlap = max(0, min(last.box.maxX, book.box.maxX) - max(last.box.minX, book.box.minX))
                let narrower = min(last.box.width, book.box.width)
                let sameTitle = !book.reading.title.isEmpty &&
                    TextMatch.score(book.reading.title, last.reading.title) > 0.7
                if overlap > narrower * 0.5 || (sameTitle && overlap > 0) {
                    if score(book) > score(last) { result[result.count - 1] = book }
                    continue
                }
            }
            result.append(book)
        }
        return result
    }

    private static func score(_ b: DraftBook) -> Double {
        // Prefer readings that are fully inside a tile (wider, more confident, titled).
        (b.reading.title.isEmpty ? 0 : 1) + b.reading.confidence + Double(b.box.width) * 2
    }

    // MARK: Cataloging

    private func catalogAll() async throws {
        stage = .cataloging
        // Books matched to ones already on the shelf keep their records and aren't looked up.
        let work = segments.enumerated().flatMap { s, seg in seg.books.indices.map { (s, $0) } }
            .filter { !segments[$0.0].books[$0.1].reading.title.isEmpty && segments[$0.0].books[$0.1].existing == nil }
        catalogTotal = work.count
        catalogDone = 0
        detail = "Looking up \(work.count) books"
        log("Looking up \(work.count) books in the Library of Congress and Open Library")
        guard !work.isEmpty else { return }
        // Read everything the background tasks need up front, while still on the main actor.
        let jobs: [(segment: Int, book: Int, reading: SpineReading)] =
            work.map { ($0.0, $0.1, segments[$0.0].books[$0.1].reading) }
        let total = jobs.count
        let catalog = self.catalog
        let deep = AppSettings.deepCatalogSearch

        await withTaskGroup(of: (Int, Int, String, CatalogRecord?).self) { group in
            var next = 0
            func add(_ i: Int) {
                let job = jobs[i]
                let r = job.reading
                group.addTask {
                    await MainActor.run { self.catalogInFlight.append(r.title) }
                    let clues = BookClues(title: r.title, authors: r.authors, publisher: r.publisher,
                                          spineText: r.spineText, designNotes: r.graphicNotes)
                    let record = await catalog.lookup(clues, deep: deep)
                    return (job.segment, job.book, r.title, record)
                }
            }
            while next < min(4, total) { add(next); next += 1 }
            for await (s, b, title, record) in group {
                await MainActor.run {
                    self.segments[s].books[b].catalog = record
                    self.catalogDone += 1
                    if let k = self.catalogInFlight.firstIndex(of: title) { self.catalogInFlight.remove(at: k) }
                    self.detail = "Cataloged \(self.catalogDone) of \(total)"
                    self.lastActivity = .now
                }
                if Task.isCancelled { group.cancelAll(); break }
                if next < total { add(next); next += 1 }
            }
        }
        try Task.checkCancellation()
        let matched = allBooks.filter { $0.catalog?.lcCallNumber.isEmpty == false }.count
        log("Found LC call numbers for \(matched) of \(total)")
    }

    // MARK: Saving

    /// Every object found, left to right through the photos.
    var allObjects: [DraftObject] { segments.flatMap(\.objects) }

    /// What the shelf holds, in Claude's words, when it found objects and no books.
    var objectContents: String {
        let words = segments.flatMap(\.contents).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // The description given most often; "Objects" when Claude gave none.
        var tally: [String: (word: String, n: Int)] = [:]
        for w in words { tally[w.lowercased(), default: (w, 0)].n += 1 }
        return tally.values.max { $0.n < $1.n }?.word ?? "Objects"
    }

    /// A shelf photographed with objects and no books becomes a shelf that holds those objects,
    /// drawn in place. A scan that found books clears any objects drawn before.
    private func saveObjects(to shelf: Shelf, mode: SaveMode) {
        let booksFound = segments.contains { $0.books.contains(where: \.include) }
        if booksFound {
            if mode == .replace { shelf.objects = nil }
            return
        }
        guard AppSettings.drawObjects || objectsOnly, !allObjects.isEmpty, mode == .replace || shelf.books.isEmpty else {
            if mode == .replace { shelf.objects = nil }
            return
        }
        // Along the shelf in units of photo height, photo after photo, as books are laid out.
        var existing = mode == .append ? (shelf.objects ?? ShelfObjects(units: 0, items: [])) : ShelfObjects(units: 0, items: [])
        var offset = existing.units
        for segment in segments {
            let aspect = Double(segment.image.width) / Double(max(segment.image.height, 1))
            let start = segment.shelfX0
            for o in segment.objects {
                existing.items.append(ShelfObject(label: o.label,
                                                  x0: offset + max(Double(o.box.minX) - start, 0) * aspect,
                                                  x1: offset + max(Double(o.box.maxX) - start, 0) * aspect,
                                                  height: Double(o.box.height),
                                                  color: o.colorHex, round: o.round))
            }
            offset += (segment.shelfX1 - segment.shelfX0) * aspect
        }
        existing.units = offset
        shelf.objects = existing
        if mode == .replace || shelf.contentsNote.isEmpty { shelf.contentsNote = objectContents }
    }

    /// Books on the shelf before this scan that it didn't find again, or whose spine was left out
    /// (replace mode only): saving takes these off the shelf.
    var missing: [KnownBook] {
        let found = Set(allBooks.filter(\.include).compactMap(\.existing))
        return known.filter { !found.contains($0.id) }
    }

    func save(to shelf: Shelf, mode: SaveMode, context: ModelContext) {
        func fetchBook(_ id: PersistentIdentifier) -> Book? {
            let d = FetchDescriptor<Book>(predicate: #Predicate { $0.persistentModelID == id })
            return (try? context.fetch(d))?.first
        }
        // Earlier books that this scan found again are kept, with their records, and moved.
        let keptIDs = Set(segments.flatMap(\.books).filter(\.include).compactMap(\.existing))
        // Shelves that books were moved from, renumbered at the end.
        var leftShelves: [PersistentIdentifier: Shelf] = [:]
        if mode == .replace {
            // Books no longer on the shelf aren't deleted: they go to "Not on shelf", where a later
            // scan can find them again or they can be deleted for good.
            for book in shelf.books where !keptIDs.contains(book.persistentModelID) { book.takeOffShelf() }
            for photo in shelf.photos { context.delete(photo) }
        }
        var order = (mode == .append ? (shelf.photos.map(\.order).max() ?? -1) : -1) + 1

        for segment in segments {
            let photo = ShelfPhoto(order: order, imageData: segment.jpeg,
                                   pixelSize: CGSize(width: segment.image.width, height: segment.image.height),
                                   fromVideo: segment.fromVideo)
            photo.shelfX0 = segment.shelfX0
            photo.shelfX1 = segment.shelfX1
            photo.shelf = shelf
            context.insert(photo)
            order += 1

            for draft in segment.books where draft.include {
                let r = draft.reading
                if let id = draft.existing, let book = fetchBook(id), !book.isDeleted {
                    // On this shelf already; back from Not on shelf (unless another scan has since
                    // placed it); or moved here from another shelf.
                    let usable: Bool
                    switch draft.origin {
                    case nil: usable = mode == .replace && book.shelf == shelf
                    case .offShelf?: usable = book.shelf == nil
                    // Still on the shelf it was matched on (not since moved by another saved scan), or
                    // taken off that shelf by its own rescan in the meantime: it is here now.
                    case .moved(let from)?:
                        usable = book.shelf != shelf && (book.shelf.map { from.hasPrefix($0.label + "-") } ?? true)
                    }
                    if usable {
                        if let old = book.shelf, old != shelf { leftShelves[old.persistentModelID] = old }
                        if book.shelf != shelf { book.place(on: shelf) }
                        book.boxX0 = draft.box.minX; book.boxX1 = draft.box.maxX
                        book.boxY0 = draft.box.minY; book.boxY1 = draft.box.maxY
                        book.photo = photo
                        if let measured = draft.measuredColorHex { book.colorHex = measured }
                        continue
                    }
                }
                let book = Book(title: draft.displayTitle == "Unidentified spine" ? "" : draft.displayTitle,
                                authorsText: draft.displayAuthors,
                                spineText: r.spineText, graphicNotes: r.graphicNotes,
                                colorHex: draft.colorHex, accentColorHex: r.accentColor,
                                confidence: r.confidence, box: draft.box, position: 0)
                book.spineTitle = r.title
                book.spineAuthors = r.authors.joined(separator: ", ")
                book.titleOriginal = r.originalTitle ?? ""
                book.authorsOriginal = (r.originalAuthors ?? []).joined(separator: ", ")
                book.language = r.language ?? ""
                if let c = draft.catalog { apply(c, to: book) }
                else { book.catalogStatus = r.title.isEmpty ? .pending : .notFound }
                if book.publisher.isEmpty { book.publisher = r.publisher }
                book.shelf = shelf
                book.photo = photo
                context.insert(book)
            }
        }
        saveObjects(to: shelf, mode: mode)
        shelf.lastScanned = .now
        // Save first so books taken off (replace mode) are gone from `shelf.books` before renumbering.
        try? context.save()
        shelf.renumberBooks()
        for old in leftShelves.values { old.renumberBooks() }
        try? context.save()
    }
}

/// Removes every catalog field, so a new identification can't inherit anything from an old one.
func clearCatalogFields(_ book: Book) {
    book.title = ""; book.subtitle = ""; book.authorsText = ""; book.authorHeading = ""
    book.publisher = ""; book.edition = ""; book.publicationPlace = ""; book.year = ""
    book.isbn = ""; book.lccn = ""; book.lcCallNumber = ""; book.lcClass = ""; book.callNumberSource = ""
    book.subjectsText = ""; book.catalogSource = ""; book.catalogURL = ""
    book.physicalDescription = ""; book.genresText = ""; book.tableOfContents = ""; book.catalogNotes = ""
    book.addedEntries = ""; book.recordSource = ""; book.oclcNumber = ""
    book.callNumberLocal = false; book.callNumberBasis = ""; book.noLCRecord = false
    book.unpublished = false; book.unpublishedFormRaw = ""; book.titleDevised = false
}

/// Applies a catalog record to a book. With `keepingCallNumber`, the book's own call number
/// (for example one assigned locally) is left as it is.
func apply(_ c: CatalogRecord, to book: Book, keepingCallNumber: Bool = false) {
    if !c.title.isEmpty { book.title = c.title }
    book.subtitle = c.subtitle
    if !c.authors.isEmpty { book.authorsText = c.authors.joined(separator: ", ") }
    book.authorHeading = c.authorHeading
    if !c.publisher.isEmpty { book.publisher = c.publisher }
    book.edition = c.edition
    book.publicationPlace = c.place
    book.year = c.year
    book.isbn = c.isbn
    book.lccn = c.lccn
    let lcNumber = c.hasAuthoritativeCallNumber && c.callNumberSource == "Library of Congress"
    if !keepingCallNumber {
        book.lcCallNumber = c.lcCallNumber
        book.lcClass = c.lcClass
        book.callNumberSource = c.callNumberSource
        // A call number from a catalog record is not a locally assigned one.
        book.callNumberLocal = false
        book.callNumberBasis = ""
    }
    book.subjectsText = c.subjects.joined(separator: " | ")
    book.catalogSource = c.sources.joined(separator: " + ")
    book.catalogURL = c.catalogURL
    book.physicalDescription = c.physicalDescription
    book.genresText = c.genres.joined(separator: " | ")
    book.tableOfContents = c.tableOfContents
    book.catalogNotes = c.notes.joined(separator: "\n")
    book.addedEntries = c.addedEntries.joined(separator: "\n")
    book.oclcNumber = c.oclcNumber
    book.recordSource = c.recordSource.isEmpty && lcNumber ? "Library of Congress" : c.recordSource
    if lcNumber { book.noLCRecord = false }
    if keepingCallNumber && book.callNumberLocal && !book.lcCallNumber.isEmpty {
        book.catalogStatus = .matched
    } else {
        book.catalogStatus = c.hasAuthoritativeCallNumber ? .matched : .partial
    }
}

/// Runs CPU-heavy image work off the main thread so the camera and UI stay responsive.
/// Runs `work`, giving up after `seconds`: returns nil then, and cancels the work (an HTTP request
/// in it is cancelled too).
func withTimeLimit<T: Sendable>(seconds: Double, _ work: @escaping @Sendable () async -> T) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await work() }
        group.addTask {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}

/// Runs heavy, blocking work (image drawing, encoding) on a system queue rather than on Swift's
/// small shared pool of task threads, so a busy moment elsewhere can't leave it waiting for a thread.
func offMain<T: Sendable>(_ work: @escaping () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

extension Double {
    var clamped01: Double { Swift.min(Swift.max(self, 0), 1) }
}
