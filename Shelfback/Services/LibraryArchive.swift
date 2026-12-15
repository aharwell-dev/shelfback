import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// A complete, portable copy of the library: bookcases, shelves, shelf photographs and every
/// book record. Saved as JSON (photos embedded), so a backup can be read back into Shelfback
/// on this or another iPhone.
struct LibraryArchive: Codable {
    var format = "shelfback-library"
    var version = 2
    var exportedAt = Date()
    var bookcases: [ArchivedBookcase] = []
    /// Rooms and clusters (added in version 2; absent in older files).
    var rooms: [ArchivedRoom]? = nil
    /// Books kept without a shelf ("Not on shelf"); absent in older files.
    var notOnShelf: [ArchivedBook]? = nil

    struct ArchivedRoom: Codable {
        var name: String
        var sortOrder: Int
        var clusters: [ArchivedCluster]
    }

    struct ArchivedCluster: Codable {
        var name: String
        var sortOrder: Int
        /// Positions in `bookcases` of the bookcases in this cluster, in order.
        var bookcaseIndexes: [Int]
    }

    struct ArchivedBookcase: Codable {
        var name, code, room: String
        var sortOrder, shelfCount: Int
        var createdAt: Date
        var shelves: [ArchivedShelf]
    }

    struct ArchivedShelf: Codable {
        var number: Int
        var lastScanned: Date?
        var contentsNote: String
        var photos: [ArchivedPhoto]
        var books: [ArchivedBook]
        /// Objects drawn on a shelf without books (JSON); absent in older archives.
        var objects: String? = nil
    }

    struct ArchivedPhoto: Codable {
        var order: Int
        var image: Data
        var pixelWidth, pixelHeight: Double
        var capturedAt: Date
        var fromVideo: Bool
        var shelfX0: Double?
        var shelfX1: Double?
    }

    struct ArchivedBook: Codable {
        var title, authorsText, spineText, graphicNotes, colorHex, accentColorHex: String
        var confidence: Double
        var publisher, year, isbn, lccn, lcCallNumber, lcClass, subjectsText: String
        var catalogSource, catalogStatusRaw, notes: String
        var subtitle, edition, publicationPlace, authorHeading, callNumberSource, catalogURL: String
        var verified: Bool
        var position: Int
        var boxX0, boxX1, boxY0, boxY1: Double
        var dateAdded: Date
        var photoOrder: Int?
        var spineTitle: String?
        var spineAuthors: String?
        // RDA/MARC detail (absent in older files).
        var physicalDescription: String?
        var genresText: String?
        var tableOfContents: String?
        var catalogNotes: String?
        var addedEntries: String?
        var recordSource: String?
        var oclcNumber: String?
        var callNumberLocal: Bool?
        var callNumberBasis: String?
        var noLCRecord: Bool?
        // Unpublished items (absent in older files).
        var unpublished: Bool?
        var unpublishedFormRaw: String?
        var titleDevised: Bool?
        // Not on shelf (absent in older files).
        var offShelfSince: Date?
        var lastAddress: String?
        // Original script (absent in older files).
        var titleOriginal: String?
        var authorsOriginal: String?
        var language: String?
    }

    var bookCount: Int { bookcases.reduce(0) { $0 + $1.shelves.reduce(0) { $0 + $1.books.count } } }

    // MARK: Building

    @MainActor
    static func make(from context: ModelContext) throws -> LibraryArchive {
        let cases = try context.fetch(FetchDescriptor<Bookcase>(sortBy: [SortDescriptor(\.sortOrder)]))
        var archive = LibraryArchive()
        archive.bookcases = cases.map { bc in
            ArchivedBookcase(
                name: bc.name, code: bc.code, room: bc.room, sortOrder: bc.sortOrder,
                shelfCount: bc.shelfCount, createdAt: bc.createdAt,
                shelves: bc.orderedShelves.map { shelf in
                    ArchivedShelf(
                        number: shelf.number, lastScanned: shelf.lastScanned, contentsNote: shelf.contentsNote,
                        photos: shelf.orderedPhotos.map {
                            ArchivedPhoto(order: $0.order, image: $0.imageData, pixelWidth: $0.pixelWidth,
                                          pixelHeight: $0.pixelHeight, capturedAt: $0.capturedAt, fromVideo: $0.fromVideo,
                                          shelfX0: $0.shelfX0, shelfX1: $0.shelfX1)
                        },
                        books: shelf.orderedBooks.map(archived),
                        objects: shelf.objectsJSON.isEmpty ? nil : shelf.objectsJSON)
                })
        }
        let loose = try context.fetch(FetchDescriptor<Book>()).filter { $0.shelf == nil }
        archive.notOnShelf = loose.isEmpty ? nil : loose.map(archived)
        let roomList = try context.fetch(FetchDescriptor<Room>(sortBy: [SortDescriptor(\.sortOrder)]))
        archive.rooms = roomList.map { room in
            ArchivedRoom(name: room.name, sortOrder: room.sortOrder, clusters: room.orderedClusters.map { c in
                ArchivedCluster(name: c.name, sortOrder: c.sortOrder,
                                bookcaseIndexes: c.orderedBookcases.compactMap { bc in cases.firstIndex { $0 === bc } })
            })
        }
        return archive
    }

    @MainActor
    private static func archived(_ b: Book) -> ArchivedBook {
        ArchivedBook(
            title: b.title, authorsText: b.authorsText, spineText: b.spineText,
            graphicNotes: b.graphicNotes, colorHex: b.colorHex, accentColorHex: b.accentColorHex,
            confidence: b.confidence, publisher: b.publisher, year: b.year, isbn: b.isbn,
            lccn: b.lccn, lcCallNumber: b.lcCallNumber, lcClass: b.lcClass,
            subjectsText: b.subjectsText, catalogSource: b.catalogSource,
            catalogStatusRaw: b.catalogStatusRaw, notes: b.notes, subtitle: b.subtitle,
            edition: b.edition, publicationPlace: b.publicationPlace,
            authorHeading: b.authorHeading, callNumberSource: b.callNumberSource,
            catalogURL: b.catalogURL, verified: b.verified, position: b.position,
            boxX0: b.boxX0, boxX1: b.boxX1, boxY0: b.boxY0, boxY1: b.boxY1,
            dateAdded: b.dateAdded, photoOrder: b.photo?.order,
            spineTitle: b.spineTitle, spineAuthors: b.spineAuthors,
            physicalDescription: b.physicalDescription, genresText: b.genresText,
            tableOfContents: b.tableOfContents, catalogNotes: b.catalogNotes, addedEntries: b.addedEntries,
            recordSource: b.recordSource, oclcNumber: b.oclcNumber, callNumberLocal: b.callNumberLocal,
            callNumberBasis: b.callNumberBasis, noLCRecord: b.noLCRecord,
            unpublished: b.unpublished ? true : nil,
            unpublishedFormRaw: b.unpublishedFormRaw.isEmpty ? nil : b.unpublishedFormRaw,
            titleDevised: b.titleDevised ? true : nil,
            offShelfSince: b.offShelfSince, lastAddress: b.lastAddress.isEmpty ? nil : b.lastAddress,
            titleOriginal: b.titleOriginal.isEmpty ? nil : b.titleOriginal,
            authorsOriginal: b.authorsOriginal.isEmpty ? nil : b.authorsOriginal,
            language: b.language.isEmpty ? nil : b.language)
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    static func decode(_ data: Data) throws -> LibraryArchive {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let archive = try decoder.decode(LibraryArchive.self, from: data)
        // Backups made before the app was renamed say "shelfmark-library".
        guard ["shelfback-library", "shelfmark-library"].contains(archive.format) else { throw CocoaError(.fileReadCorruptFile) }
        return archive
    }

    // MARK: Restoring

    @MainActor
    private static func book(from r: ArchivedBook) -> Book {
        let b = Book(title: r.title, authorsText: r.authorsText, spineText: r.spineText,
                     graphicNotes: r.graphicNotes, colorHex: r.colorHex, accentColorHex: r.accentColorHex,
                     confidence: r.confidence,
                     box: CGRect(x: r.boxX0, y: r.boxY0, width: r.boxX1 - r.boxX0, height: r.boxY1 - r.boxY0),
                     position: r.position)
        b.publisher = r.publisher; b.year = r.year; b.isbn = r.isbn; b.lccn = r.lccn
        b.lcCallNumber = r.lcCallNumber; b.lcClass = r.lcClass; b.subjectsText = r.subjectsText
        b.catalogSource = r.catalogSource; b.catalogStatusRaw = r.catalogStatusRaw; b.notes = r.notes
        b.subtitle = r.subtitle; b.edition = r.edition; b.publicationPlace = r.publicationPlace
        b.authorHeading = r.authorHeading; b.callNumberSource = r.callNumberSource
        b.catalogURL = r.catalogURL; b.verified = r.verified; b.dateAdded = r.dateAdded
        b.spineTitle = r.spineTitle ?? ""; b.spineAuthors = r.spineAuthors ?? ""
        b.physicalDescription = r.physicalDescription ?? ""; b.genresText = r.genresText ?? ""
        b.tableOfContents = r.tableOfContents ?? ""; b.catalogNotes = r.catalogNotes ?? ""
        b.addedEntries = r.addedEntries ?? ""; b.recordSource = r.recordSource ?? ""
        b.oclcNumber = r.oclcNumber ?? ""; b.callNumberLocal = r.callNumberLocal ?? false
        b.callNumberBasis = r.callNumberBasis ?? ""; b.noLCRecord = r.noLCRecord ?? false
        b.unpublished = r.unpublished ?? false; b.unpublishedFormRaw = r.unpublishedFormRaw ?? ""
        b.titleDevised = r.titleDevised ?? false
        b.titleOriginal = r.titleOriginal ?? ""; b.authorsOriginal = r.authorsOriginal ?? ""
        b.language = r.language ?? ""
        return b
    }

    /// Adds the archive's bookcases to the library. With `replacing`, the current library is
    /// deleted first; otherwise bookcase codes that clash get a number appended (A → A2).
    @MainActor
    func restore(into context: ModelContext, replacing: Bool) throws {
        let existing = try context.fetch(FetchDescriptor<Bookcase>())
        if replacing {
            for bc in existing { context.delete(bc) }
            for b in try context.fetch(FetchDescriptor<Book>()) where b.shelf == nil { context.delete(b) }
            for r in try context.fetch(FetchDescriptor<Room>()) { context.delete(r) }
            try context.save()
        }
        var usedCodes = Set(replacing ? [] : existing.map(\.code))
        let orderOffset = replacing ? 0 : (existing.map(\.sortOrder).max() ?? -1) + 1

        var created: [Bookcase] = []
        for a in bookcases {
            var code = a.code
            var n = 2
            while usedCodes.contains(code) { code = "\(a.code)\(n)"; n += 1 }
            usedCodes.insert(code)

            let bc = Bookcase(name: a.name, code: code, room: a.room, sortOrder: a.sortOrder + orderOffset,
                              shelfCount: a.shelfCount)
            bc.createdAt = a.createdAt
            context.insert(bc)
            created.append(bc)

            for s in a.shelves {
                let shelf = Shelf(number: s.number)
                shelf.lastScanned = s.lastScanned
                shelf.contentsNote = s.contentsNote
                shelf.objectsJSON = s.objects ?? ""
                shelf.bookcase = bc
                context.insert(shelf)

                var photos: [Int: ShelfPhoto] = [:]
                for p in s.photos {
                    let photo = ShelfPhoto(order: p.order, imageData: p.image,
                                           pixelSize: CGSize(width: p.pixelWidth, height: p.pixelHeight),
                                           fromVideo: p.fromVideo)
                    photo.capturedAt = p.capturedAt
                    photo.shelfX0 = p.shelfX0 ?? -1
                    photo.shelfX1 = p.shelfX1 ?? -1
                    photo.shelf = shelf
                    context.insert(photo)
                    photos[p.order] = photo
                }
                for r in s.books {
                    let b = Self.book(from: r)
                    b.shelf = shelf
                    if let order = r.photoOrder { b.photo = photos[order] }
                    context.insert(b)
                }
            }
        }
        for r in notOnShelf ?? [] {
            let b = Self.book(from: r)
            b.offShelfSince = r.offShelfSince ?? .now
            b.lastAddress = r.lastAddress ?? ""
            context.insert(b)
        }
        // Rooms and clusters (files from before version 2 get the default layout instead).
        let existingRooms = try context.fetch(FetchDescriptor<Room>())
        let roomOffset = replacing ? 0 : (existingRooms.map(\.sortOrder).max() ?? -1) + 1
        for r in rooms ?? [] {
            let room = Room(name: r.name, sortOrder: r.sortOrder + roomOffset)
            context.insert(room)
            for c in r.clusters {
                let cluster = Cluster(name: c.name, sortOrder: c.sortOrder)
                cluster.room = room
                context.insert(cluster)
                for i in c.bookcaseIndexes where created.indices.contains(i) { LibraryLayout.assign(created[i], to: cluster) }
            }
        }
        try context.save()
        LibraryLayout.ensureDefault(context)
    }
}

/// Wraps archive data for the system "Save to Files" sheet.
struct LibraryDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let d = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = d
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

// MARK: - Backup to a folder in iCloud Drive

/// Writes dated backups into a folder the user picks once (normally in iCloud Drive, so the
/// files sync to their other devices). Works with a free Apple developer account, which can't
/// use CloudKit. The folder and the automatic setting are shared by every library; backups are
/// made per library, and the ten most recent of each library are kept.
enum BackupManager {
    private static let bookmarkKey = "backupFolderBookmark"
    private static let lastBackupKey = "lastBackupDate"
    private static let autoKey = "autoBackup"
    private static let prefix = "Shelfback Backup "
    /// The prefix of backups made before the app was renamed, still recognized and pruned.
    private static let legacyPrefix = "Shelfmark Backup "
    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HHmm"
        return f
    }()

    static var isConfigured: Bool { UserDefaults.standard.data(forKey: bookmarkKey) != nil }
    static var automatic: Bool {
        get { UserDefaults.standard.object(forKey: autoKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: autoKey) }
    }

    private static func backupDateKey(for id: String) -> String {
        id == LibraryInfo.defaultID ? lastBackupKey : "\(lastBackupKey).\(id)"
    }

    /// When the library was last backed up.
    static func lastBackup(for id: String) -> Date? {
        UserDefaults.standard.object(forKey: backupDateKey(for: id)) as? Date
    }

    /// Forgets a deleted library's backup date. Its backup files are left in the folder.
    static func forget(libraryID id: String) {
        UserDefaults.standard.removeObject(forKey: backupDateKey(for: id))
    }

    /// A library name made safe to use in a file name.
    static func fileSafe(_ name: String) -> String {
        let cleaned = name.components(separatedBy: CharacterSet(charactersIn: "/\\:?*\"<>|")).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Library" : cleaned
    }

    /// The first library keeps the original names ("Shelfback Backup 2026-12-11 0930.json"); others
    /// add their name and a few characters of their id ("Shelfback Backup (Studio · a1b2) 2026-12-11 0930.json").
    static func filePrefix(for library: LibraryInfo) -> String {
        library.isDefault ? prefix : "\(prefix)(\(fileSafe(library.name)) · \(library.shortID)) "
    }

    /// Whether a file in the backup folder is one of this library's backups. Matched on the id,
    /// so renaming a library doesn't lose track of its earlier backups.
    static func isBackup(_ fileName: String, of library: LibraryInfo) -> Bool {
        guard let used = [prefix, legacyPrefix].first(where: fileName.hasPrefix), fileName.hasSuffix(".json") else { return false }
        let rest = fileName.dropFirst(used.count)
        if library.isDefault { return rest.first?.isNumber == true }
        // The id sits just before the 20-character "yyyy-MM-dd HHmm.json" ending, so a library
        // name that happens to contain " · xxxx) " can't make another library's files match.
        return rest.hasPrefix("(") && rest.dropLast(20).hasSuffix(" · \(library.shortID)) ")
    }

    static var folderName: String? { resolveFolder()?.lastPathComponent }

    /// Remembers a folder chosen in the Files picker.
    static func setFolder(_ url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(bookmark, forKey: bookmarkKey)
    }

    static func clearFolder() { UserDefaults.standard.removeObject(forKey: bookmarkKey) }

    private static func resolveFolder() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        if stale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: bookmarkKey)
        }
        return url
    }

    /// Writes a backup of the current library now. Returns the file name.
    @MainActor @discardableResult
    static func backUp(context: ModelContext) async throws -> String {
        guard let folder = resolveFolder() else { throw CocoaError(.fileNoSuchFile) }
        // Only the open library's context is backed up, under that library's name.
        guard LibraryManager.shared.isCurrent(context) else { throw CocoaError(.userCancelled) }
        let library = LibraryManager.shared.current
        let archive = try LibraryArchive.make(from: context)
        let name = filePrefix(for: library) + stampFormatter.string(from: Date()) + ".json"

        try await Task.detached(priority: .utility) {
            let data = try archive.encoded()
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            var coordError: NSError?
            var writeError: Error?
            NSFileCoordinator().coordinate(writingItemAt: folder.appendingPathComponent(name),
                                           options: .forReplacing, error: &coordError) { url in
                do { try data.write(to: url, options: .atomic) } catch { writeError = error }
            }
            if let e = coordError ?? writeError { throw e }
            // Keep this library's ten most recent backups (names end with the date and time).
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            let backups = files.filter { BackupManager.isBackup($0.lastPathComponent, of: library) }
                .sorted { $0.lastPathComponent.suffix(20) > $1.lastPathComponent.suffix(20) }
            for old in backups.dropFirst(10) { try? FileManager.default.removeItem(at: old) }
        }.value

        UserDefaults.standard.set(Date(), forKey: backupDateKey(for: library.id))
        return name
    }

    /// Called when the app goes to the background: backs up the current library if automatic
    /// backup is on and its last backup is more than a day old.
    @MainActor
    static func backUpIfDue(context: ModelContext) {
        guard automatic, isConfigured else { return }
        if let last = lastBackup(for: LibraryManager.shared.currentID), Date().timeIntervalSince(last) < 24 * 3600 { return }
        let token = UIApplication.shared.beginBackgroundTask(withName: "Shelfback backup", expirationHandler: nil)
        Task { @MainActor in
            _ = try? await backUp(context: context)
            UIApplication.shared.endBackgroundTask(token)
        }
    }
}
