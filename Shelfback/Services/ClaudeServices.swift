import Foundation

/// Minimal non-streaming client for the Claude Messages API (raw HTTPS; there is no official Swift SDK).
struct ClaudeClient {
    /// Read at each request, so a key changed in Settings takes effect right away.
    var apiKey: String { AppSettings.apiKey }
    private let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    /// Sends a request body and returns the decoded response. Retries rate limits and server errors.
    func send(_ body: [String: Any], feature: ClaudeFeature, timeout: TimeInterval = 300) async throws -> [String: Any] {
        guard !apiKey.isEmpty else { throw ClaudeError.missingKey }
        var body = body
        let model = body["model"] as? String ?? ""
        // If a safety classifier declines, let the API retry on a fallback model in the same call.
        // Haiku has no server-side fallback, so the parameter is left off for it.
        let fallback = Self.supportsFallback(model)
        if fallback { body["fallbacks"] = "default" }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        if fallback { request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        var delay: UInt64 = 2_000_000_000
        for attempt in 1...3 {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 200 {
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw ClaudeError.badResponse(String(data: data, encoding: .utf8) ?? "")
                }
                if let usage = json["usage"] as? [String: Any] {
                    UsageMeter.shared.record(feature, model: json["model"] as? String ?? model, usage: usage)
                }
                if json["stop_reason"] as? String == "refusal" {
                    let why = (json["stop_details"] as? [String: Any])?["explanation"] as? String
                    throw ClaudeError.refused(why ?? "no explanation")
                }
                return json
            }
            let retryable = [408, 429, 500, 502, 503, 504, 529].contains(status)
            if !retryable || attempt == 3 {
                throw ClaudeError.http(status, String(data: data, encoding: .utf8) ?? "")
            }
            try await Task.sleep(nanoseconds: delay)
            delay *= 2
        }
        throw ClaudeError.badResponse("retries exhausted")
    }

    /// Whether the model accepts the server-side refusal fallback.
    static func supportsFallback(_ model: String) -> Bool { !model.hasPrefix("claude-haiku") }

    /// The text of the last text block in a response.
    static func text(of response: [String: Any]) -> String? {
        let blocks = response["content"] as? [[String: Any]] ?? []
        return blocks.last { $0["type"] as? String == "text" }?["text"] as? String
    }

    /// Decodes a structured-output response into a Codable type.
    static func decode<T: Decodable>(_ type: T.Type, from response: [String: Any]) throws -> T {
        if response["stop_reason"] as? String == "max_tokens" { throw ClaudeError.truncated }
        guard let text = text(of: response), let data = text.data(using: .utf8) else {
            throw ClaudeError.badResponse("no text in response")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

// MARK: - Librarian: catalog research with web search

/// When the fast catalog sources come up short, asks Claude to research the book on the web,
/// the way a cataloger would: LC catalog first, then WorldCat and other national catalogs,
/// publisher CIP data, and booksellers for edition details.
struct LibrarianService {
    private let client = ClaudeClient()

    private static let system = """
    You are a professional cataloger at the Library of Congress. Given clues read from a book's \
    spine (or cover) in a private library, find the authoritative bibliographic record for the \
    exact edition on the shelf and record it with the record_catalog_entry tool.

    Research order:
    1. The Library of Congress catalog (catalog.loc.gov, lccn.loc.gov). Prefer its LC call number \
       (MARC 050), subject headings (LCSH, 650/651), main entry (100) and edition (250).
    2. When the Library of Congress has no record (common for exhibition catalogs, pamphlets and \
       ephemera): Avery Architectural and Fine Arts Library's catalog (Columbia University Libraries, \
       CLIO), WorldCat, other research library catalogs (including records that carry an LC call \
       number assigned by another library), and the publisher's or museum's own publication list.
    3. The publisher's Cataloging-in-Publication data (often shown on publisher or Google Books pages).
    4. Open Library, Google Books and booksellers (including Amazon listings that appear in search \
       results) for ISBN, edition statement, publisher and date.
    Report in record_source which source the description came from ("Library of Congress", \
    "Avery Library (Columbia)", "WorldCat", "Other library", "Publisher", or "From the item"), and \
    give the OCLC number when you find one.

    Identify the edition: use the publisher, series design, colors and typography described on \
    the spine to choose among editions (e.g. a Penguin Modern Classics paperback vs. the first \
    US hardcover). Give the ISBN of that edition when it can be determined.

    Follow RDA and Library of Congress practice exactly:
    - Call number as displayed in the LC catalog from MARC 050, e.g. "HT167.J3 1961" or \
      "PS3545.H16 Z46 1990". Never invent an LC call number: if no catalog provides one, leave \
      lc_call_number empty and set call_number_source to "None" (the owner's app assigns a local \
      number itself).
    - physical_description as in MARC 300, e.g. "24 pages : illustrations ; 38 cm".
    - Books in non-Latin scripts: title, subtitle, authors and author_heading in ALA-LC \
      romanization, as the Library of Congress records them in the 245 and 100 fields (Hanyu \
      Pinyin for Chinese, e.g. "Zhongguo jian zhu shi"), never a translation. Search the catalogs \
      with the romanized form as well as the original script.
    - notes: general notes as in MARC 500 (one string each); contents: the contents note as in \
      MARC 505, with " -- " between parts.
    - genres: Library of Congress Genre/Form Terms (LCGFT), e.g. "Exhibition catalogs".
    - added_entries: other people and bodies responsible (MARC 700/710) in LC heading form, each \
      with an RDA relator term, e.g. {"heading": "Byard, Paul Spencer", "relator": "author of \
      introduction"} or {"heading": "Architectural League of New York", "relator": "issuing body"}.
    - Subject headings in LCSH form with " -- " between subdivisions, e.g. \
      "City planning -- United States". Use headings from a catalog record when one exists.
    - author_heading in LC name-authority form, e.g. "Jacobs, Jane, 1916-2006".
    - Title and subtitle as transcribed by LC (sentence case is fine); edition as in the 250 field.
    - Never fabricate an ISBN or LCCN; leave a field empty if you cannot verify it.
    Set found to false only if you cannot identify the book at all.

    Be economical: you have only a few searches. Search the Library of Congress catalog first. As \
    soon as one catalog record clearly matches the book, stop searching and record it; leave fields \
    empty rather than searching further for minor details.
    """

    private static let recordTool: [String: Any] = [
        "name": "record_catalog_entry",
        "description": "Record the bibliographic data for the book, following Library of Congress conventions. Call this exactly once, when research is complete.",
        "strict": true,
        "input_schema": [
            "type": "object",
            "properties": [
                "found": ["type": "boolean"],
                "title": ["type": "string"],
                "subtitle": ["type": "string"],
                "authors": ["type": "array", "items": ["type": "string"], "description": "Display form, e.g. Jane Jacobs"],
                "author_heading": ["type": "string"],
                "edition": ["type": "string"],
                "place": ["type": "string"],
                "publisher": ["type": "string"],
                "year": ["type": "string"],
                "isbn": ["type": "string"],
                "lccn": ["type": "string"],
                "lc_call_number": ["type": "string"],
                "call_number_source": ["type": "string",
                                       "enum": ["Library of Congress", "WorldCat", "Other library catalog",
                                                "Publisher CIP", "Open Library", "None"]],
                "subjects": ["type": "array", "items": ["type": "string"]],
                "catalog_url": ["type": "string"],
                "physical_description": ["type": "string"],
                "notes": ["type": "array", "items": ["type": "string"]],
                "contents": ["type": "string"],
                "genres": ["type": "array", "items": ["type": "string"], "description": "LCGFT terms"],
                "added_entries": ["type": "array", "items": [
                    "type": "object",
                    "properties": ["heading": ["type": "string"], "relator": ["type": "string"]],
                    "required": ["heading", "relator"],
                    "additionalProperties": false
                ]],
                "record_source": ["type": "string"],
                "oclc_number": ["type": "string"],
                "confidence": ["type": "number"]
            ],
            "required": ["found", "title", "subtitle", "authors", "author_heading", "edition", "place",
                         "publisher", "year", "isbn", "lccn", "lc_call_number", "call_number_source",
                         "subjects", "catalog_url", "physical_description", "notes", "contents", "genres",
                         "added_entries", "record_source", "oclc_number", "confidence"],
            "additionalProperties": false
        ]
    ]

    func research(_ clues: BookClues, partial: CatalogRecord) async throws -> CatalogRecord? {
        var prompt = "Book to catalog:\n"
        prompt += "Title (as read): \(clues.title)\n"
        if !clues.authors.isEmpty { prompt += "Author(s): \(clues.authors.joined(separator: "; "))\n" }
        if !clues.publisher.isEmpty { prompt += "Publisher on spine: \(clues.publisher)\n" }
        if !clues.spineText.isEmpty { prompt += "Full spine text: \(clues.spineText)\n" }
        if !clues.designNotes.isEmpty { prompt += "Spine design: \(clues.designNotes)\n" }
        if !clues.isbn.isEmpty { prompt += "ISBN: \(clues.isbn)\n" }
        if !partial.isbn.isEmpty || !partial.lccn.isEmpty || !partial.lcCallNumber.isEmpty {
            prompt += "\nAlready found (verify and complete): ISBN \(partial.isbn), LCCN \(partial.lccn), "
            prompt += "call number \(partial.lcCallNumber) from \(partial.callNumberSource), publisher \(partial.publisher), year \(partial.year)\n"
        }

        var messages: [[String: Any]] = [["role": "user", "content": prompt]]
        let base: [String: Any] = [
            "model": AppSettings.model,
            "max_tokens": 16000,
            "system": Self.system,
            "output_config": ["effort": "medium"],
            "tools": [
                ["type": "web_search_20260209", "name": "web_search", "max_uses": 3],
                ["type": "web_fetch_20260209", "name": "web_fetch", "max_uses": 2],
                Self.recordTool
            ],
            "tool_choice": ["type": "auto"]
        ]

        // Server-side tools can pause a long turn; resume by sending the turn back as-is.
        for _ in 0..<4 {
            var body = base
            body["messages"] = messages
            let response = try await client.send(body, feature: .research, timeout: 600)
            let content = response["content"] as? [[String: Any]] ?? []

            if let call = content.first(where: { $0["type"] as? String == "tool_use" && $0["name"] as? String == "record_catalog_entry" }),
               let input = call["input"] as? [String: Any] {
                return Self.record(from: input)
            }
            guard response["stop_reason"] as? String == "pause_turn" else { return nil }
            messages = [messages[0], ["role": "assistant", "content": content]]
        }
        return nil
    }

    private static func record(from i: [String: Any]) -> CatalogRecord? {
        guard i["found"] as? Bool == true else { return nil }
        var r = CatalogRecord()
        r.title = i["title"] as? String ?? ""
        r.subtitle = i["subtitle"] as? String ?? ""
        r.authors = i["authors"] as? [String] ?? []
        r.authorHeading = i["author_heading"] as? String ?? ""
        r.edition = i["edition"] as? String ?? ""
        r.place = i["place"] as? String ?? ""
        r.publisher = i["publisher"] as? String ?? ""
        r.year = i["year"] as? String ?? ""
        r.isbn = i["isbn"] as? String ?? ""
        r.lccn = i["lccn"] as? String ?? ""
        let source = i["call_number_source"] as? String ?? "None"
        if source != "None" {
            r.lcCallNumber = i["lc_call_number"] as? String ?? ""
            r.callNumberSource = source
        }
        r.subjects = i["subjects"] as? [String] ?? []
        r.catalogURL = i["catalog_url"] as? String ?? ""
        r.physicalDescription = i["physical_description"] as? String ?? ""
        r.notes = i["notes"] as? [String] ?? []
        r.tableOfContents = i["contents"] as? String ?? ""
        r.genres = i["genres"] as? [String] ?? []
        r.addedEntries = (i["added_entries"] as? [[String: Any]] ?? []).compactMap { e -> String? in
            let heading = (e["heading"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let relator = (e["relator"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            guard !heading.isEmpty else { return nil }
            return AddedEntry(heading: heading, relator: relator).line
        }
        r.recordSource = i["record_source"] as? String ?? ""
        r.oclcNumber = (i["oclc_number"] as? String ?? "").filter { $0.isASCII && $0.isNumber }
        r.sources = ["Claude research (web)"]
        return r
    }
}

// MARK: - Class numbers for locally assigned call numbers

/// When no Library of Congress record or book in the library shows how a subject is classed,
/// asks Claude for the LC class number from the classification schedules.
struct ClassNumberService {
    struct Suggestion: Sendable {
        let subject: String
        let classNumber: String
        let rationale: String
    }

    private static let tool: [String: Any] = [
        "name": "record_class_numbers",
        "description": "Record one LC Classification class number for each subject heading. Call this exactly once.",
        "strict": true,
        "input_schema": [
            "type": "object",
            "properties": [
                "numbers": ["type": "array", "items": [
                    "type": "object",
                    "properties": [
                        "subject": ["type": "string"],
                        "classNumber": ["type": "string",
                                        "description": "Class letters and number, optionally with a first cutter, e.g. NA680 or NA1123.P47"],
                        "rationale": ["type": "string"]
                    ],
                    "required": ["subject", "classNumber", "rationale"],
                    "additionalProperties": false
                ]]
            ],
            "required": ["numbers"],
            "additionalProperties": false
        ]
    ]

    /// One suggestion per subject heading, for the book described.
    func suggest(subjects: [String], title: String, year: String, authorHeading: String, genres: [String]) async throws -> [Suggestion] {
        guard !subjects.isEmpty else { return [] }
        var lines = ["Title: \(title)"]
        if !authorHeading.isEmpty { lines.append("Main entry: \(authorHeading)") }
        if !year.isEmpty { lines.append("Date: \(year)") }
        if !genres.isEmpty { lines.append("Genre/form: \(genres.joined(separator: "; "))") }
        let instructions = """
            For each of these subject headings, give the Library of Congress Classification class number a cataloger \
            would use if that heading were the book's main subject, from the LC Classification schedules (check the \
            schedules or LC records for comparable works if you need to). Give class letters and number only, adding a \
            first cutter only where the schedule calls for one for the subject itself (for example a person or a place: \
            "NA1123.P47"). Do not add a cutter for this book's author or title, and no date.
            """
        let book = lines.joined(separator: "\n")
        let list = subjects.map { "- \($0)" }.joined(separator: "\n")
        let prompt = "A book in a private library has no Library of Congress record:\n\(book)\n\n\(instructions)\n\nSubjects:\n\(list)"
        var messages: [[String: Any]] = [["role": "user", "content": prompt]]
        for _ in 0..<3 {
            let body: [String: Any] = [
                "model": AppSettings.fastModel, "max_tokens": 8000, "output_config": ["effort": "low"],
                "tools": [["type": "web_search_20260209", "name": "web_search", "max_uses": 2], Self.tool],
                "tool_choice": ["type": "auto"], "messages": messages
            ]
            let response = try await ClaudeClient().send(body, feature: .classNumber, timeout: 300)
            let content = response["content"] as? [[String: Any]] ?? []
            if let call = content.first(where: { $0["type"] as? String == "tool_use" && $0["name"] as? String == "record_class_numbers" }),
               let input = call["input"] as? [String: Any] {
                return (input["numbers"] as? [[String: Any]] ?? []).map {
                    Suggestion(subject: $0["subject"] as? String ?? "", classNumber: $0["classNumber"] as? String ?? "",
                               rationale: $0["rationale"] as? String ?? "")
                }
            }
            guard response["stop_reason"] as? String == "pause_turn" else { return [] }
            messages = [messages[0], ["role": "assistant", "content": content]]
        }
        return []
    }
}

// MARK: - Suggesting possible books

extension LibrarianService {
    private static let suggestTool: [String: Any] = [
        "name": "record_possible_books",
        "description": "Record the books that best fit the description, most likely first. Call this exactly once.",
        "strict": true,
        "input_schema": [
            "type": "object",
            "properties": [
                "books": ["type": "array", "items": [
                    "type": "object",
                    "properties": [
                        "title": ["type": "string"], "subtitle": ["type": "string"],
                        "authors": ["type": "array", "items": ["type": "string"],
                                    "description": "Authors, or editors / the issuing institution for catalogues"],
                        "publisher": ["type": "string"], "year": ["type": "string"], "isbn": ["type": "string"], "notes": ["type": "string"]
                    ],
                    "required": ["title", "subtitle", "authors", "publisher", "year", "isbn", "notes"],
                    "additionalProperties": false
                ]]
            ],
            "required": ["books"],
            "additionalProperties": false
        ]
    ]

    /// Up to five real books that fit a partial description (useful for exhibition catalogues).
    func suggest(_ clues: BookClues) async throws -> [CatalogRecord] {
        var lines: [String] = []
        if !clues.title.isEmpty { lines.append("Title (may be partial): \(clues.title)") }
        if !clues.authors.isEmpty { lines.append("Author/editor: \(clues.authors.joined(separator: "; "))") }
        if !clues.publisher.isEmpty { lines.append("Publisher: \(clues.publisher)") }
        if !clues.isbn.isEmpty { lines.append("ISBN: \(clues.isbn)") }
        if !clues.keywords.isEmpty { lines.append("Other details: \(clues.keywords)") }
        let prompt = "A book in a private library, described by its owner:\n" + lines.joined(separator: "\n") +
            "\n\nFind the real published books that fit, using library catalogs (Library of Congress, WorldCat), publisher and museum " +
            "sites, and booksellers. For exhibition catalogues, list the institution or editors as authors and include the exhibition " +
            "year. Give exact titles as published. Up to five, most likely first; use notes for what distinguishes each (edition, " +
            "exhibition venue, format). Never invent a book or an ISBN."
        var messages: [[String: Any]] = [["role": "user", "content": prompt]]
        for _ in 0..<3 {
            let body: [String: Any] = [
                "model": AppSettings.model, "max_tokens": 8000, "output_config": ["effort": "medium"],
                "tools": [["type": "web_search_20260209", "name": "web_search", "max_uses": 3], Self.suggestTool],
                "tool_choice": ["type": "auto"], "messages": messages
            ]
            let response = try await ClaudeClient().send(body, feature: .suggest, timeout: 300)
            let content = response["content"] as? [[String: Any]] ?? []
            if let call = content.first(where: { $0["type"] as? String == "tool_use" && $0["name"] as? String == "record_possible_books" }),
               let input = call["input"] as? [String: Any] {
                return (input["books"] as? [[String: Any]] ?? []).prefix(5).map { x in
                    var r = CatalogRecord()
                    r.title = x["title"] as? String ?? ""; r.subtitle = x["subtitle"] as? String ?? ""
                    r.authors = x["authors"] as? [String] ?? []; r.publisher = x["publisher"] as? String ?? ""
                    r.year = x["year"] as? String ?? ""; r.isbn = x["isbn"] as? String ?? ""
                    r.sources = ["Claude research (web)"]
                    return r
                }
            }
            guard response["stop_reason"] as? String == "pause_turn" else { return [] }
            messages = [messages[0], ["role": "assistant", "content": content]]
        }
        return []
    }
}

// MARK: - Cover reading

/// Identifies a book from a photo of its cover or title page.
struct CoverReader {
    struct Result: Codable {
        let title: String
        let subtitle: String
        let authors: [String]
        let publisher: String
        let edition: String
        let isbn: String
        let year: String
        let notes: String
        let confidence: Double
    }

    private static let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "title": ["type": "string"], "subtitle": ["type": "string"],
            "authors": ["type": "array", "items": ["type": "string"]],
            "publisher": ["type": "string"], "edition": ["type": "string"],
            "isbn": ["type": "string"], "year": ["type": "string"],
            "notes": ["type": "string"], "confidence": ["type": "number"]
        ],
        "required": ["title", "subtitle", "authors", "publisher", "edition", "isbn", "year", "notes", "confidence"],
        "additionalProperties": false
    ]

    func identify(jpeg: Data) async throws -> Result {
        let body: [String: Any] = [
            "model": AppSettings.model,
            "max_tokens": 4000,
            "output_config": ["effort": "medium", "format": ["type": "json_schema", "schema": Self.schema]],
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]],
                    ["type": "text", "text": """
                     This is a photo of a book's cover, title page, or copyright page. Identify the book and, \
                     as precisely as the image allows, the edition: title, subtitle, authors (display form), \
                     publisher, edition statement, year, and ISBN if printed (digits only). Use notes for \
                     anything that distinguishes the edition (series, format, printing). Leave unknown fields empty.
                     """]
                ]
            ]]
        ]
        let response = try await ClaudeClient().send(body, feature: .cover)
        return try ClaudeClient.decode(Result.self, from: response)
    }
}

// MARK: - Shelves of objects

/// Reads a shelf the user has said holds objects, not books: one look with the simple-task model,
/// no spine reading, no close-ups and no catalog lookups, so it costs a small fraction of a book scan.
struct ShelfObjectReader {
    private struct Result: Codable {
        let objects: [ObjectReading]
        let contents: String
        let shelfLeft: Double
        let shelfRight: Double
        enum CodingKeys: String, CodingKey {
            case objects, contents, shelfLeft = "shelf_left", shelfRight = "shelf_right"
        }
    }

    private static let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "objects": ["type": "array", "items": [
                "type": "object",
                "properties": [
                    "label": ["type": "string"],
                    "x_start": ["type": "number"], "x_end": ["type": "number"],
                    "y_top": ["type": "number"], "y_bottom": ["type": "number"],
                    "primary_color": ["type": "string"],
                    "round": ["type": "boolean"]
                ],
                "required": ["label", "x_start", "x_end", "y_top", "y_bottom", "primary_color", "round"],
                "additionalProperties": false
            ]],
            "contents": ["type": "string"],
            "shelf_left": ["type": "number"],
            "shelf_right": ["type": "number"]
        ],
        "required": ["objects", "contents", "shelf_left", "shelf_right"],
        "additionalProperties": false
    ]

    func read(jpeg: Data) async throws -> SpineScan {
        let body: [String: Any] = [
            "model": AppSettings.fastModel,
            "max_tokens": 4000,
            "output_config": ["effort": "low", "format": ["type": "json_schema", "schema": Self.schema]],
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]],
                    ["type": "text", "text": """
                     This photo shows one shelf of a bookcase that holds things other than books. List each \
                     thing on it from left to right (a vase, a bowl, a clock, a box, a stack of records, a framed \
                     photograph, a plant; a few books lying among them count as one thing, "books"). For each give \
                     label (one or two plain words), its horizontal extent x_start and x_end and vertical extent \
                     y_top and y_bottom as fractions 0–1 of the image (origin top-left), primary_color as hex like \
                     #1A2B3C, and round (true for vases, bowls, globes, pots; false for boxy things). Leave out \
                     bookends and the shelf itself. contents says in one to three words what the shelf holds \
                     (e.g. "Ceramics", "Records", "Photographs and objects"). shelf_left and shelf_right are where \
                     the shelf itself begins and ends in the image, as fractions of its width; -1 where it runs on \
                     past the edge of the photo.
                     """]
                ]
            ]]
        ]
        let response = try await ClaudeClient().send(body, feature: .scan, timeout: 90)
        let r = try ClaudeClient.decode(Result.self, from: response)
        func edge(_ v: Double) -> Double? { v >= 0 && v <= 1 ? v : nil }
        return SpineScan(books: [], shelfLeft: edge(r.shelfLeft), shelfRight: edge(r.shelfRight),
                         objects: r.objects, contents: r.contents)
    }
}

// MARK: - Natural-language search

/// Searches the catalog with a natural-language question ("books about housing policy in
/// New Haven", "the yellow MIT Press book about Las Vegas", "everything by Alexander").
struct CatalogSearchService {
    struct Hit: Codable { let index: Int; let reason: String }
    struct Result: Codable { let interpretation: String; let results: [Hit] }

    private static let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "interpretation": ["type": "string"],
            "results": ["type": "array", "items": [
                "type": "object",
                "properties": ["index": ["type": "integer"], "reason": ["type": "string"]],
                "required": ["index", "reason"],
                "additionalProperties": false
            ]]
        ],
        "required": ["interpretation", "results"],
        "additionalProperties": false
    ]

    /// `catalog` is one line per book, numbered from 1; results refer to those numbers.
    func search(_ query: String, catalog: String) async throws -> Result {
        let body: [String: Any] = [
            "model": AppSettings.fastModel,
            "max_tokens": 8000,
            "system": [
                ["type": "text", "text": """
                 You search a private library catalog for its owner. Each line is one book: \
                 number | title | authors | date | LC call number | subjects | edition/publisher | \
                 shelf address | spine description | notes. Answer the owner's request by returning \
                 the numbers of the books that match, best first (at most 40), with a short reason \
                 for each. Interpret the request generously: topics, people, places, periods, \
                 physical descriptions ("the thick red one"), locations ("on bookcase B"), and \
                 related subjects all count. Use your knowledge of the books themselves, not just \
                 the words in the catalog. If nothing matches, return an empty list. In \
                 interpretation, restate in a few words what you searched for.
                 """],
                ["type": "text", "text": "CATALOG\n" + catalog, "cache_control": ["type": "ephemeral"]]
            ],
            "output_config": ["effort": "low", "format": ["type": "json_schema", "schema": Self.schema]],
            "messages": [["role": "user", "content": query]]
        ]
        let response = try await ClaudeClient().send(body, feature: .search, timeout: 120)
        return try ClaudeClient.decode(Result.self, from: response)
    }
}
