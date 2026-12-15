import Foundation

// RDA/MARC records for Shelfback books: the LC cutter table, call-number pieces, MARC 21 (ISO 2709
// and MARCXML), MODS and a tagged text display, and locally assigned call numbers. The rules match
// the server's marc.js line for line, so the iPhone and the web companion produce identical records.

// MARK: - Book snapshot

/// A value copy of a book's catalog data, safe to hand to background work.
struct BookSnapshot: Sendable {
    var uid: String
    var title: String
    var subtitle: String
    var authorsText: String
    var authorHeading: String
    var edition: String
    var publicationPlace: String
    var publisher: String
    var year: String
    var isbn: String
    var lccn: String
    var lcCallNumber: String
    var callNumberSource: String
    var subjectsText: String
    var genresText: String
    var physicalDescription: String
    var tableOfContents: String
    var catalogNotes: String
    var addedEntries: String
    var recordSource: String
    var oclcNumber: String
    var catalogURL: String
    var callNumberLocal: Bool
    var titleOriginal: String = ""
    var authorsOriginal: String = ""
    /// Empty for a published book; otherwise the `UnpublishedForm` raw value.
    var unpublishedForm: String = ""
    var titleDevised: Bool = false

    init(_ b: Book) {
        uid = b.uid; title = b.title; subtitle = b.subtitle; authorsText = b.authorsText
        authorHeading = b.authorHeading; edition = b.edition; publicationPlace = b.publicationPlace
        publisher = b.publisher; year = b.year; isbn = b.isbn; lccn = b.lccn; lcCallNumber = b.lcCallNumber
        callNumberSource = b.callNumberSource; subjectsText = b.subjectsText; genresText = b.genresText
        physicalDescription = b.physicalDescription; tableOfContents = b.tableOfContents
        catalogNotes = b.catalogNotes; addedEntries = b.addedEntries; recordSource = b.recordSource
        oclcNumber = b.oclcNumber; catalogURL = b.catalogURL; callNumberLocal = b.callNumberLocal
        titleOriginal = b.titleOriginal; authorsOriginal = b.authorsOriginal
        unpublishedForm = b.unpublished ? b.unpublishedForm.rawValue : ""; titleDevised = b.titleDevised
    }

    var unpublished: Bool { !unpublishedForm.isEmpty }

    var subjects: [String] { MARCText.splitList(subjectsText) }
    var shortTitle: String { Book.abbreviate(title) }
}

// MARK: - Text helpers

enum MARCText {
    /// Lower-cased, without diacritics, trimmed.
    static func fold(_ s: String) -> String {
        s.lowercased().folding(options: .diacriticInsensitive, locale: nil).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func trim(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// MARC script identification code for an 880 field's $6: $1 CJK, (N Cyrillic, (3 Arabic,
    /// (2 Hebrew, (S Greek; "(B" (Latin) when none of these.
    static func scriptCode(_ s: String) -> String {
        for u in s.unicodeScalars {
            switch u.value {
            case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x2FA1F: return "$1"
            case 0x0400...0x04FF: return "(N"
            case 0x0600...0x06FF: return "(3"
            case 0x0590...0x05FF: return "(2"
            case 0x0370...0x03FF: return "(S"
            default: continue
            }
        }
        return "(B"
    }

    /// "a | b" → ["a", "b"]
    static func splitList(_ s: String) -> [String] {
        s.split(separator: "|", omittingEmptySubsequences: false).map { trim(String($0)) }.filter { !$0.isEmpty }
    }

    /// One entry per non-blank line.
    static func splitLines(_ s: String) -> [String] {
        s.split(whereSeparator: \.isNewline).map { trim(String($0)) }.filter { !$0.isEmpty }
    }

    static func matches(_ s: String, _ pattern: String, caseInsensitive: Bool = false) -> Bool {
        let options: String.CompareOptions = caseInsensitive ? [.regularExpression, .caseInsensitive] : [.regularExpression]
        return s.range(of: pattern, options: options) != nil
    }

    /// The first four-digit run, e.g. "c1992." → "1992".
    static func yearOf(_ s: String) -> String {
        guard let r = s.range(of: #"\d{4}"#, options: .regularExpression) else { return "" }
        return String(s[r])
    }

    /// Adds a closing period unless the text already ends in - ) . ? or !
    static func endPeriod(_ s: String) -> String {
        if let last = s.last, "-).?!".contains(last) { return s }
        return s + "."
    }

    /// Escapes text for XML, replacing control characters XML can't hold.
    static func xml(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for u in s.unicodeScalars {
            switch u {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            default:
                if u.value < 0x20 && u.value != 0x09 && u.value != 0x0A && u.value != 0x0D { out += " " }
                else { out.unicodeScalars.append(u) }
            }
        }
        return out
    }
}

// MARK: - Call number pieces

extension LCCallNumber {
    private static let classPattern = try! NSRegularExpression(pattern: #"^([A-Z]{1,3}\d+(?:\.\d+)?)(\.[A-Z]\d+)?(.*)$"#)

    /// Class number, first cutter (with its period) and the rest: "NA1123.P47 A4 1989" → ("NA1123", ".P47", " A4 1989").
    static func classParts(_ call: String) -> (number: String, cutter: String, rest: String)? {
        let s = normalize(call)
        let ns = s as NSString
        guard let m = classPattern.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        func group(_ i: Int) -> String {
            let r = m.range(at: i)
            return r.location == NSNotFound ? "" : ns.substring(with: r)
        }
        return (group(1), group(2), group(3))
    }

    /// Class letters + number + first cutter if present: "NA1123.P47 A4 1989" → "NA1123.P47".
    static func classKey(_ call: String) -> String {
        guard let p = classParts(call) else { return "" }
        return p.number + p.cutter
    }

    static func keyHasCutter(_ key: String) -> Bool { MARCText.matches(key, #"\.[A-Z]\d"#) }

    /// The second cutter after the class key: "NA1123.P47 A4 1989" → "A4".
    static func secondCutter(_ call: String) -> String {
        guard let p = classParts(call), !p.cutter.isEmpty else { return "" }
        let next = MARCText.trim(p.rest).components(separatedBy: " ").first ?? ""
        return MARCText.matches(next, #"^[A-Z]\d+[A-Z]?$"#) ? next : ""
    }

    /// MARC 050: $a class number and first cutter, $b the rest. Without a first cutter,
    /// $a is everything before the first space.
    static func split050(_ call: String) -> (a: String, b: String) {
        let s = normalize(call)
        if let p = classParts(s), !p.cutter.isEmpty { return (p.number + p.cutter, MARCText.trim(p.rest)) }
        guard let space = s.firstIndex(of: " ") else { return (s, "") }
        return (String(s[..<space]), MARCText.trim(String(s[s.index(after: space)...])))
    }
}

// MARK: - LC cutter table

/// The LC Cutter table, deterministic. Rows for second letters the table doesn't list (e.g. "Bl",
/// "Sd") use the nearest lower listed letter; this approximates a cataloger's judgment.
enum Cutter {
    private static let vowelTable: [Character: Int] = [
        "b": 2, "d": 3, "l": 4, "m": 4, "n": 5, "p": 6, "r": 7, "s": 8, "t": 8, "u": 9, "v": 9, "w": 9, "x": 9, "y": 9,
        "a": 2, "c": 2, "e": 3, "f": 3, "g": 3, "h": 3, "i": 3, "j": 3, "k": 3, "o": 5, "q": 6, "z": 9
    ]
    private static let quTable: [Character: Int] = ["a": 3, "e": 4, "i": 5, "o": 6, "r": 7, "t": 8, "y": 9]
    private static let consonantTable: [Character: Int] = ["a": 3, "e": 4, "i": 5, "o": 6, "r": 7, "u": 8, "y": 9]

    private static func sDigit(_ c: Character) -> Int {
        if c <= "b" || c == "c" { return 2 }
        if c <= "g" { return 4 }
        if c <= "l" { return 5 }
        if c <= "p" { return 6 }
        if c <= "t" { return 7 }
        if c <= "v" { return 8 }
        return 9
    }

    private static func quDigit(_ c: Character) -> Int {
        if let d = quTable[c] { return d }
        if c <= "d" { return 3 }
        if c <= "h" { return 4 }
        if c <= "n" { return 5 }
        if c <= "q" { return 6 }
        if c <= "s" { return 7 }
        if c <= "x" { return 8 }
        return 9
    }

    private static func consonantDigit(_ c: Character) -> Int {
        if let d = consonantTable[c] { return d }
        if c <= "d" { return 3 }
        if c <= "h" { return 4 }
        if c <= "n" { return 5 }
        if c <= "q" { return 6 }
        if c <= "t" { return 7 }
        if c <= "x" { return 8 }
        return 9
    }

    private static func expansionDigit(_ c: Character) -> Int {
        if c <= "d" { return 3 }
        if c <= "h" { return 4 }
        if c <= "l" { return 5 }
        if c <= "o" { return 6 }
        if c <= "s" { return 7 }
        if c <= "v" { return 8 }
        return 9
    }

    /// "Buchanan" → "B83", "Piano" → "P53", "Smith" → "S65", "Queen" → "Q44", "Adams" → "A33", "Vision" → "V57".
    static func of(_ name: String) -> String {
        let folded = name.folding(options: .diacriticInsensitive, locale: nil).lowercased()
        let s: [Character] = folded.unicodeScalars.filter { $0.value >= 97 && $0.value <= 122 }.map { Character($0) }
        guard let first = s.first else { return "" }
        let letter = String(first).uppercased()
        if s.count == 1 { return letter }
        let digit: Int
        let next: Int
        if "aeiou".contains(first) {
            digit = vowelTable[s[1]] ?? 2; next = 2
        } else if first == "s" {
            if s[1] == "c" && s.count > 2 && s[2] == "h" { digit = 3; next = 3 }
            else { digit = sDigit(s[1]); next = 2 }
        } else if first == "q" {
            if s[1] == "u" { digit = s.count > 2 ? quDigit(s[2]) : 2; next = 3 }
            else { digit = 2; next = 1 }
        } else {
            digit = consonantDigit(s[1]); next = 2
        }
        return letter + String(digit) + (next < s.count ? String(expansionDigit(s[next])) : "")
    }

    private static let articles: Set<String> = ["a", "an", "the", "le", "la", "les", "der", "die", "das", "el", "il", "lo", "gli", "i"]

    /// Cutter for a title, skipping an initial article (and "l'").
    static func forTitle(_ title: String) -> String {
        var t = MARCText.trim(title)
        while let c = t.unicodeScalars.first, !CharacterSet.letters.contains(c), !CharacterSet.decimalDigits.contains(c) {
            t.unicodeScalars.removeFirst()
        }
        let lower = t.lowercased()
        if lower.hasPrefix("l'") || lower.hasPrefix("l’") {
            t = String(t.dropFirst(2))
        } else {
            let words = t.split(whereSeparator: \.isWhitespace)
            let w = lower.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
            if articles.contains(w) && words.count > 1 { t = MARCText.trim(String(t.dropFirst(w.count))) }
        }
        return of(t)
    }
}

// MARK: - Names and headings

enum MARCHeading {
    /// Inverted topical headings ("Architecture, Modern") look like personal names; these qualifiers mark them.
    private static let qualifiers: Set<String> = [
        "modern", "medieval", "ancient", "early", "primitive", "gothic", "baroque", "romanesque", "renaissance",
        "classical", "domestic", "industrial", "public", "commercial", "ecclesiastical", "vernacular", "colonial", "postmodern",
        "international", "municipal", "military", "religious", "rural", "urban", "comparative", "prehistoric", "byzantine", "islamic", "oriental"
    ]
    private static func looksLikeQualifier(_ w: String) -> Bool {
        qualifiers.contains(w) || (w.count >= 5 && MARCText.matches(w, "(ian|ese|ish|ic|al|ern)$"))
    }
    private static let datePattern = #",\s*(?:approximately |active |born |died |b\. |d\. |fl\. )?\d{3,4}\??-?(?:\d{3,4})?\??\.?$"#

    /// Personal-name shape: "Surname, Forename[, dates]", or a heading ending with dates.
    static func isPersonal(_ heading: String) -> Bool {
        let h = MARCText.trim(heading)
        guard !h.isEmpty else { return false }
        if MARCText.matches(h, datePattern, caseInsensitive: true) { return true }
        guard let comma = h.firstIndex(of: ",") else { return false }
        if let paren = h.firstIndex(of: "("), paren < comma { return false }
        if MARCText.trim(String(h[..<comma])).split(whereSeparator: \.isWhitespace).count > 3 { return false }
        let rest = MARCText.fold(String(h[h.index(after: comma)...]))
        let after = rest.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ","))).first ?? ""
        return !after.isEmpty && !looksLikeQualifier(after)
    }

    /// Words that mark a corporate name when they end it, or come before "of" or a parenthetical qualifier.
    private static let corporateWords = [
        "workshop", "associates", "architects", "inc", "museum", "gallery", "galleries", "university", "institute",
        "college", "society", "company", "corporation", "foundation", "league", "library", "partnership", "studio", "studios",
        "department", "council", "commission", "association", "biennale", "firm", "ltd", "academy", "center", "centre"
    ]

    static func looksCorporate(_ heading: String) -> Bool {
        let h = MARCText.fold(heading)
        if MARCText.matches(h, #"\((firm|organization|society)\)"#) { return true }
        return corporateWords.contains { w in MARCText.matches(h, "\\b\(w)\\.?(\\s*$|\\s+of\\b|\\s*\\()") }
    }

    static let formSubdivisions: Set<String> = [
        "exhibitions", "catalogs", "biography", "pictorial works", "periodicals", "bibliography", "dictionaries",
        "guidebooks", "juvenile literature", "maps", "drawings", "designs and plans", "interviews", "congresses",
        "exhibitions catalogs", "sources", "handbooks, manuals, etc."
    ]

    static func isChronological(_ s: String) -> Bool {
        MARCText.matches(s, #"^\d{1,2}(st|nd|rd|th) century"#, caseInsensitive: true)
            || MARCText.matches(s, #"^\d{3,4}(-\d{0,4})?$"#)
            || MARCText.matches(s, #"^to \d{3,4}$"#, caseInsensitive: true)
            || MARCText.matches(s, #"^(ca\. )?\d{3,4}-\d{3,4}$"#)
    }

    /// "Piano, Renzo -- Exhibitions" → ("Piano, Renzo", ["Exhibitions"])
    static func subjectParts(_ subject: String) -> (head: String, subdivisions: [String])? {
        let parts = subject.components(separatedBy: " -- ").map { MARCText.trim($0) }.filter { !$0.isEmpty }
        guard let head = parts.first else { return nil }
        return (head, Array(parts.dropFirst()))
    }

    /// Subfield code for a subject subdivision: $v form, $y period, $x topical.
    static func subdivisionCode(_ s: String) -> String {
        if formSubdivisions.contains(s.lowercased()) { return "v" }
        return isChronological(s) ? "y" : "x"
    }
}

// MARK: - MARC records

struct MARCSubfield: Sendable {
    var code: String
    var value: String
}

struct MARCField: Sendable {
    var tag: String
    var ind1: String = " "
    var ind2: String = " "
    var subfields: [MARCSubfield] = []
    /// Set for control fields (001–009).
    var value: String?
}

struct MARCRecord: Sendable {
    var leader: String
    var fields: [MARCField]
}

enum MARCExport {
    enum Format: String, CaseIterable, Identifiable, Sendable {
        case mrc, marcxml, mods
        var id: String { rawValue }
        var fileExtension: String {
            switch self {
            case .mrc: return "mrc"
            case .marcxml: return "xml"
            case .mods: return "mods.xml"
            }
        }
    }

    private static func sf(_ code: String, _ value: String) -> MARCSubfield { MARCSubfield(code: code, value: value) }

    private static func field(_ tag: String, _ ind1: String, _ ind2: String, _ subfields: [MARCSubfield]) -> MARCField {
        MARCField(tag: tag, ind1: ind1, ind2: ind2, subfields: subfields.filter { !$0.value.isEmpty })
    }

    private static func control(_ tag: String, _ value: String) -> MARCField { MARCField(tag: tag, value: value) }

    /// Adds terminal punctuation to the last subfield.
    private static func finish(_ subs: [MARCSubfield]) -> [MARCSubfield] {
        var s = subs
        if let i = s.indices.last { s[i].value = MARCText.endPeriod(s[i].value) }
        return s
    }

    /// "yyyyMMddHHmmss.0" in UTC.
    private static func stamp(_ d: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC") ?? .current
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
        return String(format: "%04ld%02ld%02ld%02ld%02ld%02ld.0", c.year ?? 0, c.month ?? 0, c.day ?? 0,
                      c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    /// A MARC record for one book, following RDA and LC practice.
    static func record(_ b: BookSnapshot, now: Date = Date()) -> MARCRecord {
        var fields: [MARCField] = []
        let fromLC = b.recordSource == "Library of Congress"
        // Record type and level: language material, or manuscript (t) and mixed materials (p) for
        // an unpublished item; a binder of papers is a collection (c).
        let form = UnpublishedForm(rawValue: b.unpublishedForm)
        let type = form == .manuscript ? "t" : form == .papers ? "p" : "a"
        let level = form == .papers ? "c" : "m"
        let leader = "00000n\(type)\(level) a2200000\(fromLC ? " " : "7")i 4500"
        fields.append(control("001", b.uid))
        let stamped = stamp(now)
        fields.append(control("005", stamped))
        let y = MARCText.yearOf(b.year)
        let yymmdd = String(Array(stamped)[2..<8])
        let fixed = yymmdd + (y.isEmpty ? "n" : "s") + (y.isEmpty ? "uuuu" : y) + "    xx " + String(repeating: "|", count: 17) + "und d"
        fields.append(control("008", fixed))

        if !b.lccn.isEmpty { fields.append(field("010", " ", " ", [sf("a", b.lccn)])) }
        if !b.isbn.isEmpty { fields.append(field("020", " ", " ", [sf("a", b.isbn)])) }
        let oclc = b.oclcNumber.filter { $0.isASCII && $0.isNumber }
        if !oclc.isEmpty { fields.append(field("035", " ", " ", [sf("a", "(OCoLC)\(oclc)")])) }
        fields.append(field("040", " ", " ", [sf("b", "eng"), sf("e", "rda")]))

        if LocalSeries.isLocal(b.lcCallNumber) {
            // The local series isn't an LC number: it goes in a local call number field.
            fields.append(field("099", " ", " ", [sf("a", LCCallNumber.normalize(b.lcCallNumber))]))
        } else if !b.lcCallNumber.isEmpty {
            let parts = LCCallNumber.split050(b.lcCallNumber)
            // 050 _0 only for a number the Library of Congress assigned; anything else is _4.
            let local = b.callNumberLocal || !b.callNumberSource.lowercased().contains("library of congress")
            fields.append(field("050", " ", local ? "4" : "0", [sf("a", parts.a), sf("b", parts.b)]))
        }

        let main = MARCText.trim(b.authorHeading)
        if !main.isEmpty {
            fields.append(MARCHeading.isPersonal(main) ? field("100", "1", " ", [sf("a", main)]) : field("110", "2", " ", [sf("a", main)]))
        }

        let rawTitle = MARCText.trim(b.title)
        let title = rawTitle.isEmpty ? "[Untitled]" : rawTitle
        let lt = title.lowercased()
        let nonfiling = lt.hasPrefix("the ") ? "4" : lt.hasPrefix("an ") ? "3" : lt.hasPrefix("a ") ? "2" : "0"
        var t = [sf("a", title)]
        if !b.subtitle.isEmpty { t[t.count - 1].value += " :"; t.append(sf("b", MARCText.trim(b.subtitle))) }
        if !b.authorsText.isEmpty { t[t.count - 1].value += " /"; t.append(sf("c", MARCText.trim(b.authorsText))) }
        // A title in a non-Latin script: the 245 holds the romanization and links to an 880 with
        // the title as printed ($6 linkage; the script code follows the slash).
        let original = MARCText.trim(b.titleOriginal)
        if !original.isEmpty { t.insert(sf("6", "880-01"), at: 0) }
        fields.append(field("245", main.isEmpty ? "0" : "1", nonfiling, finish(t)))

        if !b.edition.isEmpty { fields.append(field("250", " ", " ", [sf("a", MARCText.trim(b.edition))])) }
        var imprint: [MARCSubfield] = []
        if !b.publicationPlace.isEmpty { imprint.append(sf("a", MARCText.trim(b.publicationPlace))) }
        if !b.publisher.isEmpty {
            if !imprint.isEmpty { imprint[imprint.count - 1].value += " :" }
            imprint.append(sf("b", MARCText.trim(b.publisher)))
        }
        if !y.isEmpty || !b.year.isEmpty {
            if !imprint.isEmpty { imprint[imprint.count - 1].value += "," }
            imprint.append(sf("c", MARCText.trim(b.year)))
        }
        // An unpublished item is produced, not published (264 second indicator 0).
        if !imprint.isEmpty { fields.append(field("264", " ", b.unpublished ? "0" : "1", finish(imprint))) }

        if !b.physicalDescription.isEmpty { fields.append(field("300", " ", " ", [sf("a", MARCText.trim(b.physicalDescription))])) }
        fields.append(field("336", " ", " ", [sf("a", "text"), sf("b", "txt"), sf("2", "rdacontent")]))
        fields.append(field("337", " ", " ", [sf("a", "unmediated"), sf("b", "n"), sf("2", "rdamedia")]))
        fields.append(field("338", " ", " ", [sf("a", "volume"), sf("b", "nc"), sf("2", "rdacarrier")]))
        if b.titleDevised && !rawTitle.isEmpty { fields.append(field("500", " ", " ", [sf("a", "Title devised by cataloger.")])) }
        for n in MARCText.splitLines(b.catalogNotes) { fields.append(field("500", " ", " ", [sf("a", n)])) }
        if !b.tableOfContents.isEmpty { fields.append(field("505", "0", " ", [sf("a", MARCText.trim(b.tableOfContents))])) }

        let added = AddedEntry.parseAll(b.addedEntries)
        var corporate = Set(added.filter { !MARCHeading.isPersonal($0.heading) }.map { MARCText.fold($0.heading) })
        if !main.isEmpty && !MARCHeading.isPersonal(main) { corporate.insert(MARCText.fold(main)) }
        for s in MARCText.splitList(b.subjectsText) {
            guard let p = MARCHeading.subjectParts(s) else { continue }
            let subs = [sf("a", p.head)] + p.subdivisions.map { sf(MARCHeading.subdivisionCode($0), $0) }
            if MARCHeading.isPersonal(p.head) {
                fields.append(field("600", "1", "0", finish(subs)))
            } else if corporate.contains(MARCText.fold(p.head)) || MARCHeading.looksCorporate(p.head) {
                fields.append(field("610", "2", "0", finish(subs)))
            } else {
                fields.append(field("650", " ", "0", finish(subs)))
            }
        }
        for g in MARCText.splitList(b.genresText) {
            fields.append(field("655", " ", "7", [sf("a", MARCText.endPeriod(g)), sf("2", "lcgft")]))
        }
        for e in added {
            let subs = e.relator.isEmpty ? [sf("a", e.heading)] : [sf("a", e.heading + ","), sf("e", e.relator)]
            fields.append(MARCHeading.isPersonal(e.heading) ? field("700", "1", " ", finish(subs)) : field("710", "2", " ", finish(subs)))
        }
        if !b.catalogURL.isEmpty { fields.append(field("856", "4", " ", [sf("u", b.catalogURL)])) }
        if !original.isEmpty {
            var o = [sf("6", "245-01/" + MARCText.scriptCode(original)), sf("a", original)]
            if !b.authorsOriginal.isEmpty { o[o.count - 1].value += " /"; o.append(sf("c", MARCText.trim(b.authorsOriginal))) }
            fields.append(field("880", main.isEmpty ? "0" : "1", "0", finish(o)))
        }
        return MARCRecord(leader: leader, fields: fields)
    }

    // MARK: ISO 2709

    private static func clean(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.map { u -> Unicode.Scalar in
            (u.value == 0x1D || u.value == 0x1E || u.value == 0x1F) ? " " : u
        }))
    }

    private static func fieldBytes(_ f: MARCField) -> [UInt8] {
        var bytes: [UInt8] = []
        if let v = f.value {
            bytes += Array(clean(v).utf8)
        } else {
            bytes += Array((f.ind1 + f.ind2).utf8)
            for s in f.subfields {
                bytes.append(0x1F)
                bytes += Array((s.code + clean(s.value)).utf8)
            }
        }
        bytes.append(0x1E)
        if bytes.count > 9999 {
            // Field lengths have four digits: cut the field without splitting a character.
            var n = min(bytes.count - 1, 9998)
            while n > 0 && (bytes[n] & 0xC0) == 0x80 { n -= 1 }
            bytes = Array(bytes[0..<n]) + [0x1E]
        }
        return bytes
    }

    private static func pad(_ n: Int, _ width: Int) -> String {
        let s = String(n)
        return s.count >= width ? s : String(repeating: "0", count: width - s.count) + s
    }

    /// One record as ISO 2709 bytes (UTF-8), with the leader's lengths and base address filled in.
    static func iso2709(_ rec: MARCRecord) -> Data {
        let bodies = rec.fields.map(fieldBytes)
        var directory = ""
        var pos = 0
        for (f, body) in zip(rec.fields, bodies) {
            directory += f.tag + pad(body.count, 4) + pad(pos, 5)
            pos += body.count
        }
        let base = 24 + directory.utf8.count + 1
        let length = base + pos + 1
        let template = Array(rec.leader)
        let leader = pad(length, 5) + String(template[5..<12]) + pad(base, 5) + String(template[17...])
        var data = Data((leader + directory).utf8)
        data.append(0x1E)
        for body in bodies { data.append(contentsOf: body) }
        data.append(0x1D)
        return data
    }

    static func iso2709(_ records: [MARCRecord]) -> Data {
        var data = Data()
        for r in records { data.append(iso2709(r)) }
        return data
    }

    /// The leader with lengths computed (for MARCXML and the text display).
    static func finalLeader(_ rec: MARCRecord) -> String {
        String(decoding: iso2709(rec).prefix(24), as: UTF8.self)
    }

    // MARK: MARCXML and text

    static func marcXML(_ records: [MARCRecord]) -> String {
        let x = MARCText.xml
        var out = ["<?xml version=\"1.0\" encoding=\"UTF-8\"?>", "<collection xmlns=\"http://www.loc.gov/MARC21/slim\">"]
        for r in records {
            out.append("  <record>")
            out.append("    <leader>\(x(finalLeader(r)))</leader>")
            for f in r.fields {
                if let v = f.value {
                    out.append("    <controlfield tag=\"\(f.tag)\">\(x(v))</controlfield>")
                } else {
                    let subs = f.subfields.map { "<subfield code=\"\(x($0.code))\">\(x($0.value))</subfield>" }.joined()
                    out.append("    <datafield tag=\"\(f.tag)\" ind1=\"\(x(f.ind1))\" ind2=\"\(x(f.ind2))\">" + subs + "</datafield>")
                }
            }
            out.append("  </record>")
        }
        out.append("</collection>")
        out.append("")
        return out.joined(separator: "\n")
    }

    /// Tagged display: "LDR …", "001 …", "245 10 $a … $b …" with "_" for blank indicators.
    static func text(_ rec: MARCRecord) -> String {
        var lines = ["LDR \(finalLeader(rec))"]
        for f in rec.fields {
            if let v = f.value {
                lines.append("\(f.tag) \(v)")
            } else {
                let ind = f.ind1.replacingOccurrences(of: " ", with: "_") + f.ind2.replacingOccurrences(of: " ", with: "_")
                let subs = f.subfields.map { "$\($0.code) \($0.value)" }.joined(separator: " ")
                lines.append("\(f.tag) \(ind) \(subs)")
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: MODS

    private static func nameXML(_ heading: String, role: String, primary: Bool, indent: String) -> String {
        let x = MARCText.xml
        let type = MARCHeading.isPersonal(heading) ? "personal" : "corporate"
        var s = "\(indent)<name type=\"\(type)\"\(primary ? " usage=\"primary\"" : "")><namePart>\(x(heading))</namePart>"
        if !role.isEmpty { s += "<role><roleTerm type=\"text\" authority=\"marcrelator\">\(x(role))</roleTerm></role>" }
        return s + "</name>"
    }

    private static func modsRecord(_ b: BookSnapshot) -> String {
        let x = MARCText.xml
        let i = "    "
        var out = ["  <mods version=\"3.7\">"]
        let rawTitle = MARCText.trim(b.title)
        let title = rawTitle.isEmpty ? "[Untitled]" : rawTitle
        var titleXML = "<title>\(x(title))</title>"
        for article in ["The ", "An ", "A "] where title.hasPrefix(article) && title.count > article.count {
            titleXML = "<nonSort>\(x(article))</nonSort><title>\(x(String(title.dropFirst(article.count))))</title>"
            break
        }
        let sub = b.subtitle.isEmpty ? "" : "<subTitle>\(x(b.subtitle))</subTitle>"
        out.append("\(i)<titleInfo>\(titleXML)\(sub)</titleInfo>")
        if !b.authorHeading.isEmpty { out.append(nameXML(b.authorHeading, role: "", primary: true, indent: i)) }
        for e in AddedEntry.parseAll(b.addedEntries) { out.append(nameXML(e.heading, role: e.relator, primary: false, indent: i)) }
        switch UnpublishedForm(rawValue: b.unpublishedForm) {
        case .manuscript: out.append("\(i)<typeOfResource manuscript=\"yes\">text</typeOfResource>")
        case .papers: out.append("\(i)<typeOfResource collection=\"yes\" manuscript=\"yes\">mixed material</typeOfResource>")
        default: out.append("\(i)<typeOfResource>text</typeOfResource>")
        }
        for g in MARCText.splitList(b.genresText) { out.append("\(i)<genre authority=\"lcgft\">\(x(g))</genre>") }
        var origin: [String] = []
        if !b.publicationPlace.isEmpty { origin.append("<place><placeTerm type=\"text\">\(x(b.publicationPlace))</placeTerm></place>") }
        if !b.publisher.isEmpty { origin.append("<publisher>\(x(b.publisher))</publisher>") }
        if !b.year.isEmpty { origin.append(b.unpublished ? "<dateCreated>\(x(b.year))</dateCreated>" : "<dateIssued>\(x(b.year))</dateIssued>") }
        if !b.edition.isEmpty { origin.append("<edition>\(x(b.edition))</edition>") }
        origin.append("<issuance>monographic</issuance>")
        out.append("\(i)<originInfo\(b.unpublished ? " eventType=\"production\"" : "")>\(origin.joined())</originInfo>")
        let extent = b.physicalDescription.isEmpty ? "" : "<extent>\(x(b.physicalDescription))</extent>"
        let printed = !b.unpublished || b.unpublishedForm == UnpublishedForm.printed.rawValue
        let form = printed ? "<form authority=\"marcform\">print</form>" : ""
        if !form.isEmpty || !extent.isEmpty { out.append("\(i)<physicalDescription>\(form)\(extent)</physicalDescription>") }
        if !b.tableOfContents.isEmpty { out.append("\(i)<tableOfContents>\(x(b.tableOfContents))</tableOfContents>") }
        if !b.authorsText.isEmpty { out.append("\(i)<note type=\"statement of responsibility\">\(x(b.authorsText))</note>") }
        if b.titleDevised && !rawTitle.isEmpty { out.append("\(i)<note>Title devised by cataloger.</note>") }
        for n in MARCText.splitLines(b.catalogNotes) { out.append("\(i)<note>\(x(n))</note>") }
        for s in MARCText.splitList(b.subjectsText) {
            guard let p = MARCHeading.subjectParts(s) else { continue }
            let first: String
            if MARCHeading.isPersonal(p.head) {
                first = "<name type=\"personal\"><namePart>\(x(p.head))</namePart></name>"
            } else if MARCHeading.looksCorporate(p.head) {
                first = "<name type=\"corporate\"><namePart>\(x(p.head))</namePart></name>"
            } else {
                first = "<topic>\(x(p.head))</topic>"
            }
            let rest = p.subdivisions.map { d -> String in
                switch MARCHeading.subdivisionCode(d) {
                case "v": return "<genre>\(x(d))</genre>"
                case "y": return "<temporal>\(x(d))</temporal>"
                default: return "<topic>\(x(d))</topic>"
                }
            }.joined()
            out.append("\(i)<subject authority=\"lcsh\">\(first)\(rest)</subject>")
        }
        if LocalSeries.isLocal(b.lcCallNumber) {
            out.append("\(i)<location><shelfLocator>\(x(LCCallNumber.normalize(b.lcCallNumber)))</shelfLocator></location>")
        } else if !b.lcCallNumber.isEmpty {
            out.append("\(i)<classification authority=\"lcc\">\(x(LCCallNumber.normalize(b.lcCallNumber)))</classification>")
        }
        if !b.isbn.isEmpty { out.append("\(i)<identifier type=\"isbn\">\(x(b.isbn))</identifier>") }
        if !b.lccn.isEmpty { out.append("\(i)<identifier type=\"lccn\">\(x(b.lccn))</identifier>") }
        let oclc = b.oclcNumber.filter { $0.isASCII && $0.isNumber }
        if !oclc.isEmpty { out.append("\(i)<identifier type=\"oclc\">\(oclc)</identifier>") }
        if !b.catalogURL.isEmpty { out.append("\(i)<location><url>\(x(b.catalogURL))</url></location>") }
        let origin2 = b.recordSource.isEmpty ? "" : "<recordOrigin>\(x(b.recordSource))</recordOrigin>"
        let ident = b.uid.isEmpty ? "" : "<recordIdentifier>\(x(b.uid))</recordIdentifier>"
        out.append("\(i)<recordInfo><descriptionStandard>rda</descriptionStandard>\(origin2)\(ident)</recordInfo>")
        out.append("  </mods>")
        return out.joined(separator: "\n")
    }

    static func mods(_ books: [BookSnapshot]) -> String {
        let header = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<modsCollection xmlns=\"http://www.loc.gov/mods/v3\" xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\" "
                + "xsi:schemaLocation=\"http://www.loc.gov/mods/v3 http://www.loc.gov/standards/mods/v3/mods-3-7.xsd\">"
        ]
        return (header + books.map(modsRecord) + ["</modsCollection>", ""]).joined(separator: "\n")
    }

    // MARK: Files

    /// Writes the books in shelf order to a temporary file named shelfback-<date>.<ext>.
    static func write(_ books: [BookSnapshot], format: Format, now: Date = Date()) -> URL? {
        let sorted = books.sorted { LCCallNumber.sortKey($0.lcCallNumber) < LCCallNumber.sortKey($1.lcCallNumber) }
        let data: Data
        switch format {
        case .mrc: data = iso2709(sorted.map { record($0, now: now) })
        case .marcxml: data = Data(marcXML(sorted.map { record($0, now: now) }).utf8)
        case .mods: data = Data(mods(sorted).utf8)
        }
        let date = String(stamp(now).prefix(8))
        let day = "\(date.prefix(4))-\(date.dropFirst(4).prefix(2))-\(date.suffix(2))"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("shelfback-\(day).\(format.fileExtension)")
        do { try data.write(to: url, options: .atomic); return url } catch { return nil }
    }
}

// MARK: - Locally assigned call numbers

/// One possible main subject in the Assign call number sheet, with the number it leads to.
struct CallNumberOption: Identifiable, Sendable {
    let id: Int
    /// The subject heading as on the record.
    let heading: String
    /// Its main heading (before the first " -- ").
    let mainHeading: String
    var number: String = ""
    var basis: String = ""
    /// "14 LC records", "suggested", "no number found".
    var short: String = ""
}

/// Assigns a call number to a book that has no Library of Congress record, the way a cataloger
/// would: find how LC (and the owner's own library) classes books on the same subject, take the
/// commonest class number and first cutter, then add a cutter for this work and its date.
enum CallNumberAssigner {
    static let suggestedBasis = "Suggested from the LC classification schedules; no LC precedent found"

    /// Main heading of a subject: text before the first " -- ".
    static func mainHeading(_ subject: String) -> String {
        MARCText.trim(subject.components(separatedBy: " -- ").first ?? subject)
    }

    /// One option per subject heading (at most five), or the main entry when there are no subjects.
    static func optionHeadings(_ b: BookSnapshot) -> [String] {
        let subjects = b.subjects
        if !subjects.isEmpty { return Array(subjects.prefix(5)) }
        let main = MARCText.trim(b.authorHeading)
        return main.isEmpty ? [] : [main]
    }

    private static func significant(_ s: String) -> Set<String> {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789")
        return Set(MARCText.fold(s).components(separatedBy: allowed.inverted).filter { $0.count >= 4 })
    }

    /// The proposed main subject: the first whose main heading shares a significant word with the title.
    static func proposedIndex(_ headings: [String], title: String, subtitle: String) -> Int {
        let t = significant("\(title) \(subtitle)")
        return headings.firstIndex { !significant(mainHeading($0)).isDisjoint(with: t) } ?? 0
    }

    /// Exhibition catalog: genre "Exhibition catalogs", or a subject subdivided "-- Exhibitions".
    static func isExhibitionCatalog(genresText: String, subjectsText: String) -> Bool {
        if genresText.lowercased().contains("exhibition catalogs") { return true }
        return MARCText.splitList(subjectsText).contains { s in
            s.components(separatedBy: " -- ").dropFirst().contains { MARCText.trim($0).lowercased() == "exhibitions" }
        }
    }

    /// Surname of a main entry: the heading before the first comma.
    static func mainEntrySurname(_ heading: String) -> String {
        MARCText.trim(heading.components(separatedBy: ",").first ?? heading)
    }

    /// Class key + second cutter + year. `formCutter` comes from exhibition-catalog precedent, if any.
    static func assemble(_ book: BookSnapshot, key: String, mainHeading: String, formCutter: String = "") -> String {
        guard !key.isEmpty else { return "" }
        let main = MARCText.trim(book.authorHeading)
        let useMain = !main.isEmpty && MARCText.fold(main) != MARCText.fold(mainHeading)
        let workCutter = useMain ? Cutter.of(mainEntrySurname(main)) : Cutter.forTitle(book.title)
        var k = key
        var second = ""
        if !formCutter.isEmpty { second = formCutter }
        else if LCCallNumber.keyHasCutter(key) { second = workCutter }
        else if !workCutter.isEmpty { k = "\(key).\(workCutter)" }
        return LCCallNumber.normalize([k, second, MARCText.yearOf(book.year)].filter { !$0.isEmpty }.joined(separator: " "))
    }

    /// Appends a workmark to the year ("1992a", "1992b", …) until no other book has the same number.
    static func withWorkmark(_ call: String, uid: String, library: [BookSnapshot]) -> String {
        let taken = Set(library.filter { $0.uid != uid && !$0.lcCallNumber.isEmpty }.map { LCCallNumber.normalize($0.lcCallNumber) })
        let base = LCCallNumber.normalize(call)
        guard !base.isEmpty, taken.contains(base) else { return base }
        for letter in "abcdefghijklmnopqrstuvwxyz" {
            let next = base + String(letter)
            if !taken.contains(next) { return next }
        }
        return base
    }

    /// The books immediately before and after `call` in shelf order (excluding `uid`).
    static func neighbors(_ call: String, uid: String, library: [BookSnapshot]) -> (before: BookSnapshot?, after: BookSnapshot?) {
        let key = LCCallNumber.sortKey(call)
        let list = library.filter { $0.uid != uid && !$0.lcCallNumber.isEmpty }
            .map { (LCCallNumber.sortKey($0.lcCallNumber), $0) }
            .sorted { $0.0 < $1.0 }
        var before: BookSnapshot?
        var after: BookSnapshot?
        for (k, b) in list {
            if k <= key { before = b } else { after = b; break }
        }
        return (before, after)
    }

    /// "Between Rogers: Inside out NA997.R64 A4 1990 and …"
    static func neighborText(_ call: String, uid: String, library: [BookSnapshot]) -> String {
        let n = neighbors(call, uid: uid, library: library)
        let a = n.before.map { "\($0.shortTitle) \($0.lcCallNumber)" } ?? "the start of your catalog"
        let b = n.after.map { "\($0.shortTitle) \($0.lcCallNumber)" } ?? "the end of your catalog"
        return "Between \(a) and \(b)"
    }

    // MARK: Precedent

    struct PrecedentCall: Sendable {
        let call: String
        let local: Bool
        let exhibition: Bool
    }

    struct Precedent: Sendable {
        let key: String
        /// Call numbers with the winning key, and all call numbers examined.
        let count: Int
        let total: Int
        let formCutter: String
        let basis: String
        let short: String
    }

    /// The owner's books (not this one) under the same main heading whose call number isn't local.
    static func localPrecedent(main: String, library: [BookSnapshot], uid: String) -> [PrecedentCall] {
        let m = MARCText.fold(main)
        return library.filter { b in
            b.uid != uid && !b.callNumberLocal && !b.lcCallNumber.isEmpty &&
                b.subjects.contains { MARCText.fold(mainHeading($0)) == m }
        }.map {
            PrecedentCall(call: LCCallNumber.normalize($0.lcCallNumber), local: true,
                          exhibition: isExhibitionCatalog(genresText: $0.genresText, subjectsText: $0.subjectsText))
        }
    }

    /// Most frequent value; ties: one in the owner's library, then the shorter, then alphabetical.
    private static func winner(_ values: [(value: String, local: Bool)]) -> (value: String, count: Int)? {
        var counts: [String: Int] = [:]
        var inLibrary = Set<String>()
        for v in values where !v.value.isEmpty {
            counts[v.value, default: 0] += 1
            if v.local { inLibrary.insert(v.value) }
        }
        let ranked = counts.keys.sorted { a, b in
            let ca = counts[a] ?? 0, cb = counts[b] ?? 0
            if ca != cb { return ca > cb }
            let la = inLibrary.contains(a), lb = inLibrary.contains(b)
            if la != lb { return la }
            if a.count != b.count { return a.count < b.count }
            return a < b
        }
        guard let top = ranked.first else { return nil }
        return (top, counts[top] ?? 0)
    }

    /// The class key the precedent supports. A full key (class + first cutter, e.g. a subject cutter
    /// like "NA1123.P47") wins when at least two call numbers and 40% of all examined share it, or
    /// with any support when the heading is a name (`nameShaped`); otherwise the commonest class
    /// number alone (e.g. "NA680"), so another author's cutter is never borrowed. For an exhibition
    /// catalog, also the commonest form cutter (e.g. "A4") among exhibition catalogs under that key.
    static func tally(_ calls: [PrecedentCall], main: String, exhibition: Bool, nameShaped: Bool = false) -> Precedent? {
        let keyed = calls.compactMap { c -> (call: PrecedentCall, key: String, number: String)? in
            guard let p = LCCallNumber.classParts(c.call) else { return nil }
            return (c, p.number + p.cutter, p.number)
        }
        guard !keyed.isEmpty else { return nil }
        let total = keyed.count

        var key: String
        var count: Int
        var useFullKey = true
        guard let full = winner(keyed.map { (value: $0.key, local: $0.call.local) }) else { return nil }
        key = full.value
        count = full.count
        if !nameShaped && !(full.count >= 2 && Double(full.count) >= 0.4 * Double(total)) {
            guard let cls = winner(keyed.map { (value: $0.number, local: $0.call.local) }) else { return nil }
            key = cls.value
            count = cls.count
            useFullKey = false
        }
        var formCutter = ""
        if exhibition {
            var forms: [String: Int] = [:]
            for k in keyed where (useFullKey ? k.key : k.number) == key && k.call.exhibition {
                let second = LCCallNumber.secondCutter(k.call.call)
                if !second.isEmpty { forms[second, default: 0] += 1 }
            }
            formCutter = forms.keys.sorted { a, b in
                let ca = forms[a] ?? 0, cb = forms[b] ?? 0
                return ca != cb ? ca > cb : a < b
            }.first ?? ""
        }

        let lc = keyed.filter { !$0.call.local }.count
        let local = total - lc
        let basis: String
        let short: String
        if lc > 0 {
            basis = "Based on \(lc) LC record\(lc == 1 ? "" : "s") for \(main)" + (local > 0 ? " and \(local) in your library" : "")
            short = "\(lc) LC record\(lc == 1 ? "" : "s")"
        } else {
            basis = "Based on \(local) book\(local == 1 ? "" : "s") in your library with \(main)"
            short = "\(local) in your library"
        }
        return Precedent(key: key, count: count, total: total, formCutter: formCutter, basis: basis, short: short)
    }

    /// Works out a proposed number for every option: LC subject precedent for each (concurrently),
    /// then the class number in each remaining heading's LC authority record, and one Claude call
    /// only for the options still without one.
    static func run(book: BookSnapshot, library: [BookSnapshot]) async -> [CallNumberOption] {
        let headings = optionHeadings(book)
        guard !headings.isEmpty else { return [] }
        let exhibition = isExhibitionCatalog(genresText: book.genresText, subjectsText: book.subjectsText)

        var precedents: [Int: Precedent] = [:]
        await withTaskGroup(of: (Int, Precedent?).self) { group in
            for (i, heading) in headings.enumerated() {
                let main = mainHeading(heading)
                let local = localPrecedent(main: main, library: library, uid: book.uid)
                // Names (and the main-entry fallback) take their subject cutter from a single precedent.
                let nameShaped = book.subjects.isEmpty || MARCHeading.isPersonal(main) || MARCHeading.looksCorporate(main)
                group.addTask {
                    let lc = await CatalogService().lcSubjectPrecedent(main)
                    let calls = lc.map {
                        CallNumberAssigner.PrecedentCall(
                            call: LCCallNumber.normalize($0.lcCallNumber), local: false,
                            exhibition: CallNumberAssigner.isExhibitionCatalog(genresText: $0.genres.joined(separator: " | "),
                                                                               subjectsText: $0.subjects.joined(separator: " | ")))
                    } + local
                    return (i, CallNumberAssigner.tally(calls, main: main, exhibition: exhibition, nameShaped: nameShaped))
                }
            }
            for await (i, p) in group {
                if let p { precedents[i] = p }
            }
        }

        // No precedent: the class number LC records in the heading's authority record (MARC 053).
        var authority: [Int: LCAuthority.ClassNumber] = [:]
        await withTaskGroup(of: (Int, LCAuthority.ClassNumber?).self) { group in
            for i in headings.indices where precedents[i] == nil {
                let heading = headings[i]
                group.addTask { (i, await LCAuthority.classNumber(for: heading)) }
            }
            for await (i, found) in group { if let found { authority[i] = found } }
        }

        // Still nothing: ask Claude for class numbers from the schedules, all at once.
        let missing = headings.indices.filter { precedents[$0] == nil && authority[$0] == nil }
        var suggested: [Int: String] = [:]
        if !missing.isEmpty {
            let wanted = missing.map { headings[$0] }
            let found = (try? await ClassNumberService().suggest(subjects: wanted, title: book.title, year: book.year,
                                                                 authorHeading: book.authorHeading,
                                                                 genres: MARCText.splitList(book.genresText))) ?? []
            for (n, i) in missing.enumerated() {
                let want = MARCText.fold(wanted[n])
                let hit = found.first { MARCText.fold($0.subject) == want } ?? (found.count == missing.count ? found[n] : nil)
                if let hit {
                    let key = LCCallNumber.classKey(hit.classNumber)
                    if !key.isEmpty { suggested[i] = key }
                }
            }
        }

        var options: [CallNumberOption] = []
        for (i, heading) in headings.enumerated() {
            let main = mainHeading(heading)
            var o = CallNumberOption(id: i, heading: heading, mainHeading: main)
            if let p = precedents[i] {
                o.number = withWorkmark(assemble(book, key: p.key, mainHeading: main, formCutter: p.formCutter), uid: book.uid, library: library)
                o.basis = p.basis
                o.short = p.short
            } else if let a = authority[i], !LCCallNumber.classKey(a.number).isEmpty {
                o.number = withWorkmark(assemble(book, key: LCCallNumber.classKey(a.number), mainHeading: main), uid: book.uid, library: library)
                o.basis = a.isRange
                    ? "The Library of Congress authority record for \(main) gives the class span beginning \(a.number); the number uses its start."
                    : "Class number from the Library of Congress authority record for \(main)."
                o.short = "LC authority"
            } else if let key = suggested[i] {
                o.number = withWorkmark(assemble(book, key: key, mainHeading: main), uid: book.uid, library: library)
                o.basis = suggestedBasis
                o.short = "suggested"
            } else {
                o.short = "no number found"
            }
            options.append(o)
        }
        return options
    }
}
