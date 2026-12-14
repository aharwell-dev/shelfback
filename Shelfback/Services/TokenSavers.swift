import Foundation
import CoreGraphics
import SwiftData
import NaturalLanguage
import Vision
import UIKit

// Work done on the device or with free catalog services so that fewer requests go to Claude.

// MARK: - Image fingerprints

/// A 256-bit difference hash: the image reduced to 17 × 16 gray pixels, one bit per horizontal
/// neighbour comparison. Near-identical photos have hashes a few bits apart.
enum ImageHash {
    static func dHash(_ cg: CGImage) -> [UInt64]? {
        let w = 17, h = 16
        var px = [UInt8](repeating: 0, count: w * h)
        let drawn: Bool = px.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        var words = [UInt64](repeating: 0, count: 4)
        var bit = 0
        for y in 0..<h {
            for x in 0..<(w - 1) {
                if px[y * w + x] > px[y * w + x + 1] { words[bit / 64] |= 1 << UInt64(bit % 64) }
                bit += 1
            }
        }
        return words
    }

    static func distance(_ a: [UInt64], _ b: [UInt64]) -> Int {
        zip(a, b).reduce(0) { $0 + ($1.0 ^ $1.1).nonzeroBitCount }
    }
}

/// Spine readings for shelf sections already read, so the same photo scanned again (a retry, or
/// the same picture chosen twice) doesn't go to Claude a second time. Kept in Caches.
final class TileReadingCache: @unchecked Sendable {
    static let shared = TileReadingCache()

    private struct Entry: Codable {
        let hash: [UInt64]
        let aspect: Double
        let readings: [SpineReading]
        var shelfLeft: Double?
        var shelfRight: Double?
        var objects: [ObjectReading]?
        var contents: String?
        let at: Date
    }

    private let lock = NSLock()
    private var entries: [Entry]
    private let url: URL

    private init() {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        url = dir.appendingPathComponent("spine-readings.json")
        entries = (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))) ?? []
    }

    func lookup(_ image: CGImage) -> SpineScan? {
        guard let hash = ImageHash.dHash(image) else { return nil }
        let aspect = Double(image.width) / Double(max(image.height, 1))
        lock.lock(); defer { lock.unlock() }
        return entries.last {
            abs($0.aspect - aspect) < 0.02 && ImageHash.distance($0.hash, hash) <= 6
        }.map { SpineScan(books: $0.readings, shelfLeft: $0.shelfLeft, shelfRight: $0.shelfRight,
                         objects: $0.objects, contents: $0.contents) }
    }

    func store(_ image: CGImage, scan: SpineScan) {
        let readings = scan.books
        guard let hash = ImageHash.dHash(image), !readings.isEmpty || !(scan.objects ?? []).isEmpty else { return }
        let aspect = Double(image.width) / Double(max(image.height, 1))
        // Matches to a shelf's earlier books are worked out afresh on every scan.
        let clean = readings.map { r -> SpineReading in var r = r; r.known = nil; return r }
        lock.lock()
        entries.append(Entry(hash: hash, aspect: aspect, readings: clean, shelfLeft: scan.shelfLeft,
                             shelfRight: scan.shelfRight, objects: scan.objects, contents: scan.contents, at: .now))
        if entries.count > 300 { entries.removeFirst(entries.count - 300) }
        let data = try? JSONEncoder().encode(entries)
        lock.unlock()
        if let data { try? data.write(to: url, options: .atomic) }
    }
}

// MARK: - Books already on a shelf

/// A book already cataloged on the shelf being rescanned. A spine that matches it keeps the
/// existing record instead of being looked up again.
struct KnownBook: Sendable {
    let id: PersistentIdentifier
    let title: String
    let authors: String
    let record: CatalogRecord
    /// Where the book is (or, for one not on a shelf, last was).
    var address = ""
    /// `CopyKey` of the book, for matching against the rest of the library.
    var key = ""

    /// The line shown to Claude.
    var line: String { authors.isEmpty ? title : "\(title) — \(authors)" }

    @MainActor
    static func onShelf(_ shelf: Shelf) -> [KnownBook] {
        shelf.books.sorted { $0.position < $1.position }
            .filter { !$0.title.isEmpty }
            .prefix(200)
            .map { KnownBook(id: $0.persistentModelID, title: $0.title, authors: $0.authorsText, record: CatalogRecord(book: $0)) }
    }

    /// Pairs scanned spines with the shelf's earlier books: by Claude's `known` number when the
    /// titles agree, otherwise by a close title (and author) match. Each earlier book is used once.
    static func agrees(_ r: SpineReading, _ k: KnownBook, strict: Bool) -> Bool {
        guard !r.title.isEmpty else { return false }
        let t = max(TextMatch.score(r.title, k.title), TextMatch.score(k.title, r.title))
        guard t >= (strict ? 0.85 : 0.5) else { return false }
        if strict, let first = r.authors.first, !k.authors.isEmpty {
            return TextMatch.score(MatchCheck.surname(first), k.authors) > 0.5
        }
        return true
    }

    static func match(_ books: inout [DraftBook], to known: [KnownBook], used: inout Set<Int>) {
        guard !known.isEmpty else { return }
        for i in books.indices {
            let r = books[i].reading
            var pick: Int?
            if let n = r.known, n > 0, known.indices.contains(n - 1), !used.contains(n - 1), agrees(r, known[n - 1], strict: false) {
                pick = n - 1
            } else {
                pick = known.indices.first { !used.contains($0) && agrees(r, known[$0], strict: true) }
            }
            guard let k = pick else { continue }
            used.insert(k)
            books[i].catalog = known[k].record
            books[i].existing = known[k].id
        }
    }
}

/// The rest of the library, for a scan to check before any catalog lookup: books not on a shelf,
/// and books on other shelves (which may have been moved here).
struct LibraryPool: Sendable {
    var offShelf: [KnownBook] = []
    /// Books on other shelves by `CopyKey`, and by folded surname of the first author.
    var byKey: [String: KnownBook] = [:]
    var bySurname: [String: [KnownBook]] = [:]

    var isEmpty: Bool { offShelf.isEmpty && byKey.isEmpty }

    /// Everything in the library except the books on `shelf`.
    @MainActor
    static func around(_ shelf: Shelf) -> LibraryPool {
        var pool = LibraryPool()
        guard let context = shelf.modelContext,
              let books = try? context.fetch(FetchDescriptor<Book>()) else { return pool }
        let here = shelf.persistentModelID
        for b in books where !b.title.isEmpty && b.shelf?.persistentModelID != here {
            let k = KnownBook(id: b.persistentModelID, title: b.title, authors: b.authorsText, record: CatalogRecord(book: b),
                              address: b.shelf == nil ? b.lastAddress : b.address, key: b.copyKey)
            if b.shelf == nil {
                pool.offShelf.append(k)
            } else {
                if !k.key.isEmpty, pool.byKey[k.key] == nil { pool.byKey[k.key] = k }
                let surname = CopyKey.fold(b.authorSurname)
                if !surname.isEmpty { pool.bySurname[surname, default: []].append(k) }
            }
        }
        return pool
    }

    /// Spines not already matched on their own shelf are checked, first against the books not on a
    /// shelf (a book back where it belongs), then against books on other shelves (a book moved
    /// here). A match keeps that book's record, so it isn't looked up or researched again.
    func match(_ books: inout [DraftBook], used: inout Set<PersistentIdentifier>) {
        guard !isEmpty else { return }
        for i in books.indices where books[i].existing == nil {
            let r = books[i].reading
            guard !r.title.isEmpty else { continue }
            let surname = CopyKey.fold(MatchCheck.surname(r.authors.first ?? ""))
            let key = CopyKey.make(title: r.title, surname: r.authors.first.map(MatchCheck.surname) ?? "")
            if let k = offShelf.first(where: { !used.contains($0.id) && ((!key.isEmpty && $0.key == key) || KnownBook.agrees(r, $0, strict: true)) }) {
                used.insert(k.id)
                books[i].catalog = k.record
                books[i].existing = k.id
                books[i].origin = .offShelf(k.address)
                continue
            }
            // A book on another shelf counts only with an author to go on, so that a common title
            // alone ("Poems", "Selected essays") doesn't pull in an unrelated book.
            guard !surname.isEmpty else { continue }
            let candidates = [byKey[key]].compactMap { $0 } + (bySurname[surname] ?? [])
            if let k = candidates.first(where: { !used.contains($0.id) && ($0.key == key || KnownBook.agrees(r, $0, strict: true)) }) {
                used.insert(k.id)
                books[i].catalog = k.record
                books[i].existing = k.id
                books[i].origin = .moved(k.address)
            }
        }
    }
}

extension CatalogRecord {
    /// The catalog fields of a saved book, for display while reviewing a rescan.
    @MainActor
    init(book b: Book) {
        self.init()
        title = b.title; subtitle = b.subtitle
        authors = b.authorsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        authorHeading = b.authorHeading; edition = b.edition; place = b.publicationPlace
        publisher = b.publisher; year = b.year; isbn = b.isbn; lccn = b.lccn
        lcCallNumber = b.lcCallNumber; callNumberSource = b.callNumberSource
        subjects = b.subjects
        sources = b.catalogSource.isEmpty ? [] : [b.catalogSource]
        catalogURL = b.catalogURL; physicalDescription = b.physicalDescription
        recordSource = b.recordSource; oclcNumber = b.oclcNumber
    }
}

// MARK: - Research cache

/// Catalog research results, kept so the same book is never researched with Claude twice: on this
/// device for all its libraries, and, when a web companion is paired, on the server, which shares
/// them among everyone who uses it.
actor ResearchCache {
    static let shared = ResearchCache()

    private var local: [String: CachedRecord] = [:]
    private let url: URL

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("research-cache.json")
        local = (try? JSONDecoder().decode([String: CachedRecord].self, from: Data(contentsOf: url))) ?? [:]
    }

    /// Keys a book is known by: its ISBN, and its title with the first author's surname. The same
    /// form as the server's: lowercase, accents removed, anything but a–z and 0–9 as one space.
    static func keys(for clues: BookClues) -> [String] {
        var keys: [String] = []
        let isbn = clues.isbn.uppercased().filter { $0.isASCII && ($0.isNumber || $0 == "X") }
        if isbn.count == 10 || isbn.count == 13 { keys.append("isbn:\(isbn)") }
        let title = fold(clues.title)
        if !title.isEmpty {
            keys.append("t:\(title)|\(fold(surname(clues.authors.first ?? "")))")
        }
        return keys
    }

    static func surname(_ name: String) -> String {
        let n = name.trimmingCharacters(in: .whitespaces)
        if let comma = n.firstIndex(of: ",") { return String(n[..<comma]) }
        return n.split(separator: " ").last.map(String.init) ?? ""
    }

    static func fold(_ s: String) -> String {
        let plain = s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX")).lowercased()
        var out = ""
        var gap = false
        for ch in plain.unicodeScalars {
            if (ch >= "a" && ch <= "z") || (ch >= "0" && ch <= "9") {
                if gap && !out.isEmpty { out += " " }
                out.unicodeScalars.append(ch)
                gap = false
            } else {
                gap = true
            }
        }
        return out
    }

    func get(_ clues: BookClues) async -> CatalogRecord? {
        let keys = Self.keys(for: clues)
        for key in keys { if let hit = local[key] { return hit.record } }
        for key in keys {
            if let remote = await ServerResearchCache.get(key) {
                remember(remote, keys: keys)
                return remote
            }
        }
        return nil
    }

    func put(_ record: CatalogRecord, clues: BookClues) async {
        var keys = Self.keys(for: clues)
        keys += Self.keys(for: BookClues(title: record.title, authors: record.authors, isbn: record.isbn))
        keys = keys.uniqued()
        remember(record, keys: keys)
        for key in keys { await ServerResearchCache.put(key, record: record) }
    }

    private func remember(_ record: CatalogRecord, keys: [String]) {
        for key in keys { local[key] = CachedRecord(record) }
        if local.count > 5000 { local = Dictionary(uniqueKeysWithValues: local.suffix(4000).map { ($0.key, $0.value) }) }
        if let data = try? JSONEncoder().encode(local) { try? data.write(to: url, options: .atomic) }
    }
}

/// A research result in a form that can be stored and sent to the server (field names match the
/// server's JSON records).
struct CachedRecord: Codable, Sendable {
    var title = "", subtitle = "", authorHeading = "", edition = "", place = "", publisher = "", year = ""
    var isbn = "", lccn = "", lcCallNumber = "", callNumberSource = "", catalogURL = ""
    var physicalDescription = "", tableOfContents = "", recordSource = "", oclcNumber = ""
    var authors: [String] = [], subjects: [String] = [], catalogNotes: [String] = [], genres: [String] = []
    var addedEntries: [String] = [], sources: [String] = []

    init(_ r: CatalogRecord) {
        title = r.title; subtitle = r.subtitle; authorHeading = r.authorHeading; edition = r.edition
        place = r.place; publisher = r.publisher; year = r.year; isbn = r.isbn; lccn = r.lccn
        lcCallNumber = r.lcCallNumber; callNumberSource = r.callNumberSource; catalogURL = r.catalogURL
        physicalDescription = r.physicalDescription; tableOfContents = r.tableOfContents
        recordSource = r.recordSource; oclcNumber = r.oclcNumber; authors = r.authors; subjects = r.subjects
        catalogNotes = r.notes; genres = r.genres; addedEntries = r.addedEntries; sources = r.sources
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func s(_ k: CodingKeys) -> String { (try? c.decodeIfPresent(String.self, forKey: k)) ?? "" }
        func a(_ k: CodingKeys) -> [String] { (try? c.decodeIfPresent([String].self, forKey: k)) ?? [] }
        title = s(.title); subtitle = s(.subtitle); authorHeading = s(.authorHeading); edition = s(.edition)
        place = s(.place); publisher = s(.publisher); year = s(.year); isbn = s(.isbn); lccn = s(.lccn)
        lcCallNumber = s(.lcCallNumber); callNumberSource = s(.callNumberSource); catalogURL = s(.catalogURL)
        physicalDescription = s(.physicalDescription); tableOfContents = s(.tableOfContents)
        recordSource = s(.recordSource); oclcNumber = s(.oclcNumber)
        authors = a(.authors); subjects = a(.subjects); catalogNotes = a(.catalogNotes); genres = a(.genres)
        addedEntries = a(.addedEntries); sources = a(.sources)
    }

    var record: CatalogRecord {
        var r = CatalogRecord()
        r.title = title; r.subtitle = subtitle; r.authorHeading = authorHeading; r.edition = edition
        r.place = place; r.publisher = publisher; r.year = year; r.isbn = isbn; r.lccn = lccn
        r.lcCallNumber = lcCallNumber; r.callNumberSource = callNumberSource; r.catalogURL = catalogURL
        r.physicalDescription = physicalDescription; r.tableOfContents = tableOfContents
        r.recordSource = recordSource; r.oclcNumber = oclcNumber; r.authors = authors; r.subjects = subjects
        r.notes = catalogNotes; r.genres = genres; r.addedEntries = addedEntries
        r.sources = sources.isEmpty ? ["Claude research (web)"] : sources
        return r
    }
}

// MARK: - Library of Congress authority records

/// Class numbers from LC authority records (MARC 053), looked up at id.loc.gov before asking Claude.
enum LCAuthority {
    struct ClassNumber: Sendable {
        let number: String
        /// True when the authority gives a span of numbers and this is its start.
        let isRange: Bool
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.httpAdditionalHeaders = ["User-Agent": "Shelfback/0.2 (personal library cataloging app)"]
        return URLSession(configuration: config)
    }()

    /// The class number recorded in the subject or name authority for a heading, if any.
    static func classNumber(for heading: String) async -> ClassNumber? {
        let h = heading.trimmingCharacters(in: .whitespaces)
        guard !h.isEmpty else { return nil }
        // A heading with subdivisions: the authority for the whole string first, then its main heading.
        var tries = [h]
        let main = h.components(separatedBy: " -- ").first ?? h
        if main != h { tries.append(main) }
        for label in tries {
            for scheme in ["subjects", "names"] {
                guard let uri = await authorityURI(label, scheme: scheme),
                      let url = URL(string: uri + ".marcxml.xml"),
                      let result = try? await session.data(from: url),
                      (result.1 as? HTTPURLResponse)?.statusCode == 200,
                      let found = parse053(result.0) else { continue }
                return found
            }
        }
        return nil
    }

    private static func authorityURI(_ label: String, scheme: String) async -> String? {
        let encoded = label.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? label
        guard let url = URL(string: "https://id.loc.gov/authorities/\(scheme)/label/\(encoded)") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        guard let result = try? await session.data(for: request),
              let http = result.1 as? HTTPURLResponse, (200..<400).contains(http.statusCode) else { return nil }
        if let uri = http.value(forHTTPHeaderField: "X-Uri"), !uri.isEmpty { return uri }
        // Redirects are followed, so the final URL is the authority record itself.
        let final = http.url?.absoluteString ?? ""
        return final.contains("/label/") ? nil : final.replacingOccurrences(of: ".html", with: "")
    }

    /// The first 053 field: $a, with $b when it gives the end of a span.
    static func parse053(_ data: Data) -> ClassNumber? {
        let parser = Field053Parser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        xml.parse()
        guard let a = parser.a?.trimmingCharacters(in: .whitespaces), !a.isEmpty else { return nil }
        let b = parser.b?.trimmingCharacters(in: .whitespaces) ?? ""
        return ClassNumber(number: a, isRange: !b.isEmpty)
    }

    private final class Field053Parser: NSObject, XMLParserDelegate {
        var a: String?
        var b: String?
        private var inField = false
        private var done = false
        private var code: String?
        private var text = ""

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            let local = name.split(separator: ":").last.map(String.init) ?? name
            if local == "datafield" { inField = !done && attributes["tag"] == "053" }
            if local == "subfield", inField { code = attributes["code"]; text = "" }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { if code != nil { text += string } }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let local = name.split(separator: ":").last.map(String.init) ?? name
            if local == "subfield", inField, let c = code {
                if c == "a", a == nil { a = text }
                if c == "b", b == nil { b = text }
                code = nil
            }
            if local == "datafield", inField { inField = false; if a != nil { done = true } }
        }
    }
}

// MARK: - Catalog ranking for Ask

/// Ranks every book against a question on the device (sentence embeddings plus words in the
/// title, authors, subjects and description), so only the likeliest hundred go to Claude.
enum LocalSearchRanker {
    struct Entry: Sendable {
        let index: Int
        let text: String
        let title: String
        let subjects: String
    }

    static func top(_ entries: [Entry], query: String, limit: Int = 100) -> [Int] {
        guard entries.count > limit else { return entries.map(\.index) }
        let q = TextMatch.tokens(query)
        let embedding = NLEmbedding.sentenceEmbedding(for: .english)
        let qVector = embedding?.vector(for: query)
        let scored = entries.map { e -> (Int, Double) in
            var s = 0.0
            if !q.isEmpty {
                let all = TextMatch.tokens(e.text)
                s += Double(q.intersection(all).count) / Double(q.count)
                s += 0.5 * Double(q.intersection(TextMatch.tokens(e.title)).count) / Double(q.count)
                s += 0.5 * Double(q.intersection(TextMatch.tokens(e.subjects)).count) / Double(q.count)
            }
            if let embedding, let qVector, let v = embedding.vector(for: String(e.text.prefix(400))) {
                s += max(0, cosine(qVector, v)) * 1.2
            }
            return (e.index, s)
        }
        return scored.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
    }

    private static func cosine(_ a: [Double], _ b: [Double]) -> Double {
        var dot = 0.0, na = 0.0, nb = 0.0
        for i in 0..<min(a.count, b.count) { dot += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i] }
        return na > 0 && nb > 0 ? dot / (na.squareRoot() * nb.squareRoot()) : 0
    }
}

// MARK: - Covers read on the device

/// Reads a cover or title-page photo without Claude: the ISBN from its barcode, or the largest
/// lines of printed text (usually the title and author).
enum CoverScanner {
    struct Reading: Sendable {
        var isbn = ""
        /// Text lines, largest type first.
        var lines: [String] = []
    }

    static func read(_ cg: CGImage) async -> Reading {
        await offMain {
            var reading = Reading()
            let handler = VNImageRequestHandler(cgImage: cg)
            let barcodes = VNDetectBarcodesRequest()
            barcodes.symbologies = [.ean13]
            let text = VNRecognizeTextRequest()
            text.recognitionLevel = .accurate
            text.usesLanguageCorrection = true
            try? handler.perform([barcodes, text])
            for b in barcodes.results ?? [] {
                let digits = (b.payloadStringValue ?? "").filter(\.isNumber)
                if digits.count == 13, digits.hasPrefix("978") || digits.hasPrefix("979") { reading.isbn = digits; break }
            }
            let observed = (text.results ?? []).compactMap { o -> (String, CGFloat)? in
                guard let t = o.topCandidates(1).first, t.confidence > 0.4 else { return nil }
                let s = t.string.trimmingCharacters(in: .whitespacesAndNewlines)
                return s.count >= 2 ? (s, o.boundingBox.height) : nil
            }
            reading.lines = observed.sorted { $0.1 > $1.1 }.prefix(8).map(\.0)
            return reading
        }
    }
}

// MARK: - HathiTrust

/// HathiTrust's catalog API, a free source of full MARC records (with call numbers and subject
/// headings) for books identified by ISBN, LCCN or OCLC number. Tried before Claude research.
enum HathiTrust {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.httpAdditionalHeaders = ["User-Agent": "Shelfback/0.2 (personal library cataloging app)"]
        return URLSession(configuration: config)
    }()

    static func lookup(isbns: [String], lccns: [String], oclc: String) async -> [CatalogRecord] {
        var ids: [(String, String)] = isbns.prefix(3).map { ("isbn", $0) }
        ids += lccns.prefix(2).map { ("lccn", $0.replacingOccurrences(of: " ", with: "")) }
        if !oclc.isEmpty { ids.append(("oclc", oclc)) }
        for (kind, value) in ids where !value.isEmpty {
            guard let url = URL(string: "https://catalog.hathitrust.org/api/volumes/full/\(kind)/\(value).json"),
                  let result = try? await session.data(from: url),
                  (result.1 as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: result.0) as? [String: Any],
                  let records = json["records"] as? [String: Any] else { continue }
            let found = records.compactMap { id, value -> CatalogRecord? in
                guard let marc = (value as? [String: Any])?["marc-xml"] as? String,
                      var r = parseMARC(Data(marc.utf8)) else { return nil }
                r.catalogURL = "https://catalog.hathitrust.org/Record/\(id)"
                r.sources = ["HathiTrust"]
                return r
            }
            if !found.isEmpty { return found }
        }
        return []
    }

    /// The fields of one MARCXML record that the catalog uses.
    static func parseMARC(_ data: Data) -> CatalogRecord? {
        let p = MARCFieldParser()
        let xml = XMLParser(data: data)
        xml.delegate = p
        xml.parse()
        let f = p.fields
        func first(_ tag: String) -> MARCFieldParser.Field? { f.first { $0.tag == tag } }
        func sub(_ field: MARCFieldParser.Field?, _ codes: String) -> String {
            (field?.subfields ?? []).filter { codes.contains($0.code) }.map(\.value).joined(separator: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: " /:;,.=").union(.whitespaces))
        }
        var r = CatalogRecord()
        r.title = sub(first("245"), "a")
        guard !r.title.isEmpty else { return nil }
        r.subtitle = sub(first("245"), "b")
        let main = sub(first("100"), "ad").trimmingCharacters(in: CharacterSet(charactersIn: ",. "))
        if !main.isEmpty {
            r.authorHeading = main
            r.authors = [LCName.displayForm(main)]
        }
        r.edition = sub(first("250"), "a")
        let imprint = first("264") ?? first("260")
        r.place = sub(imprint, "a"); r.publisher = sub(imprint, "b")
        r.year = LCDate.year(from: sub(imprint, "c"))
        r.physicalDescription = sub(first("300"), "abc")
        r.isbn = (first("020")?.subfields.first { $0.code == "a" }?.value ?? "").split(separator: " ").first
            .map { String($0).filter { $0.isNumber || $0 == "X" } } ?? ""
        r.lccn = sub(first("010"), "a")
        if let oclc = f.filter({ $0.tag == "035" }).flatMap(\.subfields).first(where: { $0.value.contains("OCoLC") }) {
            r.oclcNumber = oclc.value.filter(\.isNumber)
        }
        if let lc = first("050") {
            r.lcCallNumber = [sub(lc, "a"), sub(lc, "b")].filter { !$0.isEmpty }.joined(separator: " ")
            r.callNumberSource = lc.ind2 == "0" ? "Library of Congress" : "Other library catalog"
        } else if let local = first("090") {
            r.lcCallNumber = [sub(local, "a"), sub(local, "b")].filter { !$0.isEmpty }.joined(separator: " ")
            r.callNumberSource = "Other library catalog"
        }
        r.subjects = f.filter { ["600", "610", "650", "651"].contains($0.tag) && $0.ind2 == "0" }.map { field in
            field.subfields.filter { "abcdtvxyz".contains($0.code) }
                .map { $0.value.trimmingCharacters(in: CharacterSet(charactersIn: " .,")) }
                .joined(separator: " -- ")
        }.filter { !$0.isEmpty }
        r.genres = f.filter { $0.tag == "655" }.map { sub($0, "a") }.filter { !$0.isEmpty }
        r.recordSource = r.callNumberSource == "Library of Congress" ? "Library of Congress" : "Other library"
        return r
    }

    final class MARCFieldParser: NSObject, XMLParserDelegate {
        struct Subfield { let code: Character; let value: String }
        struct Field { let tag: String; let ind2: String; var subfields: [Subfield] }
        var fields: [Field] = []
        private var current: Field?
        private var code: Character?
        private var text = ""

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            let local = name.split(separator: ":").last.map(String.init) ?? name
            if local == "datafield" {
                current = Field(tag: attributes["tag"] ?? "", ind2: (attributes["ind2"] ?? " ").trimmingCharacters(in: .whitespaces), subfields: [])
            } else if local == "subfield", current != nil {
                code = attributes["code"]?.first; text = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { if code != nil { text += string } }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let local = name.split(separator: ":").last.map(String.init) ?? name
            if local == "subfield", let c = code {
                current?.subfields.append(Subfield(code: c, value: text.trimmingCharacters(in: .whitespacesAndNewlines)))
                code = nil
            } else if local == "datafield", let field = current {
                fields.append(field); current = nil
            }
        }
    }
}
