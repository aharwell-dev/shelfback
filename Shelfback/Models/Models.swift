import Foundation
import SwiftData
import CoreGraphics

// MARK: - Bookcase

/// A physical bookcase. Its code ("LIV-A-2": room, cluster letter, case number) is set by
/// `LibraryLayout.recode` from where it stands, and
/// forms the first part of every book's shelf address.
@Model
final class Bookcase {
    /// Stable identifier shared with the Shelfback server (assigned on first sync).
    var uid: String = ""
    var name: String
    var code: String
    var room: String
    var sortOrder: Int
    var shelfCount: Int
    var createdAt: Date

    @Relationship(deleteRule: .cascade, inverse: \Shelf.bookcase)
    var shelves: [Shelf] = []

    /// The group of bookcases this one stands with, inside a room.
    var cluster: Cluster?

    init(name: String, code: String, room: String = "", sortOrder: Int, shelfCount: Int) {
        self.name = name
        self.code = code
        self.room = room
        self.sortOrder = sortOrder
        self.shelfCount = shelfCount
        self.createdAt = .now
    }

    /// Shelves ordered top (1) to bottom.
    var orderedShelves: [Shelf] { shelves.sorted { $0.number < $1.number } }

    var bookCount: Int { shelves.reduce(0) { $0 + $1.books.count } }

    /// The room's name, from the room this bookcase's cluster belongs to.
    var roomName: String { cluster?.room?.name ?? room }

    /// Creates or removes shelves so the case has exactly `shelfCount` shelves.
    func syncShelves(in context: ModelContext) {
        let existing = Set(shelves.map(\.number))
        for n in 1...max(shelfCount, 1) where !existing.contains(n) {
            let shelf = Shelf(number: n)
            shelf.bookcase = self
            context.insert(shelf)
        }
        for shelf in shelves where shelf.number > shelfCount && shelf.books.isEmpty {
            context.delete(shelf)
        }
    }
}

// MARK: - Room and Cluster

/// A room in the home, holding one or more clusters of bookcases.
@Model
final class Room {
    var uid: String = ""
    var name: String
    var sortOrder: Int
    var createdAt: Date

    @Relationship(deleteRule: .cascade, inverse: \Cluster.room)
    var clusters: [Cluster] = []

    init(name: String, sortOrder: Int) {
        self.name = name
        self.sortOrder = sortOrder
        self.createdAt = .now
    }

    var orderedClusters: [Cluster] { clusters.sorted { $0.sortOrder < $1.sortOrder } }
    var bookcases: [Bookcase] { orderedClusters.flatMap(\.orderedBookcases) }
}

/// Bookcases that stand together within a room, such as one wall or an alcove.
@Model
final class Cluster {
    var uid: String = ""
    var name: String
    var sortOrder: Int
    var room: Room?

    @Relationship(deleteRule: .nullify, inverse: \Bookcase.cluster)
    var bookcases: [Bookcase] = []

    init(name: String = "", sortOrder: Int) {
        self.name = name
        self.sortOrder = sortOrder
    }

    var orderedBookcases: [Bookcase] { bookcases.sorted { $0.sortOrder < $1.sortOrder } }
    /// The cluster's name, or "Cluster 2" when it hasn't been named.
    var displayName: String { name.isEmpty ? "Cluster \(sortOrder + 1)" : name }
    /// "Living room › North wall", or just the room when it has only one unnamed cluster.
    var fullName: String {
        let r = room?.name ?? "Room"
        return (room?.clusters.count ?? 1) <= 1 && name.isEmpty ? r : "\(r) › \(displayName)"
    }
}

// MARK: - Shelf

/// One shelf within a bookcase, numbered from the top.
@Model
final class Shelf {
    var uid: String = ""
    var number: Int
    var bookcase: Bookcase?
    var lastScanned: Date?
    /// What the shelf holds when it isn't books (e.g. "Records", "Ceramics", "Empty").
    var contentsNote: String = ""
    /// The objects on a shelf that holds no books, as JSON (`ShelfObjects`), so they can be drawn
    /// like books. Empty when none were read.
    var objectsJSON: String = ""

    @Relationship(deleteRule: .cascade, inverse: \ShelfPhoto.shelf)
    var photos: [ShelfPhoto] = []

    @Relationship(deleteRule: .cascade, inverse: \Book.shelf)
    var books: [Book] = []

    init(number: Int) {
        self.number = number
    }

    var orderedPhotos: [ShelfPhoto] { photos.sorted { $0.order < $1.order } }
    var orderedBooks: [Book] { books.sorted { $0.position < $1.position } }

    var label: String { "\(bookcase?.code ?? "?")-\(number)" }
    var holdsNonBooks: Bool { !contentsNote.isEmpty }

    /// The objects read on this shelf, if any.
    var objects: ShelfObjects? {
        get {
            guard !objectsJSON.isEmpty, let data = objectsJSON.data(using: .utf8),
                  let o = try? JSONDecoder().decode(ShelfObjects.self, from: data), !o.items.isEmpty else { return nil }
            return o
        }
        set {
            guard let newValue, !newValue.items.isEmpty,
                  let data = try? JSONEncoder().encode(newValue) else { objectsJSON = ""; return }
            objectsJSON = String(decoding: data, as: UTF8.self)
        }
    }

    /// The objects to draw on this shelf, placed like books: only on a shelf that holds no books.
    var drawnObjects: [PlacedObject] {
        guard holdsNonBooks, books.isEmpty, let o = objects else { return [] }
        return o.placed
    }

    /// Re-numbers books left to right: by photo segment, then by horizontal position in that photo.
    func renumberBooks() {
        let sorted = books.sorted {
            let a = $0.photo?.order ?? 0, b = $1.photo?.order ?? 0
            return a == b ? $0.boxX0 < $1.boxX0 : a < b
        }
        for (i, book) in sorted.enumerated() { book.position = i + 1 }
    }
}

// MARK: - ShelfPhoto

/// A photograph (or stitched video panorama) of all or part of a shelf.
/// A long shelf may be covered by several photos, ordered left to right.
@Model
final class ShelfPhoto {
    var uid: String = ""
    var order: Int
    @Attribute(.externalStorage) var imageData: Data
    var pixelWidth: Double
    var pixelHeight: Double
    var capturedAt: Date
    var fromVideo: Bool
    /// Where the shelf itself starts and ends in the photo (fractions of its width): the inner
    /// faces of the bookcase sides, or the photo's edge where the shelf runs on beyond it.
    /// -1 when not recorded (scans made before this was measured).
    var shelfX0: Double = -1
    var shelfX1: Double = -1
    var shelf: Shelf?

    @Relationship(deleteRule: .nullify, inverse: \Book.photo)
    var books: [Book] = []

    init(order: Int, imageData: Data, pixelSize: CGSize, fromVideo: Bool) {
        self.order = order
        self.imageData = imageData
        self.pixelWidth = pixelSize.width
        self.pixelHeight = pixelSize.height
        self.capturedAt = .now
        self.fromVideo = fromVideo
    }
}

// MARK: - Book

enum CatalogStatus: String, Codable {
    case pending, matched, partial, notFound
}

/// What an unpublished item is. Sets the MARC record type (leader 06–07) and the MODS resource type,
/// and must match `UNPUBLISHED_FORMS` in the server's marc.js.
enum UnpublishedForm: String, Codable, CaseIterable, Identifiable {
    case manuscript, papers, printed
    var id: String { rawValue }

    var label: String {
        switch self {
        case .manuscript: return "Handwritten or typescript"
        case .papers: return "Binder or compiled papers"
        case .printed: return "Printed, not published"
        }
    }

    var detail: String {
        switch self {
        case .manuscript: return "A notebook, journal, thesis, or typed manuscript."
        case .papers: return "A binder, portfolio or box of papers, drawings or photographs put together by hand."
        case .printed: return "A one-off or a few copies made for an office, a family or an event, never offered for sale."
        }
    }
}

/// The local call-number series for unpublished items: "LOCAL 1", "LOCAL 2", … They shelve together,
/// in number order, after every Library of Congress class.
enum LocalSeries {
    static let prefix = "LOCAL"

    /// How a number in the series was reached, shown under it.
    static let basis = "Local series for unpublished items"

    static func isLocal(_ call: String) -> Bool {
        let s = call.trimmingCharacters(in: .whitespaces).uppercased()
        return s == prefix || s.hasPrefix(prefix + " ")
    }

    static func number(_ call: String) -> Int? {
        guard isLocal(call) else { return nil }
        return Int(call.trimmingCharacters(in: .whitespaces).dropFirst(prefix.count).trimmingCharacters(in: .whitespaces))
    }

    /// The next free number after the highest in use.
    static func next(after calls: [String]) -> String {
        "\(prefix) \((calls.compactMap(number).max() ?? 0) + 1)"
    }
}

@Model
final class Book {
    var uid: String = ""

    // Identification (from the spine)
    var title: String
    var authorsText: String
    var spineText: String
    var graphicNotes: String
    var colorHex: String
    var accentColorHex: String
    var confidence: Double

    // Catalog record (Library of Congress / Open Library)
    var publisher: String
    var year: String
    var isbn: String
    var lccn: String
    var lcCallNumber: String
    var lcClass: String
    var subjectsText: String
    var catalogSource: String
    var catalogStatusRaw: String
    var notes: String

    // Fuller LC-style record (added in v0.2; defaults keep existing catalogs readable)
    var subtitle: String = ""
    var edition: String = ""
    var publicationPlace: String = ""
    /// Main-entry heading in LC form, e.g. "Jacobs, Jane, 1916-2006".
    var authorHeading: String = ""
    /// Where the call number came from: "Library of Congress", "WorldCat", "Open Library", "Proposed (LC-style)".
    var callNumberSource: String = ""
    var catalogURL: String = ""
    /// Set when the user confirms the identification in review mode.
    var verified: Bool = false
    /// The title and authors as originally read from the spine, before any catalog lookup.
    /// Used to check that the catalog record is really this book.
    var spineTitle: String = ""
    var spineAuthors: String = ""

    // RDA/MARC detail (added in v0.3; empty defaults keep existing catalogs readable)
    /// MARC 300, e.g. "24 pages : illustrations ; 38 cm".
    var physicalDescription: String = ""
    /// LCGFT genre/form terms separated by "|", e.g. "Exhibition catalogs" (MARC 655).
    var genresText: String = ""
    /// Contents note (MARC 505).
    var tableOfContents: String = ""
    /// General cataloging notes, one per line (MARC 500). The owner's own `notes` stay separate.
    var catalogNotes: String = ""
    /// Other names, one per line as "Heading — relator" (MARC 700/710).
    var addedEntries: String = ""
    /// Where the description came from: "Library of Congress", "Avery Library (Columbia)", "WorldCat", …
    var recordSource: String = ""
    /// OCLC number, digits only (MARC 035).
    var oclcNumber: String = ""
    /// True when the call number was assigned locally rather than by the Library of Congress.
    var callNumberLocal: Bool = false
    /// How a locally assigned number was reached, e.g. "Based on 14 LC records for Piano, Renzo".
    var callNumberBasis: String = ""
    /// The owner accepted that no Library of Congress record exists for this book.
    var noLCRecord: Bool = false

    // Unpublished items (added with the "Not published" setting; defaults keep existing catalogs readable)
    /// Never published: a binder, a typescript, a bound set of drawings, something one of a kind.
    /// It is never looked up in library catalogs, and its record states production, not publication.
    var unpublished: Bool = false
    /// What kind of unpublished item it is: an `UnpublishedForm` raw value.
    var unpublishedFormRaw: String = ""
    /// The title was made up by the owner, not taken from the item.
    var titleDevised: Bool = false

    // Location
    var position: Int
    /// Spine bounds in the source photo, normalized 0–1 with origin at top-left.
    var boxX0: Double
    var boxX1: Double
    var boxY0: Double
    var boxY1: Double
    var shelf: Shelf?
    var photo: ShelfPhoto?

    /// When a rescan stopped finding this book on its shelf (or it was taken off by hand). A book
    /// without a shelf is "Not on shelf": kept, with its record, until it turns up again or is deleted.
    var offShelfSince: Date?
    /// The address the book last had, kept while it is not on a shelf.
    var lastAddress: String = ""

    /// For a book in a non-Latin script: its title and authors in that script (MARC 880). `title`
    /// and `authorsText` hold the romanized form that library catalogs file it under.
    var titleOriginal: String = ""
    var authorsOriginal: String = ""
    /// Language of the title, in English ("Chinese"); empty for English.
    var language: String = ""

    var dateAdded: Date

    init(title: String, authorsText: String, spineText: String, graphicNotes: String,
         colorHex: String, accentColorHex: String, confidence: Double,
         box: CGRect, position: Int) {
        self.title = title
        self.authorsText = authorsText
        self.spineText = spineText
        self.graphicNotes = graphicNotes
        self.colorHex = colorHex
        self.accentColorHex = accentColorHex
        self.confidence = confidence
        self.publisher = ""
        self.year = ""
        self.isbn = ""
        self.lccn = ""
        self.lcCallNumber = ""
        self.lcClass = ""
        self.subjectsText = ""
        self.catalogSource = ""
        self.catalogStatusRaw = CatalogStatus.pending.rawValue
        self.notes = ""
        self.position = position
        self.boxX0 = box.minX
        self.boxX1 = box.maxX
        self.boxY0 = box.minY
        self.boxY1 = box.maxY
        self.dateAdded = .now
    }

    var catalogStatus: CatalogStatus {
        get { CatalogStatus(rawValue: catalogStatusRaw) ?? .pending }
        set { catalogStatusRaw = newValue.rawValue }
    }

    var box: CGRect { CGRect(x: boxX0, y: boxY0, width: boxX1 - boxX0, height: boxY1 - boxY0) }

    /// The shelf address, e.g. "LIV-A-2-3-07": bookcase LIV-A-2, third shelf from the top, seventh book from the left.
    var address: String {
        guard let shelf else { return "Not on shelf" }
        return "\(shelf.bookcase?.code ?? "?")-\(shelf.number)-\(String(format: "%02d", position))"
    }

    /// A spoken-style version of the address for the finding aid.
    var addressDescription: String {
        guard let shelf, let bookcase = shelf.bookcase else {
            return lastAddress.isEmpty ? "Not on a shelf" : "Not on shelf · last at \(lastAddress)"
        }
        let room = bookcase.roomName.isEmpty ? "" : " in \(bookcase.roomName)"
        return "\(bookcase.name)\(room), shelf \(shelf.number) from the top, book \(position) from the left"
    }

    var isOffShelf: Bool { shelf == nil }

    /// Takes the book off its shelf into "Not on shelf", remembering where it was.
    /// The caller renumbers the shelf it left.
    func takeOffShelf() {
        guard shelf != nil else { return }
        lastAddress = address
        shelf = nil
        photo = nil
        offShelfSince = .now
    }

    /// Puts the book on a shelf (back from "Not on shelf", or moved from another shelf).
    func place(on newShelf: Shelf) {
        shelf = newShelf
        offShelfSince = nil
        lastAddress = ""
    }

    /// What copies of the same book share: the title without subtitle or leading article and the
    /// first author's surname, folded. Empty for an unidentified book.
    var copyKey: String { CopyKey.make(title: title, surname: authorSurname) }

    /// A compact title for spine drawings: drops a leading article and any subtitle. A book in a
    /// non-Latin script is drawn with its title as printed on it.
    var shortTitle: String { titleOriginal.isEmpty ? Book.abbreviate(title) : Book.abbreviate(titleOriginal) }

    /// Drops a leading article and any subtitle, for drawing on a spine.
    static func abbreviate(_ fullTitle: String) -> String {
        var t = fullTitle.isEmpty ? "Unidentified" : fullTitle
        if let colon = t.firstIndex(where: { $0 == ":" || $0 == ";" }) { t = String(t[..<colon]) }
        for article in ["The ", "A ", "An "] where t.hasPrefix(article) && t.count > article.count + 3 {
            t = String(t.dropFirst(article.count))
        }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// Surname of the first author, for the foot of a drawn spine.
    var authorSurname: String {
        if !authorHeading.isEmpty, let comma = authorHeading.firstIndex(of: ",") {
            return String(authorHeading[..<comma])
        }
        let first = authorsText.split(separator: ",").first.map(String.init) ?? authorsText
        return first.split(separator: " ").last.map(String.init) ?? ""
    }

    var isUnidentified: Bool { title.isEmpty || catalogStatus == .pending }

    var unpublishedForm: UnpublishedForm {
        get { UnpublishedForm(rawValue: unpublishedFormRaw) ?? .papers }
        set { unpublishedFormRaw = newValue.rawValue }
    }

    /// Marks the book as never published and closes out its catalog status: there is nothing to look up.
    func markUnpublished(_ form: UnpublishedForm) {
        unpublished = true
        unpublishedForm = form
        noLCRecord = true
        if recordSource.isEmpty { recordSource = "From the item" }
        if !title.isEmpty { catalogStatus = .matched }
    }

    var subjects: [String] {
        subjectsText.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Genre/form terms (LCGFT), like `subjects`.
    var genres: [String] {
        genresText.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Catalog notes, one per line.
    var catalogNoteLines: [String] {
        catalogNotes.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Other names (added entries) with their relator terms.
    var addedEntryLines: [AddedEntry] { AddedEntry.parseAll(addedEntries) }

    /// Text used for search: everything a person might type.
    var searchBlob: String {
        [title, subtitle, authorsText, authorHeading, titleOriginal, authorsOriginal, language, spineText, publisher, edition, year, isbn, lccn, lcCallNumber, subjectsText, address, notes,
         genresText, catalogNotes, tableOfContents, addedEntries, physicalDescription, oclcNumber,
         unpublished ? "unpublished \(unpublishedForm.label)" : ""]
            .joined(separator: " ")
    }

    /// Relative width used when drawing this spine in the finding aid.
    var drawingWidth: Double {
        let w = max(boxX1 - boxX0, 0.004)
        guard let photo, photo.pixelHeight > 0 else { return w * 4 }
        // Express spine width relative to photo height so books from different photos compare fairly.
        return w * photo.pixelWidth / photo.pixelHeight
    }
}

// MARK: - Added entries

/// One "other name" on a record (MARC 700/710): an LC heading and an optional RDA relator term,
/// written one per line as "Byard, Paul Spencer — author of introduction".
struct AddedEntry: Hashable, Sendable {
    var heading: String
    var relator: String

    /// Separators accepted between heading and relator; the first one found wins.
    static let separators = [" — ", " – ", " - ", " | "]

    /// Parses one line; nil for a blank line.
    static func parse(_ line: String) -> AddedEntry? {
        let s = line.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        var best: Range<String.Index>?
        for sep in separators {
            if let r = s.range(of: sep), r.lowerBound > s.startIndex, best == nil || r.lowerBound < best!.lowerBound { best = r }
        }
        guard let r = best else { return AddedEntry(heading: s, relator: "") }
        return AddedEntry(heading: String(s[..<r.lowerBound]).trimmingCharacters(in: .whitespaces),
                          relator: String(s[r.upperBound...]).trimmingCharacters(in: .whitespaces))
    }

    static func parseAll(_ text: String) -> [AddedEntry] {
        text.split(whereSeparator: \.isNewline).compactMap { parse(String($0)) }.filter { !$0.heading.isEmpty }
    }

    /// "Heading — relator", or just the heading.
    var line: String { relator.isEmpty ? heading : "\(heading) — \(relator)" }

    /// Rewrites a block of lines with the standard " — " separator.
    static func normalize(_ text: String) -> String { parseAll(text).map(\.line).joined(separator: "\n") }
}

// MARK: - Drawing books in proportion

extension Book {
    /// The book's size in the scan, in units of its photo's height (which, once the photo is framed
    /// to the shelf edges, is about the height of the shelf opening): width is `drawingWidth`,
    /// height the share of the photo the spine fills. A book without a photo (or without a usable
    /// box) takes the median size of the measured books on its shelf.
    var scanSize: CGSize {
        if let measured = measuredScanSize { return measured }
        return Book.medianScanSize(of: (shelf?.books ?? []).compactMap(\.measuredScanSize))
    }

    /// The size read from the photo, or nil when the book has no photo or no usable spine box.
    var measuredScanSize: CGSize? {
        guard let photo, photo.pixelWidth > 0, photo.pixelHeight > 0,
              boxX1 > boxX0, boxY1 - boxY0 > 0.01 else { return nil }
        return CGSize(width: drawingWidth, height: boxY1 - boxY0)
    }

    /// Median width and height of measured books; a nominal thin, full-height book when there are none.
    static func medianScanSize(of sizes: [CGSize]) -> CGSize {
        guard !sizes.isEmpty else { return CGSize(width: 0.03, height: 1) }
        let widths = sizes.map(\.width).sorted()
        let heights = sizes.map(\.height).sorted()
        return CGSize(width: widths[widths.count / 2], height: heights[heights.count / 2])
    }

    /// Scan sizes for the books of one shelf, in the same order, computing the fallback only once.
    static func scanSizes(of books: [Book]) -> [CGSize] {
        let measured = books.map(\.measuredScanSize)
        guard measured.contains(where: { $0 == nil }) else { return measured.map { $0 ?? .zero } }
        let fallback = medianScanSize(of: measured.compactMap { $0 })
        return measured.map { $0 ?? fallback }
    }
}

/// Something other than a book standing on a shelf: a vase, a record box, a clock. Horizontal
/// values run along the shelf in units of photo height, as in `ShelfGeometry`.
struct ShelfObject: Codable, Hashable, Sendable {
    var label: String
    var x0: Double
    var x1: Double
    /// Fraction of the shelf opening's height.
    var height: Double
    var color: String
    /// Rounded things (vases, bowls, globes) are drawn with rounded corners.
    var round: Bool
}

/// The objects on one shelf, and the shelf's width in units of photo height.
struct ShelfObjects: Codable, Hashable, Sendable {
    var units: Double
    var items: [ShelfObject]

    /// Each object as fractions of the shelf's inner width, left to right.
    var placed: [PlacedObject] {
        let total = max(units, items.map(\.x1).max() ?? 0, 0.001)
        return items.sorted { $0.x0 < $1.x0 }.enumerated().map { i, o in
            let x0 = min(max(o.x0, 0), total)
            return PlacedObject(id: i, label: o.label, x: CGFloat(x0 / total),
                                width: CGFloat(max(min(o.x1, total) - x0, 0) / total),
                                height: CGFloat(min(max(o.height, 0.05), 1)), colorHex: o.color, round: o.round)
        }
    }
}

/// One object placed on its shelf drawing, in the same terms as `PlacedSpine`.
struct PlacedObject: Identifiable, Hashable {
    let id: Int
    let label: String
    let x: CGFloat
    let width: CGFloat
    let height: CGFloat
    let colorHex: String
    let round: Bool

    func frame(shelfWidth: CGFloat, shelfHeight: CGFloat, minWidth: CGFloat = 2) -> CGRect {
        let w = max(width * shelfWidth, minWidth)
        let h = height * shelfHeight
        return CGRect(x: x * shelfWidth, y: shelfHeight - h, width: w, height: h)
    }
}

/// One book placed on its shelf drawing. Horizontal values are fractions of the shelf's inner
/// width; `height` is a fraction of the shelf opening's height.
struct PlacedSpine: Identifiable {
    let book: Book
    let x: CGFloat
    let width: CGFloat
    let height: CGFloat
    var id: PersistentIdentifier { book.persistentModelID }

    /// The spine's frame in a shelf drawn `shelfWidth` wide and `shelfHeight` high, bottom-aligned.
    /// Very thin books keep a minimum width so they stay visible; no other book changes size.
    func frame(shelfWidth: CGFloat, shelfHeight: CGFloat, minWidth: CGFloat = 1.5) -> CGRect {
        let w = max(width * shelfWidth, minWidth)
        let h = height * shelfHeight
        return CGRect(x: x * shelfWidth, y: shelfHeight - h, width: w, height: h)
    }
}

/// A shelf laid out as it was photographed: its photos side by side (in `order`) make up the
/// shelf, so a full shelf spans edge to edge and a part-full one keeps its gaps where they are.
struct ShelfGeometry {
    /// Width of the shelf in units of photo height (the sum of its photos' aspect ratios);
    /// zero when nothing is scanned.
    let units: CGFloat
    /// Books left to right.
    let spines: [PlacedSpine]

    init(shelf: Shelf) {
        let books = shelf.orderedBooks
        guard !books.isEmpty else { units = 0; spines = []; return }

        // Where each photo's part of the shelf starts along the shelf, in photo-height units. Only
        // the stretch of each photo between the shelf's ends counts; for older scans, where the ends
        // weren't measured, the stretch from the first book to the last in that photo.
        var offsets: [PersistentIdentifier: (offset: CGFloat, aspect: CGFloat, start: CGFloat)] = [:]
        var photoUnits: CGFloat = 0
        for photo in shelf.orderedPhotos where photo.pixelWidth > 0 && photo.pixelHeight > 0 {
            let aspect = CGFloat(photo.pixelWidth / photo.pixelHeight)
            let span = ShelfGeometry.span(of: photo, books: books)
            offsets[photo.persistentModelID] = (photoUnits, aspect, span.lowerBound)
            photoUnits += aspect * (span.upperBound - span.lowerBound)
        }

        let sizes = Book.scanSizes(of: books)
        let measuredHeights = books.compactMap { b -> CGFloat? in
            let h = b.boxY1 - b.boxY0
            return h > 0.01 ? CGFloat(min(h, 1)) : nil
        }.sorted()
        let medianHeight = measuredHeights.isEmpty ? 0.8 : measuredHeights[measuredHeights.count / 2]
        func height(_ b: Book) -> CGFloat {
            let h = b.boxY1 - b.boxY0
            return h > 0.01 ? CGFloat(min(h, 1)) : medianHeight
        }

        // Extents in photo-height units: from the photo where there is one, otherwise packed after
        // the last book placed so far.
        var extents: [(book: Book, x0: CGFloat, x1: CGFloat, h: CGFloat)] = []
        var end: CGFloat = 0
        var unplaced: [(Book, CGFloat)] = []
        for (book, size) in zip(books, sizes) {
            if let photo = book.photo, let p = offsets[photo.persistentModelID], book.boxX1 > book.boxX0 {
                let x0 = p.offset + max(CGFloat(book.boxX0) - p.start, 0) * p.aspect
                let x1 = p.offset + max(CGFloat(book.boxX1) - p.start, 0) * p.aspect
                extents.append((book, x0, x1, height(book)))
                end = max(end, x1)
            } else {
                unplaced.append((book, max(size.width, 0.004)))
            }
        }
        for (book, w) in unplaced {
            extents.append((book, end, end + w, height(book)))
            end += w
        }
        let total = max(photoUnits, end, 0.001)
        // Books a little past a measured end are kept on the shelf.
        extents = extents.map { e in
            let w = e.x1 - e.x0
            let x0 = min(max(e.x0, 0), max(total - w, 0))
            return (book: e.book, x0: x0, x1: x0 + w, h: e.h)
        }
        units = total
        spines = extents
            .sorted { $0.x0 < $1.x0 }
            .map { PlacedSpine(book: $0.book, x: $0.x0 / total, width: ($0.x1 - $0.x0) / total, height: $0.h) }
    }
}

extension ShelfGeometry {
    /// The part of a photo that is shelf, as fractions of its width.
    static func span(of photo: ShelfPhoto, books: [Book]) -> ClosedRange<CGFloat> {
        if photo.shelfX0 >= 0, photo.shelfX1 > photo.shelfX0 + 0.02, photo.shelfX1 <= 1.0001 {
            return CGFloat(photo.shelfX0)...CGFloat(min(photo.shelfX1, 1))
        }
        let own = books.filter { $0.photo == photo && $0.boxX1 > $0.boxX0 }
        guard let lo = own.map(\.boxX0).min(), let hi = own.map(\.boxX1).max(),
              min(hi, 1) > max(lo, 0) else { return 0...1 }
        return CGFloat(max(lo, 0))...CGFloat(min(hi, 1))
    }
}

/// Every shelf of a bookcase laid out as photographed, with one drawn shelf height for the whole
/// case so its shelves are equal. Build once per bookcase per render.
struct BookcaseLayout {
    /// Drawn shelf height as a fraction of the shelf's inner width.
    let heightRatio: CGFloat
    private let shelves: [PersistentIdentifier: ShelfGeometry]

    init(bookcase: Bookcase) {
        self.init(shelves: bookcase.orderedShelves)
    }

    init(shelves list: [Shelf]) {
        var shelves: [PersistentIdentifier: ShelfGeometry] = [:]
        var ratios: [CGFloat] = []
        for shelf in list {
            let g = ShelfGeometry(shelf: shelf)
            shelves[shelf.persistentModelID] = g
            if g.units > 0 { ratios.append(1 / g.units) }
        }
        ratios.sort()
        let median = ratios.isEmpty ? 0.28 : ratios[ratios.count / 2]
        heightRatio = min(max(median, 0.12), 0.5)
        self.shelves = shelves
    }

    /// The books of one shelf, placed.
    func spines(on shelf: Shelf) -> [PlacedSpine] {
        shelves[shelf.persistentModelID]?.spines ?? []
    }

    func shelfHeight(forWidth width: CGFloat) -> CGFloat { width * heightRatio }

    /// The largest shelf size that fits `size` without distorting the drawing.
    func shelfSize(fitting size: CGSize) -> CGSize {
        let w = min(size.width, size.height / heightRatio)
        return CGSize(width: w, height: w * heightRatio)
    }
}


// MARK: - Copies

/// Matching key for copies of one book, from a title and an author's surname.
enum CopyKey {
    static func make(title: String, surname: String) -> String {
        guard !title.trimmingCharacters(in: .whitespaces).isEmpty else { return "" }
        return fold(Book.abbreviate(title)) + "|" + fold(surname)
    }

    /// Lowercase, accents removed, anything but letters and digits as one space.
    static func fold(_ s: String) -> String {
        s.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Copies among `books`, by key; only keys held by more than one book.
    static func groups(_ books: [Book]) -> [String: [Book]] {
        var all: [String: [Book]] = [:]
        for b in books {
            let k = b.copyKey
            if !k.isEmpty { all[k, default: []].append(b) }
        }
        return all.filter { $0.value.count > 1 }
    }

    /// The other copies of `book` among `books`.
    static func others(of book: Book, in books: [Book]) -> [Book] {
        let k = book.copyKey
        guard !k.isEmpty else { return [] }
        return books.filter { $0 != book && $0.copyKey == k }
    }
}
