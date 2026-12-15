import Foundation

/// A bibliographic record assembled from the Library of Congress and other sources,
/// normalized to LC conventions so every book in the catalog reads the same way.
struct CatalogRecord: Sendable {
    var title: String = ""
    var subtitle: String = ""
    var authors: [String] = []          // display form, "Jane Jacobs"
    var authorHeading: String = ""      // LC main entry, "Jacobs, Jane, 1916-2006"
    var edition: String = ""
    var place: String = ""
    var publisher: String = ""
    var year: String = ""
    var isbn: String = ""
    var lccn: String = ""
    var lcCallNumber: String = ""
    var callNumberSource: String = ""
    var subjects: [String] = []
    var sources: [String] = []
    var catalogURL: String = ""
    // RDA/MARC detail
    var physicalDescription: String = ""
    var notes: [String] = []            // general notes (MARC 500), not the owner's notes
    var tableOfContents: String = ""
    var genres: [String] = []           // LCGFT terms, e.g. "Exhibition catalogs"
    var addedEntries: [String] = []     // "Heading — relator"
    var recordSource: String = ""       // "Library of Congress", "Avery Library (Columbia)", "WorldCat", …
    var oclcNumber: String = ""

    var lcClass: String { LCCallNumber.classLetters(lcCallNumber) }
    var isComplete: Bool { !lcCallNumber.isEmpty && !title.isEmpty }
    var hasAuthoritativeCallNumber: Bool {
        !lcCallNumber.isEmpty && !callNumberSource.lowercased().contains("proposed")
    }

    /// Applies LC formatting conventions to every field.
    mutating func normalize() {
        lcCallNumber = LCCallNumber.normalize(lcCallNumber)
        subjects = LCSH.normalize(subjects)
        title = title.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "/:;,.")))
        subtitle = subtitle.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "/:;,.")))
        authorHeading = authorHeading.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",.")))
        if authors.isEmpty, !authorHeading.isEmpty { authors = [LCName.displayForm(authorHeading)] }
        if authorHeading.isEmpty, let first = authors.first { authorHeading = LCName.headingForm(first) }
        publisher = publisher.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",:;")))
        place = place.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "[]:;,")))
        year = LCDate.year(from: year)
        isbn = isbn.replacingOccurrences(of: "-", with: "").trimmingCharacters(in: .whitespaces)
        lccn = lccn.replacingOccurrences(of: " ", with: "")
        oclcNumber = oclcNumber.filter { $0.isASCII && $0.isNumber }
        physicalDescription = physicalDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        tableOfContents = tableOfContents.trimmingCharacters(in: .whitespacesAndNewlines)
        recordSource = recordSource.trimmingCharacters(in: .whitespacesAndNewlines)
        notes = notes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        genres = genres.map { g -> String in
            var t = g.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.hasSuffix(".") { t.removeLast() }
            return t
        }.filter { !$0.isEmpty }.uniqued()
        addedEntries = addedEntries.compactMap { AddedEntry.parse($0)?.line }.filter { !$0.isEmpty }
    }

    /// Takes the Library of Congress's data for this same (already verified) book: its call number,
    /// subject headings, main entry and LCCN, and its transcription of the title.
    mutating func adoptLibraryOfCongress(_ lc: CatalogRecord) {
        if !lc.title.isEmpty { title = lc.title; subtitle = lc.subtitle }
        if !lc.lcCallNumber.isEmpty { lcCallNumber = lc.lcCallNumber; callNumberSource = "Library of Congress" }
        if !lc.subjects.isEmpty { subjects = lc.subjects }
        if !lc.authorHeading.isEmpty { authorHeading = lc.authorHeading }
        if !lc.lccn.isEmpty { lccn = lc.lccn }
        if !lc.catalogURL.isEmpty { catalogURL = lc.catalogURL }
        if edition.isEmpty { edition = lc.edition }
        if place.isEmpty { place = lc.place }
        if publisher.isEmpty { publisher = lc.publisher }
        if year.isEmpty { year = lc.year }
        // LC's descriptive detail, when its record has it.
        if !lc.physicalDescription.isEmpty { physicalDescription = lc.physicalDescription }
        if !lc.notes.isEmpty { notes = lc.notes }
        if !lc.tableOfContents.isEmpty { tableOfContents = lc.tableOfContents }
        if !lc.genres.isEmpty { genres = lc.genres }
        if !lc.addedEntries.isEmpty { addedEntries = lc.addedEntries }
        if !lc.oclcNumber.isEmpty { oclcNumber = lc.oclcNumber }
        if recordSource.isEmpty || !lc.lcCallNumber.isEmpty { recordSource = "Library of Congress" }
        if !sources.contains("Library of Congress") { sources.append("Library of Congress") }
    }

    /// Fills empty fields from another record without overwriting what is already known.
    mutating func fillGaps(from o: CatalogRecord) {
        if title.isEmpty { title = o.title }
        if subtitle.isEmpty { subtitle = o.subtitle }
        if authors.isEmpty { authors = o.authors }
        if authorHeading.isEmpty { authorHeading = o.authorHeading }
        if edition.isEmpty { edition = o.edition }
        if place.isEmpty { place = o.place }
        if publisher.isEmpty { publisher = o.publisher }
        if year.isEmpty { year = o.year }
        if isbn.isEmpty { isbn = o.isbn }
        if lccn.isEmpty { lccn = o.lccn }
        if lcCallNumber.isEmpty { lcCallNumber = o.lcCallNumber; callNumberSource = o.callNumberSource }
        if subjects.isEmpty { subjects = o.subjects }
        if catalogURL.isEmpty { catalogURL = o.catalogURL }
        if physicalDescription.isEmpty { physicalDescription = o.physicalDescription }
        if notes.isEmpty { notes = o.notes }
        if tableOfContents.isEmpty { tableOfContents = o.tableOfContents }
        if genres.isEmpty { genres = o.genres }
        if addedEntries.isEmpty { addedEntries = o.addedEntries }
        if recordSource.isEmpty { recordSource = o.recordSource }
        if oclcNumber.isEmpty { oclcNumber = o.oclcNumber }
        for s in o.sources where !sources.contains(s) { sources.append(s) }
    }
}

/// What the spine (or cover) tells us, used to find the right record and edition.
struct BookClues: Sendable {
    var title: String
    var authors: [String]
    var publisher: String = ""
    var spineText: String = ""
    var designNotes: String = ""
    var isbn: String = ""
    /// Anything else the owner knows ("exhibition catalogue, Carnegie Museum of Art, 1990s").
    var keywords: String = ""
}

/// Finds Library of Congress cataloging for a book, trying sources from most to least authoritative:
///
/// 1. Candidate editions from Google Books and Open Library (tolerant of partial spine titles),
///    choosing the edition whose publisher matches the spine where possible.
/// 2. The LC catalog itself, by ISBN, LCCN, then title and author (MODS records via LC's SRU
///    server and lccn.loc.gov permalinks): authoritative call number, subject headings,
///    main-entry heading, edition and imprint.
/// 3. Open Library edition records (`lc_classifications`) and loc.gov search as fallbacks.
/// 4. Optionally, a Claude research pass with web search for anything still missing, which can
///    consult WorldCat, publisher CIP data and other catalogs, and proposes an LC-style call
///    number (clearly labelled) only when no catalog has one.
struct CatalogService {
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.httpAdditionalHeaders = ["User-Agent": "Shelfback/0.2 (personal library cataloging app)"]
        return URLSession(configuration: config)
    }()

    func lookup(title: String, authors: [String], publisherHint: String = "") async -> CatalogRecord? {
        await lookup(BookClues(title: title, authors: authors, publisher: publisherHint), deep: AppSettings.deepCatalogSearch)
    }

    /// Finds the catalog record for a book in a fixed order, so a record for a different book can
    /// never slip in:
    ///
    /// 1. Identify the book. Candidate editions come from Google Books and Open Library (or from
    ///    Claude research when neither finds it); only candidates whose title and author both match
    ///    what was read or typed are kept. The best of them fixes the book's identity.
    /// 2. Get Library of Congress data last, for exactly that book: by ISBN, LCCN, then title and
    ///    author. Every LC record must match the identified title and author before its call number,
    ///    subject headings or main entry are used.
    /// 3. Verify the finished record against the original clues once more.
    ///
    /// With no title (repairing a record from its spine), the spine text itself is searched, and a
    /// candidate must have its title printed on the spine.
    func lookup(_ clues: BookClues, deep: Bool) async -> CatalogRecord? {
        var clues = clues
        clues.title = clues.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = clues.title
        let spineMode = title.isEmpty && !clues.spineText.trimmingCharacters(in: .whitespaces).isEmpty
        guard !title.isEmpty || !clues.isbn.isEmpty || spineMode else { return nil }
        let author = clues.authors.first ?? ""
        let freeText = spineMode ? MatchCheck.searchText(fromSpine: clues.spineText) : nil
        let isbnHint = clues.isbn

        // 1. Identify the book: title and author must both match.
        async let gb = googleBooks(title: title, author: author, isbn: isbnHint, freeText: freeText)
        async let ol = openLibrarySearch(title: title, author: author, freeText: freeText)
        var candidates = ((await gb) + (await ol)).filter { MatchCheck.verifies($0, clues) }
        candidates.sort { score($0, clues) > score($1, clues) }
        // An ISBN that belongs to none of the matching books is stale (left from a wrong match).
        if !title.isEmpty, !clues.isbn.isEmpty, !candidates.contains(where: { $0.isbn == clues.isbn }) { clues.isbn = "" }

        var identity = candidates.first
        var researched: CatalogRecord?
        if identity == nil, deep, let r = await research(clues, partial: CatalogRecord()),
           MatchCheck.verifies(r, clues) {
            identity = r
            researched = r
        }
        guard var record = identity else { return nil }

        // From here on, everything must match this identified book.
        let anchor = BookClues(title: record.title, authors: record.authors.isEmpty ? clues.authors : record.authors,
                               publisher: record.publisher, isbn: record.isbn)
        let sameBook = candidates.filter { MatchCheck.verifies($0, anchor) }
        let isbns = ([record.isbn] + sameBook.prefix(4).map(\.isbn)).filter { !$0.isEmpty }.uniqued()
        let lccns = ([record.lccn] + sameBook.prefix(4).map(\.lccn)).filter { !$0.isEmpty }.uniqued()

        // 2. Library of Congress data, last, for exactly this book.
        var lc: CatalogRecord?
        for isbn in isbns.prefix(3) where lc == nil { lc = await lcSRU(query: "bath.isbn=\(isbn)", anchor: anchor) }
        for lccn in lccns.prefix(3) where lc == nil { lc = await lcByLCCN(lccn, anchor: anchor) }
        if lc == nil {
            var q = "dc.title=\"\(anchor.title.replacingOccurrences(of: "\"", with: ""))\""
            if let a = anchor.authors.first { q += " and dc.creator=\"\(MatchCheck.surname(a))\"" }
            lc = await lcSRU(query: q, anchor: anchor)
        }
        if let lc { record.adoptLibraryOfCongress(lc) }

        if !record.hasAuthoritativeCallNumber {
            for isbn in isbns.prefix(3) where record.lcCallNumber.isEmpty {
                if let ed = await openLibraryEdition(isbn: isbn), MatchCheck.verifies(ed, anchor) { record.fillGaps(from: ed) }
            }
        }
        if record.lcCallNumber.isEmpty, let loc = await locSearch(anchor: anchor) { record.fillGaps(from: loc) }

        // HathiTrust's MARC records, free, before any Claude research.
        if !record.hasAuthoritativeCallNumber || record.subjects.isEmpty {
            let hathi = await HathiTrust.lookup(isbns: isbns, lccns: lccns, oclc: record.oclcNumber)
                .filter { MatchCheck.verifies($0, anchor) }
            if let best = hathi.first(where: { !$0.lcCallNumber.isEmpty }) ?? hathi.first {
                if !record.hasAuthoritativeCallNumber, !best.lcCallNumber.isEmpty {
                    record.lcCallNumber = best.lcCallNumber; record.callNumberSource = best.callNumberSource
                }
                record.fillGaps(from: best)
                if !record.sources.contains("HathiTrust") { record.sources.append("HathiTrust") }
            }
        }

        // Claude research for a call number or subjects still missing (identity stays fixed).
        if deep, !record.hasAuthoritativeCallNumber || record.subjects.isEmpty {
            let r: CatalogRecord?
            if let researched { r = researched } else { r = await research(anchor, partial: record) }
            if let r, MatchCheck.verifies(r, anchor) {
                if !record.hasAuthoritativeCallNumber, !r.lcCallNumber.isEmpty {
                    record.lcCallNumber = r.lcCallNumber; record.callNumberSource = r.callNumberSource
                }
                record.fillGaps(from: r)
            }
        }

        // 3. Final verification against what was read or typed.
        guard MatchCheck.verifies(record, clues) else { return nil }
        if record.authors.isEmpty { record.authors = clues.authors }
        record.normalize()
        return record
    }

    /// Claude research, through the research cache: a book researched before (on this device, or by
    /// anyone using the same web companion) is not researched again.
    private func research(_ clues: BookClues, partial: CatalogRecord) async -> CatalogRecord? {
        if let hit = await ResearchCache.shared.get(clues) { return hit }
        guard let r = try? await LibrarianService().research(clues, partial: partial) else { return nil }
        await ResearchCache.shared.put(r, clues: clues)
        return r
    }

    /// Possible books for what the owner knows (title or part of it, author/editor/institution,
    /// other details). Searches Google Books and Open Library by title and free text, adds Claude's
    /// web-search suggestions when little is found or details were given, and returns up to eight
    /// distinct editions, best first. The owner picks one; `lookup` then gets its LC record.
    func findCandidates(_ clues: BookClues, deep: Bool) async -> [CatalogRecord] {
        let title = clues.title.trimmingCharacters(in: .whitespaces)
        let free = ([title] + clues.authors + [clues.publisher, clues.keywords])
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        guard !free.isEmpty || !clues.isbn.isEmpty else { return [] }
        let author = clues.authors.first ?? ""

        async let g1 = googleBooks(title: "", author: "", isbn: "", freeText: free)
        async let o1 = openLibrarySearch(title: "", author: "", freeText: free)
        var found = (await g1) + (await o1)
        if !title.isEmpty {
            found += await googleBooks(title: title, author: author, isbn: "")
            found += await openLibrarySearch(title: title, author: author)
        }
        if !clues.isbn.isEmpty { found += await googleBooks(title: "", author: "", isbn: clues.isbn) }
        found = found.filter { !$0.title.isEmpty }

        let wanted = TextMatch.tokens(free)
        func rank(_ c: CatalogRecord) -> Double {
            let have = TextMatch.tokens([c.title, c.subtitle, c.authors.joined(separator: " "), c.publisher, c.year].joined(separator: " "))
            var s = wanted.isEmpty ? 0 : Double(wanted.intersection(have).count) / Double(wanted.count)
            if !title.isEmpty { s += TextMatch.score(title, c.title + " " + c.subtitle) }
            switch MatchCheck.authorsMatch(clues.authors, c) { case true?: s += 0.4; case false?: s -= 0.4; case nil: break }
            if !clues.isbn.isEmpty, c.isbn == clues.isbn { s += 1 }
            return s
        }
        var scored = found.map { ($0, rank($0)) }.filter { $0.1 > 0.25 }

        if deep, scored.count < 3 || !clues.keywords.isEmpty,
           let suggestions = try? await LibrarianService().suggest(clues) {
            scored += suggestions.map { ($0, rank($0) + 0.3) }
        }

        var seen = Set<String>()
        var out: [CatalogRecord] = []
        for (c, _) in scored.sorted(by: { $0.1 > $1.1 }) {
            let key = [c.title.lowercased(), String(c.year.prefix(4)), c.publisher.lowercased().split(separator: " ").first.map(String.init) ?? ""].joined(separator: "|")
            guard seen.insert(key).inserted else { continue }
            var n = c; n.normalize(); out.append(n)
            if out.count == 8 { break }
        }
        return out
    }

    /// How well a verified candidate matches: title, then author, publisher and ISBN.
    private func score(_ c: CatalogRecord, _ clues: BookClues) -> Double {
        var s = clues.title.isEmpty ? MatchCheck.coverage(of: c.title, in: clues.spineText)
                                    : TextMatch.score(clues.title, c.title + " " + c.subtitle)
        if MatchCheck.authorsMatch(clues.authors, c) == true { s += 0.3 }
        if !clues.publisher.isEmpty, TextMatch.score(clues.publisher, c.publisher) > 0.5 { s += 0.2 }
        if !clues.isbn.isEmpty, c.isbn == clues.isbn { s += 0.5 }
        if !c.isbn.isEmpty { s += 0.05 }          // a concrete edition is more useful
        return s
    }

    // MARK: Google Books

    private func googleBooks(title: String, author: String, isbn: String, freeText: String? = nil) async -> [CatalogRecord] {
        var q: String
        if let freeText { q = freeText }
        else if !isbn.isEmpty && title.isEmpty { q = "isbn:\(isbn)" }
        else {
            q = "intitle:\(title)"
            if !author.isEmpty { q += " inauthor:\(MatchCheck.surname(author))" }
        }
        var c = URLComponents(string: "https://www.googleapis.com/books/v1/volumes")!
        c.queryItems = [URLQueryItem(name: "q", value: q), URLQueryItem(name: "maxResults", value: "10"),
                        URLQueryItem(name: "printType", value: "books")]
        guard let json = await getJSON(c.url!) as? [String: Any],
              let items = json["items"] as? [[String: Any]] else { return [] }
        return items.compactMap { item in
            guard let v = item["volumeInfo"] as? [String: Any] else { return nil }
            var r = CatalogRecord()
            r.title = v["title"] as? String ?? ""
            r.subtitle = v["subtitle"] as? String ?? ""
            r.authors = v["authors"] as? [String] ?? []
            r.publisher = v["publisher"] as? String ?? ""
            r.year = v["publishedDate"] as? String ?? ""
            let ids = v["industryIdentifiers"] as? [[String: Any]] ?? []
            r.isbn = (ids.first { $0["type"] as? String == "ISBN_13" } ?? ids.first { $0["type"] as? String == "ISBN_10" })?["identifier"] as? String ?? ""
            r.sources = ["Google Books"]
            return r
        }
    }

    // MARK: Open Library

    private func openLibrarySearch(title: String, author: String, freeText: String? = nil) async -> [CatalogRecord] {
        guard !title.isEmpty || freeText != nil else { return [] }
        var c = URLComponents(string: "https://openlibrary.org/search.json")!
        c.queryItems = [
            freeText.map { URLQueryItem(name: "q", value: $0) } ?? URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "limit", value: "8"),
            URLQueryItem(name: "fields", value: "title,subtitle,author_name,lcc,lccn,isbn,first_publish_year,publisher,subject")
        ]
        if freeText == nil, !author.isEmpty { c.queryItems?.append(URLQueryItem(name: "author", value: author)) }
        guard let json = await getJSON(c.url!) as? [String: Any],
              let docs = json["docs"] as? [[String: Any]] else { return [] }
        return docs.map { d in
            var r = CatalogRecord()
            r.title = d["title"] as? String ?? ""
            r.subtitle = d["subtitle"] as? String ?? ""
            r.authors = d["author_name"] as? [String] ?? []
            r.publisher = (d["publisher"] as? [String])?.first ?? ""
            if let y = d["first_publish_year"] as? Int { r.year = String(y) }
            let isbns = d["isbn"] as? [String] ?? []
            r.isbn = isbns.first(where: { $0.count == 13 }) ?? isbns.first ?? ""
            r.lccn = (d["lccn"] as? [String])?.first ?? ""
            if let lcc = (d["lcc"] as? [String])?.first {
                r.lcCallNumber = LCCallNumber.fromOpenLibrary(lcc)
                r.callNumberSource = "Open Library"
            }
            r.sources = ["Open Library"]
            return r
        }
    }

    private func openLibraryEdition(isbn: String) async -> CatalogRecord? {
        guard let url = URL(string: "https://openlibrary.org/isbn/\(isbn).json"),
              let e = await getJSON(url) as? [String: Any] else { return nil }
        var r = CatalogRecord()
        r.title = e["title"] as? String ?? ""
        r.subtitle = e["subtitle"] as? String ?? ""
        r.edition = e["edition_name"] as? String ?? ""
        r.publisher = (e["publishers"] as? [String])?.first ?? ""
        r.place = (e["publish_places"] as? [String])?.first ?? ""
        r.year = e["publish_date"] as? String ?? ""
        r.lccn = (e["lccn"] as? [String])?.first ?? ""
        r.isbn = isbn
        if let lcc = (e["lc_classifications"] as? [String])?.first(where: { !$0.isEmpty }) {
            r.lcCallNumber = lcc
            r.callNumberSource = "Open Library"
        }
        r.sources = ["Open Library"]
        r.catalogURL = "https://openlibrary.org/isbn/\(isbn)"
        return r
    }

    // MARK: Library of Congress catalog

    /// LC's catalog over SRU. Returns the record for the identified book, or nil.
    private func lcSRU(query: String, anchor: BookClues) async -> CatalogRecord? {
        var c = URLComponents(string: "http://lx2.loc.gov:210/lcdb")!
        c.queryItems = [
            URLQueryItem(name: "version", value: "1.1"),
            URLQueryItem(name: "operation", value: "searchRetrieve"),
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "maximumRecords", value: "5"),
            URLQueryItem(name: "recordSchema", value: "mods")
        ]
        guard let url = c.url, let data = await getData(url) else { return nil }
        let matching = MODSParser.parse(data).filter { MatchCheck.verifies($0, anchor) }
        guard var r = matching.max(by: { TextMatch.score(anchor.title, $0.title) < TextMatch.score(anchor.title, $1.title) }) else { return nil }
        r.sources = ["Library of Congress"]
        if !r.lcCallNumber.isEmpty { r.callNumberSource = "Library of Congress" }
        if !r.lccn.isEmpty { r.catalogURL = "https://lccn.loc.gov/\(r.lccn)" }
        return r
    }

    /// LC records catalogued under a subject heading that carry an LC call number, used as
    /// precedent when a call number has to be assigned locally.
    func lcSubjectPrecedent(_ heading: String) async -> [CatalogRecord] {
        let h = heading.trimmingCharacters(in: .whitespaces)
        guard !h.isEmpty else { return [] }
        let escaped = h.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var c = URLComponents(string: "http://lx2.loc.gov:210/lcdb")!
        c.queryItems = [
            URLQueryItem(name: "version", value: "1.1"),
            URLQueryItem(name: "operation", value: "searchRetrieve"),
            URLQueryItem(name: "query", value: "dc.subject=\"\(escaped)\""),
            URLQueryItem(name: "maximumRecords", value: "50"),
            URLQueryItem(name: "recordSchema", value: "mods")
        ]
        guard let url = c.url, let data = await getData(url) else { return [] }
        return MODSParser.parse(data).filter { !$0.lcCallNumber.isEmpty }
    }

    /// LC permalink record by LCCN; an LCCN from another source must lead to the same book.
    private func lcByLCCN(_ lccn: String, anchor: BookClues) async -> CatalogRecord? {
        let clean = lccn.replacingOccurrences(of: " ", with: "")
        guard let url = URL(string: "https://lccn.loc.gov/\(clean)/mods"),
              let data = await getData(url),
              var r = MODSParser.parse(data).first,
              MatchCheck.verifies(r, anchor) else { return nil }
        if r.lccn.isEmpty { r.lccn = clean }
        r.sources = ["Library of Congress"]
        if !r.lcCallNumber.isEmpty { r.callNumberSource = "Library of Congress" }
        r.catalogURL = "https://lccn.loc.gov/\(clean)"
        return r
    }

    /// loc.gov collections search (JSON), a weaker fallback.
    private func locSearch(anchor: BookClues) async -> CatalogRecord? {
        let author = anchor.authors.first.map(MatchCheck.surname) ?? ""
        var c = URLComponents(string: "https://www.loc.gov/books/")!
        c.queryItems = [
            URLQueryItem(name: "q", value: [anchor.title, author].filter { !$0.isEmpty }.joined(separator: " ")),
            URLQueryItem(name: "fo", value: "json"),
            URLQueryItem(name: "c", value: "8"),
            URLQueryItem(name: "at", value: "results")
        ]
        guard let json = await getJSON(c.url!) as? [String: Any],
              let results = json["results"] as? [[String: Any]] else { return nil }
        for item in results where !Self.firstString(item["call_number"]).isEmpty {
            var r = CatalogRecord()
            r.title = item["title"] as? String ?? ""
            r.authors = Self.strings(item["contributor"])
            r.lcCallNumber = Self.firstString(item["call_number"])
            r.callNumberSource = "Library of Congress"
            r.lccn = Self.firstString(item["number_lccn"])
            r.subjects = Array(Self.strings(item["subject"]).prefix(8))
            r.year = Self.firstString(item["date"])
            r.sources = ["Library of Congress"]
            r.catalogURL = item["id"] as? String ?? ""
            if MatchCheck.verifies(r, anchor) { return r }
        }
        return nil
    }

    // MARK: Helpers

    private func getData(_ url: URL) async -> Data? {
        do {
            let (data, response) = try await session.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return data
        } catch { return nil }
    }

    private func getJSON(_ url: URL) async -> Any? {
        guard let data = await getData(url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private static func strings(_ any: Any?) -> [String] {
        if let a = any as? [String] { return a }
        if let s = any as? String { return [s] }
        return []
    }

    private static func firstString(_ any: Any?) -> String { strings(any).first ?? "" }
}

// MARK: - MODS parsing

/// Parses MODS XML (from LC's SRU server or lccn.loc.gov) into catalog records.
final class MODSParser: NSObject, XMLParserDelegate {
    private var records: [CatalogRecord] = []
    private var current: CatalogRecord?
    private var path: [(name: String, attrs: [String: String])] = []
    private var text = ""
    private var subjectParts: [String] = []
    /// Names and titles inside a <subject>; they lead the heading ("Piano, Renzo -- Exhibitions").
    private var subjectLead: [String] = []
    private var sawTitle = false
    private var nonSort = ""

    // Names on the current record, resolved into main entry and added entries at its end.
    private struct ParsedName { var base: String; var heading: String; var corporate: Bool; var primary: Bool; var role: String }
    private var names: [ParsedName] = []
    private var namePlain: [String] = []
    private var nameFamily: [String] = []
    private var nameGiven: [String] = []
    private var nameTerms: [String] = []
    private var nameDate = ""
    private var nameType = ""
    private var nameIsPrimary = false
    private var roleText = ""
    private var roleCode = ""
    private var contents: [String] = []

    /// Relator codes used when a name's role is given only as a code.
    private static let relatorCodes = ["aut": "author", "edt": "editor", "ill": "illustrator", "trl": "translator",
                                       "pht": "photographer", "ctb": "contributor", "isb": "issuing body",
                                       "his": "host institution", "aui": "author of introduction"]

    static func parse(_ data: Data) -> [CatalogRecord] {
        let delegate = MODSParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        parser.parse()
        return delegate.records
    }

    private func inside(_ name: String) -> Bool { path.contains { $0.name == name } }
    private func attr(_ element: String, _ key: String) -> String? { path.last { $0.name == element }?.attrs[key] }
    /// True when the element being closed is a direct child of <mods>.
    private var topLevel: Bool { path.count >= 2 && path[path.count - 2].name == "mods" }

    /// The name just closed in LC heading form: "Buchanan, Peter, 1942-" (personal) or
    /// "Parent. Subordinate" (corporate). Nil when it has no name parts.
    private func nameHeading() -> (base: String, heading: String, corporate: Bool)? {
        let corporate = nameType == "corporate" || nameType == "conference"
        var base: String
        if !nameFamily.isEmpty {
            base = [nameFamily.joined(separator: " "), nameGiven.joined(separator: " ")].filter { !$0.isEmpty }.joined(separator: ", ")
        } else if corporate {
            base = namePlain.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }.joined(separator: ". ")
        } else {
            base = (namePlain + nameGiven).joined(separator: " ")
        }
        base = base.replacingOccurrences(of: #"[\s,]+$"#, with: "", options: .regularExpression)
        guard !base.isEmpty else { return nil }
        if !nameTerms.isEmpty { base += ", " + nameTerms.joined(separator: " ") }
        if !corporate, base.hasSuffix(".") { base.removeLast() }
        return (base, nameDate.isEmpty ? base : "\(base), \(nameDate)", corporate)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        path.append((elementName, attributeDict))
        text = ""
        switch elementName {
        case "mods":
            current = CatalogRecord()
            sawTitle = false
            names = []; contents = []
        case "subject": subjectParts = []; subjectLead = []
        case "name":
            namePlain = []; nameFamily = []; nameGiven = []; nameTerms = []; nameDate = ""
            roleText = ""; roleCode = ""
            nameType = attributeDict["type"] ?? ""
            nameIsPrimary = attributeDict["usage"] == "primary"
        case "titleInfo": nonSort = ""
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        defer { if !path.isEmpty { path.removeLast() }; text = "" }
        guard current != nil else { return }

        switch elementName {
        case "nonSort" where inside("titleInfo"):
            nonSort = text
        case "title" where inside("titleInfo") && inside("subject"):
            if !value.isEmpty { subjectLead.append(value) }
        case "title" where inside("titleInfo") && !inside("relatedItem"):
            // The first titleInfo without a type is the title proper.
            if !sawTitle && attr("titleInfo", "type") == nil {
                current?.title = (nonSort + value).trimmingCharacters(in: .whitespaces)
                sawTitle = true
            }
        case "subTitle" where inside("titleInfo") && !inside("relatedItem") && !inside("subject"):
            if current?.subtitle.isEmpty == true && attr("titleInfo", "type") == nil { current?.subtitle = value }
        case "namePart" where inside("name") && !inside("relatedItem"):
            guard !value.isEmpty else { break }
            switch path.last?.attrs["type"] ?? "" {
            case "date": if nameDate.isEmpty { nameDate = value }
            case "family": nameFamily.append(value)
            case "given": nameGiven.append(value)
            case "termsOfAddress": nameTerms.append(value)
            default: namePlain.append(value)
            }
        case "roleTerm" where inside("name") && !inside("subject") && !inside("relatedItem"):
            if path.last?.attrs["type"] == "code" {
                if roleCode.isEmpty { roleCode = value }
            } else if roleText.isEmpty {
                roleText = value
            }
        case "name" where inside("subject") && !inside("relatedItem"):
            if let n = nameHeading() { subjectLead.append(n.heading) }
        case "name" where !inside("relatedItem"):
            guard let n = nameHeading() else { break }
            var role = roleText.replacingOccurrences(of: #"[.,;\s]+$"#, with: "", options: .regularExpression)
            if role.isEmpty { role = Self.relatorCodes[roleCode.lowercased()] ?? "" }
            names.append(ParsedName(base: n.base, heading: n.heading, corporate: n.corporate, primary: nameIsPrimary, role: role))
        case "extent" where inside("physicalDescription") && !inside("relatedItem"):
            guard !value.isEmpty else { break }
            if current?.physicalDescription.isEmpty == true { current?.physicalDescription = value }
            else { current?.physicalDescription += " ; " + value }
        case "note" where topLevel:
            if path.last?.attrs["type"] != "statement of responsibility", !value.isEmpty {
                current?.notes.append(value.components(separatedBy: .newlines).joined(separator: " "))
            }
        case "tableOfContents" where topLevel:
            if !value.isEmpty { contents.append(value) }
        case "genre" where topLevel:
            if path.last?.attrs["authority"] == "lcgft", !value.isEmpty {
                current?.genres.append(value.hasSuffix(".") ? String(value.dropLast()) : value)
            }
        case "recordIdentifier" where inside("recordInfo") && !inside("relatedItem"):
            if (path.last?.attrs["source"] ?? "").lowercased().contains("ocolc"), current?.oclcNumber.isEmpty == true {
                current?.oclcNumber = value.filter { $0.isASCII && $0.isNumber }
            }
        case "edition" where inside("originInfo"):
            if current?.edition.isEmpty == true { current?.edition = value }
        case "placeTerm" where inside("originInfo"):
            if path.last?.attrs["type"] == "text", current?.place.isEmpty == true { current?.place = value }
        case "publisher" where inside("originInfo"):
            if current?.publisher.isEmpty == true { current?.publisher = value }
        case "dateIssued" where inside("originInfo"):
            if current?.year.isEmpty == true { current?.year = value }
        case "topic", "geographic", "temporal", "genre":
            if inside("subject") && !value.isEmpty { subjectParts.append(value) }
        case "subject":
            let auth = path.last?.attrs["authority"] ?? ""
            let parts = subjectLead + subjectParts
            if !parts.isEmpty && (auth.isEmpty || auth == "lcsh") {
                current?.subjects.append(parts.joined(separator: " -- "))
            }
        case "classification":
            if path.last?.attrs["authority"] == "lcc", current?.lcCallNumber.isEmpty == true { current?.lcCallNumber = value }
        case "identifier" where !inside("relatedItem"):
            let type = path.last?.attrs["type"] ?? ""
            if type == "isbn", current?.isbn.isEmpty == true {
                current?.isbn = String(value.split(separator: " ").first ?? "")
            } else if type == "lccn", current?.lccn.isEmpty == true {
                current?.lccn = value
            } else if type == "oclc", current?.oclcNumber.isEmpty == true {
                current?.oclcNumber = value.filter { $0.isASCII && $0.isNumber }
            }
        case "mods":
            if var r = current {
                // The primary name is the main entry; otherwise the first name stands in. The rest are added entries.
                let main = names.firstIndex { $0.primary } ?? (names.isEmpty ? nil : 0)
                for (i, n) in names.enumerated() {
                    if i == main { r.authorHeading = n.heading }
                    else { r.addedEntries.append(n.role.isEmpty ? n.heading : "\(n.heading) — \(n.role)") }
                    r.authors.append(n.corporate ? n.base : LCName.displayForm(n.base))
                }
                r.tableOfContents = contents.joined(separator: " -- ")
                r.recordSource = "Library of Congress"
                records.append(r)
            }
            current = nil
        default: break
        }
    }
}

// MARK: - LC conventions

enum LCName {
    /// "Jacobs, Jane, 1916-2006" → "Jane Jacobs"
    static func displayForm(_ heading: String) -> String {
        let parts = heading.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 2, !parts[1].isEmpty, !(parts[1].first?.isNumber ?? false) else {
            return parts.first ?? heading
        }
        return "\(parts[1]) \(parts[0])"
    }

    /// "Jane Jacobs" → "Jacobs, Jane"
    static func headingForm(_ display: String) -> String {
        if display.contains(",") { return display }
        let words = display.split(separator: " ").map(String.init)
        guard words.count >= 2, let last = words.last else { return display }
        return "\(last), \(words.dropLast().joined(separator: " "))"
    }
}

enum LCDate {
    /// Pulls a four-digit year out of strings like "[1961]", "c1961.", "March 3, 1998".
    static func year(from s: String) -> String {
        guard let r = s.range(of: #"(1[5-9]|20)\d{2}"#, options: .regularExpression) else {
            return s.trimmingCharacters(in: .whitespaces)
        }
        return String(s[r])
    }
}

enum LCSH {
    /// Uses " -- " between subdivisions, removes trailing periods and duplicates.
    static func normalize(_ headings: [String]) -> [String] {
        var seen = Set<String>()
        return headings.compactMap { h in
            var s = h.replacingOccurrences(of: "—", with: " -- ")
                .replacingOccurrences(of: "–", with: " -- ")
                .replacingOccurrences(of: #"\s*--\s*"#, with: " -- ", options: .regularExpression)
            s = s.trimmingCharacters(in: CharacterSet(charactersIn: " .;,"))
            guard !s.isEmpty, seen.insert(s.lowercased()).inserted else { return nil }
            return s
        }
    }

    /// The main heading before any subdivision ("City planning -- United States" → "City planning").
    static func main(_ heading: String) -> String {
        heading.components(separatedBy: " -- ").first ?? heading
    }
}

// MARK: - Verifying a match

/// Decides whether a catalog record is the book that was read or typed: the title must match and,
/// when both sides name authors, an author's surname must match too.
enum MatchCheck {
    /// "Jacobs, Jane, 1916-2006" or "Jane Jacobs" → "jacobs"
    static func surname(_ name: String) -> String {
        let n = name.trimmingCharacters(in: .whitespaces)
        if let comma = n.firstIndex(of: ",") { return String(n[..<comma]).trimmingCharacters(in: .whitespaces) }
        return n.split(separator: " ").last.map(String.init) ?? n
    }

    private static func fold(_ s: String) -> String {
        s.lowercased().folding(options: .diacriticInsensitive, locale: nil)
    }

    /// true / false when both sides name authors; nil when either side has none to compare.
    static func authorsMatch(_ wanted: [String], _ c: CatalogRecord) -> Bool? {
        let want = wanted.map { fold(surname($0)) }.filter { $0.count > 1 }
        let names = fold((c.authors + [c.authorHeading]).joined(separator: " "))
        guard !want.isEmpty, !names.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let words = Set(names.components(separatedBy: CharacterSet.letters.inverted))
        return want.contains { w in words.contains(w) || names.contains(w) }
    }

    /// Share of the title's significant words that appear in `text` (e.g. printed on the spine).
    static func coverage(of title: String, in text: String) -> Double {
        let t = TextMatch.tokens(title), x = TextMatch.tokens(text)
        guard !t.isEmpty else { return 0 }
        return Double(t.intersection(x).count) / Double(t.count)
    }

    static func verifies(_ c: CatalogRecord, _ clues: BookClues) -> Bool {
        let full = c.title + " " + c.subtitle
        if !clues.title.isEmpty {
            guard TextMatch.score(clues.title, full) >= 0.5 else { return false }
        } else if !clues.spineText.isEmpty {
            guard !c.title.isEmpty, coverage(of: c.title, in: clues.spineText) >= 0.6 else { return false }
        } else if !clues.isbn.isEmpty {
            guard c.isbn == clues.isbn else { return false }
        }
        if !clues.authors.isEmpty {
            if authorsMatch(clues.authors, c) == false { return false }
        } else if clues.title.isEmpty, !clues.spineText.isEmpty, !c.authors.isEmpty {
            // Repairing from a spine: if the spine shows an author, it has to be this one.
            let spineWords = TextMatch.tokens(clues.spineText)
            let theirs = c.authors.map { fold(surname($0)) }
            let spineHasTheirs = theirs.contains { spineWords.contains($0) }
            if !spineHasTheirs && coverage(of: c.title, in: clues.spineText) < 0.9 { return false }
        }
        return true
    }

    /// Spine text cleaned up for a free-text search (drops very short fragments and punctuation).
    static func searchText(fromSpine spine: String) -> String {
        spine.components(separatedBy: CharacterSet.alphanumerics.union(.whitespaces).inverted).joined(separator: " ")
            .split(separator: " ").filter { $0.count > 1 }.prefix(14).joined(separator: " ")
    }
}

extension Array where Element: Hashable {
    func uniqued() -> [Element] { var seen = Set<Element>(); return filter { seen.insert($0).inserted } }
}

// MARK: - Title matching

enum TextMatch {
    static func tokens(_ s: String) -> Set<String> {
        let stop: Set<String> = ["the", "a", "an", "of", "and", "in", "on", "to", "for"]
        return Set(s.lowercased()
            .folding(options: .diacriticInsensitive, locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count > 1 && !stop.contains($0) })
    }

    /// Overlap of the query's tokens with the candidate's, 0–1. Weighted toward the query
    /// so that a short spine title still matches a long catalog title with subtitle.
    static func score(_ query: String, _ candidate: String) -> Double {
        let q = tokens(query), c = tokens(candidate)
        guard !q.isEmpty, !c.isEmpty else { return 0 }
        let inter = Double(q.intersection(c).count)
        return 0.75 * inter / Double(q.count) + 0.25 * inter / Double(c.count)
    }
}

// MARK: - LC call numbers

enum LCCallNumber {
    /// Converts Open Library's normalized LCC ("HT-0123.00000000.J3 1961") to display form.
    static func fromOpenLibrary(_ normalized: String) -> String {
        let parts = normalized.split(separator: "-", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return normalized }
        let letters = parts[0]
        var rest = parts[1]
        let numChars = rest.prefix { $0.isNumber || $0 == "." }
        rest.removeFirst(numChars.count)
        let numParts = numChars.split(separator: ".", omittingEmptySubsequences: false)
        let whole = String(Int(numParts.first ?? "0") ?? 0)
        let frac = numParts.count > 1 ? numParts[1].replacingOccurrences(of: "0+$", with: "", options: .regularExpression) : ""
        let number = frac.isEmpty ? whole : "\(whole).\(frac)"
        return normalize(letters + number + rest)
    }

    /// One consistent form for every call number, following the LC catalog's display of
    /// MARC 050: class letters and number, the first cutter joined with a period, then any
    /// further cutters and the date separated by single spaces. e.g. "HT167.J3 1961".
    static func normalize(_ raw: String) -> String {
        var s = raw.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        // Class letters followed by a space before the number: "HT 167" → "HT167"
        s = s.replacingOccurrences(of: #"^([A-Z]{1,3})\s+(\d)"#, with: "$1$2", options: .regularExpression)
        // First cutter: "HT167 .J3" / "HT167 J3" → "HT167.J3"
        s = s.replacingOccurrences(of: #"^([A-Z]{1,3}\d+(?:\.\d+)?)\s*\.?\s*([A-Z]\d)"#, with: "$1.$2", options: .regularExpression)
        // Later cutters written with a period: " .Z46" → " Z46"
        s = s.replacingOccurrences(of: #"\s\.([A-Z]\d)"#, with: " $1", options: .regularExpression)
        // A workmark after the year stays lower case: "1992a".
        if let re = try? NSRegularExpression(pattern: #"(\s\d{4})([A-Z])(?=\s|$)"#) {
            let ns = s as NSString
            for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed() {
                let r = m.range(at: 2)
                s = (s as NSString).replacingCharacters(in: r, with: ns.substring(with: r).lowercased())
            }
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    /// The LC class letters; empty for a number in the local series, which is no LC class.
    static func classLetters(_ call: String) -> String {
        if LocalSeries.isLocal(call) { return "" }
        return String(call.trimmingCharacters(in: .whitespaces).prefix { $0.isLetter }).uppercased()
    }

    /// Breaks a call number into spine-label lines: "HT\n167\n.J3\n1961".
    static func labelLines(_ call: String) -> [String] {
        let n = normalize(call)
        guard !n.isEmpty else { return [] }
        let letters = classLetters(n)
        var rest = String(n.dropFirst(letters.count))
        var lines = [letters]
        if let dot = rest.range(of: #"\.[A-Z]"#, options: .regularExpression) {
            lines.append(String(rest[..<dot.lowerBound]))
            rest = String(rest[dot.lowerBound...])
        } else if let space = rest.firstIndex(of: " ") {
            lines.append(String(rest[..<space]))
            rest = String(rest[space...])
        } else {
            lines.append(rest); rest = ""
        }
        lines += rest.split(separator: " ").map(String.init)
        return lines.filter { !$0.isEmpty }
    }

    /// A sortable key that orders call numbers the way they sit on a library shelf:
    /// class letters alphabetically, class number numerically, then cutters as decimals.
    static func sortKey(_ call: String) -> String {
        let s = normalize(call)
        guard !s.isEmpty else { return "~" }
        // The local series for unpublished items follows every LC class, in number order.
        if LocalSeries.isLocal(s) { return "z" + String(format: "%010ld", LocalSeries.number(s) ?? 0) }
        let letters = String(s.prefix { $0.isLetter })
        var rest = s.dropFirst(letters.count).drop { $0 == " " }
        let numStr = String(rest.prefix { $0.isNumber || $0 == "." }.reversed().drop { $0 == "." }.reversed())
        rest = rest.dropFirst(numStr.count)
        let num = Double(numStr) ?? 0
        let numKey = String(format: "%010.4f", num)
        let cutters = rest.replacingOccurrences(of: " ", with: "")
        return letters.padding(toLength: 3, withPad: " ", startingAt: 0) + numKey + cutters
    }
}
