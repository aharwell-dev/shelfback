import Foundation
import CoreGraphics

/// One spine as read by the vision model, in the coordinate space of the image it was given.
struct SpineReading: Codable, Hashable, Sendable {
    var title: String
    var authors: [String]
    var spineText: String
    var publisher: String
    var xStart: Double
    var xEnd: Double
    var yTop: Double
    var yBottom: Double
    var primaryColor: String
    var accentColor: String
    var graphicNotes: String
    var confidence: Double
    /// On a rescan, the number of the previously cataloged book this spine is (nil or 0 when none).
    var known: Int?
    /// For a spine in a non-Latin script: title and authors as written there. `title` and `authors`
    /// then hold the ALA-LC romanization, the form library catalogs file them under. Empty otherwise.
    /// (Optional: readings cached before these existed don't have them.)
    var originalTitle: String?
    var originalAuthors: [String]?
    /// Language of the title, in English (e.g. "Chinese"); empty for English.
    var language: String?

    enum CodingKeys: String, CodingKey {
        case title, authors, publisher, confidence, known, language
        case originalTitle = "original_title", originalAuthors = "original_authors"
        case spineText = "spine_text"
        case xStart = "x_start", xEnd = "x_end", yTop = "y_top", yBottom = "y_bottom"
        case primaryColor = "primary_color", accentColor = "accent_color"
        case graphicNotes = "graphic_notes"
    }
}

/// Something on the shelf that is not a book, in the coordinate space of the image it was given.
struct ObjectReading: Codable, Hashable, Sendable {
    var label: String
    var xStart: Double
    var xEnd: Double
    var yTop: Double
    var yBottom: Double
    var primaryColor: String
    var round: Bool

    enum CodingKeys: String, CodingKey {
        case label, round
        case xStart = "x_start", xEnd = "x_end", yTop = "y_top", yBottom = "y_bottom"
        case primaryColor = "primary_color"
    }
}

enum ClaudeError: LocalizedError {
    case missingKey
    case http(Int, String)
    case refused(String)
    case truncated
    case badResponse(String)
    case stream(String)

    var errorDescription: String? {
        switch self {
        case .missingKey: return "Add your Claude API key in Settings before scanning."
        case .http(401, _):
            return "Claude didn't accept the API key. In Settings, paste the key again; if it still fails, check in the Claude Console that the key is active and hasn't been deleted."
        case .http(403, let body):
            return "This API key isn't allowed to make that request: \(body.prefix(200))"
        case .http(let code, let body): return "Claude API error \(code): \(body.prefix(300))"
        case .refused(let why): return "The request was declined: \(why)"
        case .truncated: return "The response was cut off. Try a photo of fewer books."
        case .badResponse(let s): return "Unexpected response: \(s.prefix(200))"
        case .stream(let s): return "Claude reported an error: \(s)"
        }
    }
}

/// Calls the Claude Messages API over HTTPS (there is no official Swift SDK, so this uses raw HTTP).
struct ClaudeVisionService {
    /// Read at each request, so a key changed in Settings takes effect right away.
    var apiKey: String { AppSettings.apiKey }
    var model: String = AppSettings.model
    var effort: String = AppSettings.effort

    private let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    private static let systemPrompt = """
    You are an expert rare-book librarian and book designer who can identify books from their \
    spines alone. You are shown a photograph of part of a bookshelf. Identify every book whose \
    spine is visible, working strictly from LEFT to RIGHT.

    Use every clue on the spine together: title and author lettering, typeface, spine colors, \
    bands and rules, series design (e.g. Penguin Classics black with orange band, Library of \
    America black with flag stripes, Everyman's Library, Loeb red/green, Taschen, Phaidon, MIT \
    Press, university press house styles), publisher logos and colophons at the foot of the spine. \
    When lettering is partly unreadable, combine the readable fragments with color and graphic \
    design to infer the most likely edition, and lower your confidence accordingly.

    For each spine give its horizontal extent (x_start, x_end) and vertical extent (y_top, y_bottom) \
    as fractions 0–1 of the image width and height, origin at top-left. Adjacent spines should \
    not overlap. Colors are hex like #1A2B3C: primary_color is the dominant spine color, \
    accent_color the most prominent lettering or band color. graphic_notes briefly describes the \
    design in at most twelve words (e.g. "cream spine, red serif caps, black torch at foot"). spine_text is the \
    literal visible text. confidence is 0–1 for the title/author identification.

    shelf_left and shelf_right are where this shelf itself begins and ends in the image, as fractions \
    of its width: the inner face of the bookcase's side panel (or the wall or the shelf board's end) \
    on each side. When the shelf continues beyond that edge of the image, give -1 for that side. \
    They mark the shelf's ends even when books stop short of them, so empty shelf space stays empty.

    Books in non-Latin scripts (Chinese, Japanese, Korean, Russian, Arabic, Hebrew, Greek and others): \
    give title and authors in ALA-LC romanization, the form the Library of Congress catalogs them \
    under (Hanyu Pinyin for Chinese, with syllables grouped into words; modified Hepburn for \
    Japanese; McCune-Reischauer for Korean; the ALA-LC tables for Cyrillic and other scripts), and \
    put the title and authors exactly as written on the spine, in their own script, in \
    original_title and original_authors. spine_text stays the literal text in its own script. For a \
    book in a Latin script, leave original_title empty and original_authors empty. language is the \
    language of the title in English ("Chinese", "French"); leave it empty for English.

    Include spines you cannot identify, with title set to an empty string, so the shelf positions \
    stay correct. Do not include objects that are not books. Return only the JSON.
    """

    /// Added when "Draw objects" is on: things that aren't books are listed too.
    private static let objectsPrompt = """

    Also list, in objects, each thing on the shelf that is not a book (a vase, a bowl, a clock, a \
    box, a stack of records, a framed photograph, a plant), left to right, with the same kind of \
    horizontal and vertical extent. label names it in one or two plain words. primary_color is its \
    dominant color as hex. round is true for rounded things (vases, bowls, globes, pots), false for \
    boxy ones. Leave out bookends and the shelf itself. contents describes, in one to three words, \
    what the shelf holds when no books are visible (e.g. "Ceramics", "Records", "Photographs and \
    objects"); when there are books, set it to an empty string.
    """

    private static let objectsSchemaProperties: [String: Any] = [
        "objects": [
            "type": "array",
            "items": [
                "type": "object",
                "properties": [
                    "label": ["type": "string"],
                    "x_start": ["type": "number"],
                    "x_end": ["type": "number"],
                    "y_top": ["type": "number"],
                    "y_bottom": ["type": "number"],
                    "primary_color": ["type": "string"],
                    "round": ["type": "boolean"]
                ],
                "required": ["label", "x_start", "x_end", "y_top", "y_bottom", "primary_color", "round"],
                "additionalProperties": false
            ]
        ],
        "contents": ["type": "string"]
    ]

    /// The response schema, with the objects list when asked for.
    private static func responseSchema(objects: Bool) -> [String: Any] {
        guard objects else { return schema }
        var s = schema
        var props = s["properties"] as? [String: Any] ?? [:]
        props.merge(objectsSchemaProperties) { $1 }
        s["properties"] = props
        s["required"] = ["books", "shelf_left", "shelf_right", "objects", "contents"]
        return s
    }

    private static let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "books": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "title": ["type": "string"],
                        "authors": ["type": "array", "items": ["type": "string"]],
                        "spine_text": ["type": "string"],
                        "publisher": ["type": "string"],
                        "x_start": ["type": "number"],
                        "x_end": ["type": "number"],
                        "y_top": ["type": "number"],
                        "y_bottom": ["type": "number"],
                        "primary_color": ["type": "string"],
                        "accent_color": ["type": "string"],
                        "graphic_notes": ["type": "string"],
                        "confidence": ["type": "number"],
                        "known": ["type": "integer"],
                        "original_title": ["type": "string"],
                        "original_authors": ["type": "array", "items": ["type": "string"]],
                        "language": ["type": "string"]
                    ],
                    "required": ["title", "authors", "spine_text", "publisher", "x_start", "x_end",
                                 "y_top", "y_bottom", "primary_color", "accent_color",
                                 "graphic_notes", "confidence", "known",
                                 "original_title", "original_authors", "language"],
                    "additionalProperties": false
                ]
            ],
            "shelf_left": ["type": "number"],
            "shelf_right": ["type": "number"]
        ],
        "required": ["books", "shelf_left", "shelf_right"],
        "additionalProperties": false
    ]

    /// Reads all spines in one image (a tile of a shelf photo), streaming progress as it goes.
    ///
    /// `onEvent` is called from a background task for every server event, so the UI can show
    /// that the request is alive, what Claude is examining, and each title as it is written.
    ///
    /// `effort` overrides the setting. `known` lists books previously cataloged on the
    /// shelf, so a spine that is one of them can be matched instead of identified afresh.
    /// `closeUp` tells Claude the image is an enlarged part of the shelf.
    func readSpines(jpeg: Data, ocrHints: [String], effort: String? = nil, known: [String] = [],
                    closeUp: Bool = false, objects: Bool = false,
                    onEvent: @escaping @Sendable (SpineStreamEvent) -> Void = { _ in }) async throws -> SpineScan {
        guard !apiKey.isEmpty else { throw ClaudeError.missingKey }

        var userText = closeUp
            ? "This is an enlarged part of a shelf photo, shown so that hard-to-read spines can be read carefully. Identify every book spine in it, left to right."
            : "Identify every book spine in this shelf photo, left to right."
        if !ocrHints.isEmpty {
            userText += "\n\nOn-device OCR found these text fragments (roughly left to right; may contain errors):\n"
            userText += ocrHints.prefix(160).joined(separator: " · ")
        }
        if known.isEmpty {
            userText += "\n\nSet known to 0 for every spine."
        } else {
            userText += "\n\nThese books were cataloged on this shelf before, left to right. When a spine is clearly one of them, "
            userText += "set known to its number and keep spine_text and graphic_notes short; otherwise set known to 0.\n"
            userText += known.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        }
        let fallback = ClaudeClient.supportsFallback(model)

        var body: [String: Any] = [
            "model": model,
            "max_tokens": 32000,
            "stream": true,
            "system": objects ? Self.systemPrompt + Self.objectsPrompt : Self.systemPrompt,
            // Summarized thinking costs nothing extra and lets the app show what Claude is examining.
            "thinking": ["type": "adaptive", "display": "summarized"],
            "output_config": [
                "effort": effort ?? self.effort,
                "format": ["type": "json_schema", "schema": Self.responseSchema(objects: objects)]
            ],
            "messages": [[
                "role": "user",
                "content": [
                    ["type": "image",
                     "source": ["type": "base64", "media_type": "image/jpeg",
                                "data": jpeg.base64EncodedString()]],
                    ["type": "text", "text": userText]
                ]
            ]]
        ]
        // If a safety classifier declines, let the API retry on a fallback model in the same call.
        if fallback { body["fallbacks"] = "default" }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        // With streaming this is the longest allowed silence between packets, not the total time.
        // The server sends keep-alive pings, so a stall this long means the connection is dead.
        request.timeoutInterval = 90
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("text/event-stream", forHTTPHeaderField: "accept")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        if fallback { request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        onEvent(.uploading(bytes: jpeg.count))
        let bytes = try await openStream(request, onEvent: onEvent)
        onEvent(.connected)

        var text = ""
        var thinking = ""
        var stopReason: String?
        var refusalExplanation: String?
        var lastTitleCount = 0
        var lastThoughtEmit = Date.distantPast
        var usage: [String: Any] = [:]
        var servedModel = model
        defer { if !usage.isEmpty { UsageMeter.shared.record(.scan, model: servedModel, usage: usage) } }

        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            onEvent(.heartbeat)

            switch event["type"] as? String {
            case "content_block_delta":
                let delta = event["delta"] as? [String: Any] ?? [:]
                switch delta["type"] as? String {
                case "text_delta":
                    text += delta["text"] as? String ?? ""
                    let titles = Self.partialTitles(in: text)
                    if titles.count != lastTitleCount {
                        lastTitleCount = titles.count
                        onEvent(.writing(titles: titles))
                    }
                case "thinking_delta":
                    thinking += delta["thinking"] as? String ?? ""
                    if Date().timeIntervalSince(lastThoughtEmit) > 0.6, let snippet = Self.latestThought(thinking) {
                        lastThoughtEmit = Date()
                        onEvent(.thinking(snippet))
                    }
                default: break
                }
            case "content_block_start":
                let block = event["content_block"] as? [String: Any] ?? [:]
                if block["type"] as? String == "fallback" { onEvent(.fellBack) }
                if block["type"] as? String == "text" && text.isEmpty { onEvent(.writing(titles: [])) }
            case "message_start":
                let message = event["message"] as? [String: Any] ?? [:]
                if let m = message["model"] as? String { servedModel = m }
                usage.merge(message["usage"] as? [String: Any] ?? [:]) { $1 }
            case "message_delta":
                usage.merge(event["usage"] as? [String: Any] ?? [:]) { $1 }
                let delta = event["delta"] as? [String: Any] ?? [:]
                if let reason = delta["stop_reason"] as? String { stopReason = reason }
                if let details = delta["stop_details"] as? [String: Any] {
                    refusalExplanation = details["explanation"] as? String
                }
            case "error":
                let err = event["error"] as? [String: Any] ?? [:]
                throw ClaudeError.stream(err["message"] as? String ?? "The stream ended with an error.")
            default:
                break
            }
        }

        if stopReason == "refusal" { throw ClaudeError.refused(refusalExplanation ?? "no explanation") }
        if stopReason == "max_tokens" { throw ClaudeError.truncated }
        guard let textData = text.data(using: .utf8), !text.isEmpty else {
            throw ClaudeError.badResponse("The response contained no results.")
        }
        struct Envelope: Codable {
            let books: [SpineReading]
            let shelfLeft: Double?
            let shelfRight: Double?
            let objects: [ObjectReading]?
            let contents: String?
            enum CodingKeys: String, CodingKey {
                case books, objects, contents, shelfLeft = "shelf_left", shelfRight = "shelf_right"
            }
        }
        do {
            let e = try JSONDecoder().decode(Envelope.self, from: textData)
            func edge(_ v: Double?) -> Double? { v.flatMap { $0 >= 0 && $0 <= 1 ? $0 : nil } }
            return SpineScan(books: e.books, shelfLeft: edge(e.shelfLeft), shelfRight: edge(e.shelfRight),
                             objects: objects ? (e.objects ?? []) : nil, contents: e.contents)
        } catch {
            throw ClaudeError.badResponse("Couldn't read the results: \(text.prefix(120))")
        }
    }

    /// Opens the event stream, retrying rate limits and server errors before any data has arrived.
    private func openStream(_ request: URLRequest, attempts: Int = 3,
                            onEvent: @Sendable (SpineStreamEvent) -> Void) async throws -> URLSession.AsyncBytes {
        var delay: UInt64 = 2_000_000_000
        for attempt in 1...attempts {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw ClaudeError.badResponse("no HTTP response") }
            if http.statusCode == 200 { return bytes }

            var body = ""
            for try await line in bytes.lines { body += line; if body.count > 2000 { break } }
            let retryable = [408, 429, 500, 502, 503, 504, 529].contains(http.statusCode)
            guard retryable, attempt < attempts else { throw ClaudeError.http(http.statusCode, body) }

            var wait = delay
            if let ra = http.value(forHTTPHeaderField: "retry-after"), let s = Double(ra) { wait = UInt64(s * 1_000_000_000) }
            onEvent(.retrying(attempt: attempt + 1, of: attempts, reason: http.statusCode == 429 ? "rate limited" : "server busy"))
            try await Task.sleep(nanoseconds: wait)
            delay *= 2
        }
        throw ClaudeError.badResponse("retries exhausted")
    }

    /// Titles of every book object completed so far in a partial JSON response.
    static func partialTitles(in text: String) -> [String] {
        let range = NSRange(text.startIndex..., in: text)
        return titleRegex.matches(in: text, range: range).compactMap { m in
            Range(m.range(at: 1), in: text).map { String(text[$0]).replacingOccurrences(of: "\\\"", with: "\"") }
        }
    }

    private static let titleRegex = try! NSRegularExpression(pattern: #""title"\s*:\s*"((?:[^"\\]|\\.)*)""#)

    /// The most recent line of Claude's summarized reasoning, trimmed for display.
    static func latestThought(_ thinking: String) -> String? {
        let lines = thinking.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.count > 8 }
        guard var last = lines.last else { return nil }
        last = last.replacingOccurrences(of: "**", with: "")
        return last.count > 140 ? "…" + last.suffix(139) : last
    }
}

/// What one spine-reading request found: the spines, and where the shelf ends in the image
/// (nil for a side where the shelf runs on past the image's edge).
struct SpineScan: Codable, Sendable {
    var books: [SpineReading]
    var shelfLeft: Double?
    var shelfRight: Double?
    /// Things that aren't books; nil when they weren't asked for.
    var objects: [ObjectReading]? = nil
    /// What the shelf holds when it has no books (e.g. "Ceramics"); empty or nil otherwise.
    var contents: String? = nil
}

/// Progress reported while a spine-reading request streams.
enum SpineStreamEvent: Sendable {
    case uploading(bytes: Int)
    case retrying(attempt: Int, of: Int, reason: String)
    case connected
    case heartbeat
    case thinking(String)
    case writing(titles: [String])
    case fellBack
}
