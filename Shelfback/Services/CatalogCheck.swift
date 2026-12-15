import Foundation

/// Finds books whose catalog record doesn't match what was read from their spine (for example a
/// record for a different book picked up through a misleading LC control number) and repairs them.
@MainActor
enum CatalogCheck {
    /// Why a book looks mismatched, or nil if its record agrees with its spine. Books the owner has
    /// confirmed or identified, or accepted as having no LC record, are trusted and never flagged.
    static func problem(_ b: Book) -> String? {
        guard !b.verified, !b.noLCRecord, !b.unpublished, !b.title.isEmpty, b.catalogStatus != .pending else { return nil }
        let record = b.title + " " + b.subtitle
        if !b.spineTitle.isEmpty {
            let titleOK = TextMatch.score(b.spineTitle, record) >= 0.5 || TextMatch.score(b.title, b.spineTitle) >= 0.5
            if !titleOK { return "Spine reads “\(b.spineTitle)”" }
            let wanted = b.spineAuthors.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            var rec = CatalogRecord(); rec.authors = b.authorsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            rec.authorHeading = b.authorHeading
            if MatchCheck.authorsMatch(wanted, rec) == false { return "Spine names \(b.spineAuthors)" }
            return nil
        }
        let spine = b.spineText.trimmingCharacters(in: .whitespaces)
        guard !spine.isEmpty else { return nil }
        return MatchCheck.coverage(of: b.title, in: spine) < 0.5 ? "Spine reads “\(spine)”" : nil
    }

    static func suspects(_ books: [Book]) -> [Book] { books.filter { problem($0) != nil } }

    enum Outcome {
        case fixed(was: String, now: String)
        case unidentified(was: String)
    }

    /// Looks the book up again from its spine (with the verified, LC-last lookup) and replaces the
    /// record. If no matching record is found, the wrong record is removed and the book is left
    /// with its spine title for you to identify.
    static func repair(_ b: Book) async -> Outcome {
        let was = b.title
        let clues: BookClues
        if !b.spineTitle.isEmpty {
            clues = BookClues(title: b.spineTitle,
                              authors: b.spineAuthors.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
                              designNotes: b.graphicNotes)
        } else {
            clues = BookClues(title: "", authors: [], spineText: b.spineText, designNotes: b.graphicNotes)
        }
        let record = await CatalogService().lookup(clues, deep: AppSettings.deepCatalogSearch)
        clearCatalogFields(b)
        if let record {
            apply(record, to: b)
            if b.authorsText.isEmpty { b.authorsText = clues.authors.joined(separator: ", ") }
            return .fixed(was: was, now: b.title)
        }
        b.title = b.spineTitle
        b.authorsText = b.spineAuthors
        b.catalogStatus = b.title.isEmpty ? .pending : .notFound
        return .unidentified(was: was)
    }
}
