import SwiftUI
import SwiftData

struct BookDetailView: View {
    @Bindable var book: Book
    @Environment(Router.self) private var router
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false
    @State private var identifying = false
    @State private var lookingUp: String?
    @State private var confirmDelete = false
    @State private var accepting = false
    @State private var markingUnpublished = false
    /// A Library of Congress record found for a book whose call number was assigned locally.
    @State private var pendingLC: CatalogRecord?
    @State private var otherCopies: [Book] = []
    @State private var confirmTakeOff = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header

                if let problem = CatalogCheck.problem(book) {
                    mismatchPrompt(problem)
                } else if !book.unpublished && (book.isUnidentified || (book.catalogStatus == .notFound && !book.noLCRecord && !book.callNumberLocal)) {
                    identifyPrompt
                }

                if book.isOffShelf {
                    notOnShelfNote
                } else {
                    HStack(spacing: 10) {
                        Button { router.find(book) } label: { Label("Show on shelf", systemImage: "scope") }
                            .buttonStyle(SignalButtonStyle())
                        if let shelf = book.shelf {
                            Button { router.reviewShelf = shelf } label: { Label("Review shelf", systemImage: "checkmark.circle") }
                                .buttonStyle(SignalButtonStyle(filled: false))
                        }
                    }
                }

                if !otherCopies.isEmpty { copiesSection }

                if let photo = book.photo, let ui = UIImage(data: photo.imageData) {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionLabel(text: "As photographed")
                        SpineCrop(image: ui, box: book.box)
                    }
                }

                CatalogCard(book: book)

                if canAccept {
                    VStack(alignment: .leading, spacing: 6) {
                        Button { accepting = true } label: {
                            Label("Accept — no LC record exists", systemImage: "checkmark.circle")
                        }
                        .buttonStyle(SignalButtonStyle(filled: false))
                        Text("Confirms this record as it is and gives the book a call number assigned locally.")
                            .font(.caption).foregroundStyle(Theme.inkMuted)
                    }
                }

                if canMarkUnpublished {
                    VStack(alignment: .leading, spacing: 6) {
                        Button { markingUnpublished = true } label: {
                            Label("Not published — one of a kind", systemImage: "doc.text")
                        }
                        .buttonStyle(SignalButtonStyle(filled: false))
                        Text("For a binder, typescript or anything else that was never published. It is cataloged from the item and never looked up.")
                            .font(.caption).foregroundStyle(Theme.inkMuted)
                    }
                }

                if !book.spineText.isEmpty || !book.graphicNotes.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionLabel(text: "Read from the spine")
                        if !book.spineText.isEmpty { Text("“\(book.spineText)”").font(.callout.italic()) }
                        if !book.graphicNotes.isEmpty { Text(book.graphicNotes).font(.callout).foregroundStyle(Theme.inkMuted) }
                        Text("Identification confidence \(Int(book.confidence * 100))%")
                            .font(Theme.mono(11)).foregroundStyle(Theme.inkMuted)
                    }
                }

                VStack(spacing: 10) {
                    if !book.unpublished {
                        HStack(spacing: 10) {
                            Button { Task { await relookup(deep: false) } } label: {
                                Label(lookingUp == "fast" ? "Searching…" : "Look up again", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(SignalButtonStyle(filled: false))
                            Button { Task { await relookup(deep: true) } } label: {
                                Label(lookingUp == "deep" ? "Researching…" : "Research online", systemImage: "globe")
                            }
                            .buttonStyle(SignalButtonStyle(filled: false))
                        }
                        .disabled(lookingUp != nil || book.title.isEmpty)
                        .confirmationDialog("The Library of Congress now has a record: \(pendingLC?.lcCallNumber ?? ""). Replace your locally assigned number?",
                                            isPresented: Binding(get: { pendingLC != nil }, set: { if !$0 { pendingLC = nil } }),
                                            titleVisibility: .visible) {
                            Button("Replace") {
                                if let r = pendingLC { apply(r, to: book) }
                                pendingLC = nil
                                try? context.save()
                            }
                            Button("Keep my number") {
                                if let r = pendingLC { apply(r, to: book, keepingCallNumber: true) }
                                pendingLC = nil
                                try? context.save()
                            }
                        }
                        if lookingUp == "deep" {
                            Text("Claude is searching library catalogs and publisher records. This can take a minute.")
                                .font(.caption).foregroundStyle(Theme.inkMuted)
                        }
                    }
                    if !book.isOffShelf {
                        Button { confirmTakeOff = true } label: {
                            Label("Move to Not on shelf", systemImage: "tray.and.arrow.down")
                        }
                        .buttonStyle(SignalButtonStyle(filled: false))
                    }
                    Button(role: .destructive) { confirmDelete = true } label: {
                        Label("Delete from catalog", systemImage: "trash")
                    }
                    .buttonStyle(SignalButtonStyle(filled: false))
                }
            }
            .padding()
        }
        .background(Theme.ground)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("Edit") { editing = true } }
        .sheet(isPresented: $editing) { BookEditor(book: book) }
        .sheet(isPresented: $accepting) { AssignCallNumberView(book: book, acceptMode: true) }
        .sheet(isPresented: $markingUnpublished) { UnpublishedItemView(book: book) }
        .sheet(isPresented: $identifying) {
            IdentifyBookView(initialTitle: book.title, initialAuthors: book.authorsText,
                             spineText: book.spineText, designNotes: book.graphicNotes) { record, clues in
                applyIdentification(record, clues, to: book)
                try? context.save()
            }
        }
        .onAppear { findCopies() }
        .confirmationDialog("Move this book to Not on shelf?", isPresented: $confirmTakeOff, titleVisibility: .visible) {
            Button("Move to Not on shelf") {
                if router.highlighted == book { router.highlighted = nil }
                let shelf = book.shelf
                book.takeOffShelf()
                try? context.save()
                shelf?.renumberBooks()
                try? context.save()
            }
        } message: {
            Text("For a book that's lent out or misplaced. It keeps its record, and scanning the shelf where it turns up puts it back.")
        }
        .confirmationDialog("Delete this book from the catalog?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                deleteBook(book, context: context, router: router)
                dismiss()
            }
        } message: {
            Text("The rest of the shelf is renumbered so addresses stay continuous.")
        }
    }

    private var notOnShelfNote: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Not on shelf", systemImage: "tray.full").font(.headline)
            Text(book.lastAddress.isEmpty
                 ? "This book isn't on any shelf. Scan the shelf where it stands and it will be matched to this record."
                 : "A scan of \(book.lastAddress) didn't find this book\(book.offShelfSince.map { " on " + $0.formatted(date: .abbreviated, time: .omitted) } ?? ""). Scan the shelf where it now stands and it will be matched to this record, without cataloging it again.")
                .font(.footnote).foregroundStyle(Theme.inkMuted)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
    }

    private var copiesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: "Other copies")
            ForEach(otherCopies) { c in
                HStack(spacing: 10) {
                    AddressBadge(address: c.address)
                    Text(c.isOffShelf ? (c.lastAddress.isEmpty ? "" : "last at \(c.lastAddress)") : c.addressDescription)
                        .font(.caption).foregroundStyle(Theme.inkMuted).lineLimit(2)
                    Spacer()
                    if !c.isOffShelf {
                        Button { router.find(c) } label: { Image(systemName: "scope") }
                            .accessibilityLabel("Show the copy at \(c.address)")
                    }
                }
            }
        }
    }

    private func findCopies() {
        let all = (try? context.fetch(FetchDescriptor<Book>())) ?? []
        otherCopies = CopyKey.others(of: book, in: all)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 18) {
            SpineSwatch(colorHex: book.colorHex, accentHex: book.accentColorHex,
                        title: book.shortTitle, author: book.authorSurname, width: 44, height: 190)
            VStack(alignment: .leading, spacing: 8) {
                Text(book.title.isEmpty ? "Unidentified spine" : book.title)
                    .font(Theme.display(30))
                    .fixedSize(horizontal: false, vertical: true)
                if !book.titleOriginal.isEmpty {
                    Text(book.titleOriginal).font(.title2.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !book.subtitle.isEmpty {
                    Text(book.subtitle).font(.callout).foregroundStyle(Theme.inkMuted)
                }
                if !book.authorsText.isEmpty {
                    Text(book.authorsText).font(.title3.weight(.medium)).foregroundStyle(Theme.inkMuted)
                }
                if !book.authorsOriginal.isEmpty {
                    Text(book.authorsOriginal).font(.callout).foregroundStyle(Theme.inkMuted)
                }
                if !book.language.isEmpty {
                    Text(book.language).font(Theme.mono(11)).foregroundStyle(Theme.inkMuted)
                }
                if book.verified {
                    Label("Confirmed", systemImage: "checkmark.seal.fill").font(.caption.bold()).foregroundStyle(.green)
                }
                Spacer(minLength: 6)
                AddressBadge(address: book.address, large: true)
                Text(book.addressDescription).font(.footnote).foregroundStyle(Theme.inkMuted)
            }
        }
    }

    /// "Accept — no LC record exists" is offered for an identified book without an LC call number.
    private var canAccept: Bool {
        !book.title.isEmpty && book.catalogStatus != .pending
            && (book.lcCallNumber.isEmpty || book.callNumberSource != "Library of Congress")
            && !book.noLCRecord && !book.callNumberLocal && !book.unpublished
    }

    /// "Not published — one of a kind" is offered while nothing has been found for the item, or after
    /// accepting that LC has no record, but not for a book with a catalog record of its own.
    private var canMarkUnpublished: Bool {
        !book.unpublished && book.callNumberSource != "Library of Congress"
            && (book.isUnidentified || book.catalogStatus == .notFound || book.noLCRecord)
    }

    private var identifyPrompt: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(book.title.isEmpty ? "This spine wasn't identified" : "No catalog record found",
                  systemImage: "questionmark.circle.fill")
                .font(.headline).foregroundStyle(.yellow)
            Text("Photograph the cover, title page or copyright page, or type the title and author. If it was never published, choose Not published below.")
                .font(.callout).foregroundStyle(Theme.inkMuted)
            Button { identifying = true } label: { Label("Identify this book", systemImage: "camera.viewfinder") }
                .buttonStyle(SignalButtonStyle())
        }
        .padding(14)
        .background(Color.yellow.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
    }

    private func mismatchPrompt(_ problem: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("This record may be for a different book", systemImage: "exclamationmark.triangle.fill")
                .font(.headline).foregroundStyle(.yellow)
            Text("\(problem), but the record is for “\(book.title)”.").font(.callout).foregroundStyle(Theme.inkMuted)
            HStack(spacing: 10) {
                Button {
                    Task {
                        lookingUp = "fix"
                        _ = await CatalogCheck.repair(book)
                        try? context.save()
                        lookingUp = nil
                    }
                } label: { Label(lookingUp == "fix" ? "Looking up…" : "Look up from spine", systemImage: "wand.and.stars") }
                .buttonStyle(SignalButtonStyle())
                .disabled(lookingUp != nil)
                Button { identifying = true } label: { Text("Identify") }
                    .buttonStyle(SignalButtonStyle(filled: false))
            }
            Button("The record is correct") { book.verified = true; try? context.save() }
                .font(.footnote)
        }
        .padding(14)
        .background(Color.yellow.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
    }

    private func relookup(deep: Bool) async {
        lookingUp = deep ? "deep" : "fast"
        defer { lookingUp = nil }
        let clues = BookClues(title: book.title,
                              authors: book.authorsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) },
                              publisher: book.publisher, spineText: book.spineText,
                              designNotes: book.graphicNotes, isbn: book.isbn)
        if let record = await CatalogService().lookup(clues, deep: deep) {
            if book.callNumberLocal {
                let fromLC = record.hasAuthoritativeCallNumber && record.callNumberSource == "Library of Congress"
                if fromLC && LCCallNumber.normalize(record.lcCallNumber) != book.lcCallNumber {
                    // Ask before replacing a number the owner assigned.
                    apply(record, to: book, keepingCallNumber: true)
                    pendingLC = record
                } else {
                    apply(record, to: book, keepingCallNumber: !fromLC)
                }
            } else {
                apply(record, to: book)
            }
        } else if book.lcCallNumber.isEmpty {
            book.catalogStatus = .notFound
        }
        try? context.save()
    }
}

/// The record laid out like a Library of Congress catalog card: call number at left, main
/// entry, title and statement of responsibility, edition, imprint, standard numbers, then
/// numbered subject headings, each of which opens every book in the collection under it.
private struct CatalogCard: View {
    let book: Book
    @State private var showingMARC = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                SectionLabel(text: "Catalog record")
                Spacer()
                StatusDot(status: book.catalogStatus, unpublished: book.unpublished)
            }
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 0) {
                    if book.lcCallNumber.isEmpty {
                        Text("—").font(Theme.mono(20, weight: .bold)).foregroundStyle(Theme.inkMuted)
                    } else {
                        ForEach(LCCallNumber.labelLines(book.lcCallNumber), id: \.self) { line in
                            Text(line).font(Theme.mono(18, weight: .bold)).foregroundStyle(Theme.signal)
                        }
                        if let label = callNumberLabel {
                            Text(label).font(Theme.mono(9, weight: .bold)).foregroundStyle(Theme.inkMuted)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 4)
                        }
                    }
                }
                .frame(minWidth: 70, alignment: .leading)

                VStack(alignment: .leading, spacing: 6) {
                    if !book.authorHeading.isEmpty { Text(book.authorHeading).font(.callout.weight(.semibold)) }
                    Text(titleStatement).font(.callout).fixedSize(horizontal: false, vertical: true)
                    if !imprint.isEmpty { Text(imprint).font(.callout) }
                }
                .textSelection(.enabled)
            }
            if book.callNumberLocal {
                if !book.callNumberBasis.isEmpty {
                    Text(book.callNumberBasis).font(.caption).foregroundStyle(Theme.inkMuted)
                }
            } else if !book.callNumberSource.isEmpty && book.callNumberSource != "Library of Congress" {
                Text("Call number: \(book.callNumberSource)")
                    .font(.caption).foregroundStyle(book.callNumberSource.contains("Proposed") ? .yellow : Theme.inkMuted)
            }
            Divider().overlay(Theme.line)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
                row("ISBN", book.isbn)
                row("LCCN", book.lccn)
                row("OCLC", book.oclcNumber)
                row("Item", book.unpublished ? "\(book.unpublishedForm.label), not published" : "")
                row("Source", book.recordSource)
                row("Found via", book.catalogSource)
                row("Description", book.physicalDescription)
                row("Notes", ((book.titleDevised ? ["Title devised by cataloger."] : []) + book.catalogNoteLines).joined(separator: "\n"))
                row("Contents", book.tableOfContents)
                row("Other names", otherNames)
            }
            if let url = URL(string: book.catalogURL), !book.catalogURL.isEmpty {
                Link(destination: url) { Label("View source record", systemImage: "arrow.up.right.square").font(.caption) }
            }
            if !book.subjects.isEmpty {
                SectionLabel(text: "Subjects")
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(book.subjects.enumerated()), id: \.offset) { i, s in
                        NavigationLink {
                            SubjectBooksView(heading: s)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("\(i + 1).").font(Theme.mono(12)).foregroundStyle(Theme.inkMuted)
                                Text(s).font(.callout).foregroundStyle(Theme.signal).multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Theme.inkMuted)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if !book.genres.isEmpty {
                SectionLabel(text: "Genre")
                FlowLayout(spacing: 6) {
                    ForEach(book.genres, id: \.self) { g in
                        NavigationLink {
                            SubjectBooksView(heading: g, genre: true)
                        } label: {
                            Text(g).font(.caption).foregroundStyle(Theme.signal)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(Theme.signalSoft, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Button { showingMARC = true } label: {
                Label("MARC view", systemImage: "curlybraces").font(.caption)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.inkMuted)
        }
        .padding(16)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.line))
        .sheet(isPresented: $showingMARC) { MARCRecordView(book: book) }
    }

    /// "LC" or "Assigned locally", under the call number.
    private var callNumberLabel: String? {
        if LocalSeries.isLocal(book.lcCallNumber) { return "Local series" }
        if book.callNumberLocal { return "Assigned locally" }
        return book.callNumberSource == "Library of Congress" ? "LC" : nil
    }

    /// Added entries as "Heading, relator", one per line.
    private var otherNames: String {
        book.addedEntryLines.map { $0.relator.isEmpty ? $0.heading : "\($0.heading), \($0.relator)" }.joined(separator: "\n")
    }

    /// "Title : subtitle / Authors." in ISBD order.
    private var titleStatement: String {
        var t = book.title.isEmpty ? "[Untitled]" : book.title
        if !book.subtitle.isEmpty { t += " : \(book.subtitle)" }
        if !book.authorsText.isEmpty { t += " / \(book.authorsText)" }
        return t + "."
    }

    /// "1st ed. — New York : Random House, 1961."
    private var imprint: String {
        var parts: [String] = []
        if !book.edition.isEmpty { parts.append(book.edition) }
        // ISBD: "Place : Publisher, Year", leaving out the punctuation of a missing element.
        var pub = [book.publicationPlace, book.publisher].filter { !$0.isEmpty }.joined(separator: " : ")
        if !book.year.isEmpty { pub += pub.isEmpty ? book.year : ", \(book.year)" }
        if !pub.isEmpty { parts.append(pub + ".") }
        return parts.joined(separator: " — ")
    }

    @ViewBuilder private func row(_ label: String, _ value: String) -> some View {
        if !value.isEmpty {
            GridRow {
                Text(label.uppercased()).font(Theme.mono(10, weight: .bold)).foregroundStyle(Theme.inkMuted)
                Text(value).font(.callout).textSelection(.enabled)
            }
        }
    }
}

/// Shows the spine cut out of the original shelf photo, rotated to read horizontally.
private struct SpineCrop: View {
    let image: UIImage
    let box: CGRect

    var body: some View {
        if let cg = image.cgImage,
           let crop = ImageUtils.crop(cg, normalized: box.insetBy(dx: -box.width * 0.15, dy: -0.01)) {
            // Orientation .left rotates the vertical spine so its lettering reads left to right.
            Image(uiImage: UIImage(cgImage: crop, scale: 1, orientation: .left))
                .resizable()
                .scaledToFit()
                .frame(height: 70)
                .frame(maxWidth: .infinity)
                .clipped()
                .padding(.vertical, 6)
                .background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

struct BookEditor: View {
    @Bindable var book: Book
    @Environment(\.dismiss) private var dismiss
    @State private var assigning = false
    @State private var moreDetail = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Book") {
                    TextField("Title", text: $book.title)
                    TextField("Subtitle", text: $book.subtitle)
                    TextField("Authors (display form)", text: $book.authorsText)
                    TextField("Main entry, e.g. Jacobs, Jane, 1916-2006", text: $book.authorHeading)
                }
                Section {
                    TextField("Title in its own script", text: $book.titleOriginal)
                    TextField("Authors in their own script", text: $book.authorsOriginal)
                    TextField("Language, e.g. Chinese", text: $book.language)
                } header: {
                    Text("Original script")
                } footer: {
                    Text("For a book in a non-Latin script, the title and authors above are romanized as library catalogs file them (Hanyu Pinyin for Chinese); these keep them as printed.")
                }
                Section {
                    Toggle("Not published — one of a kind", isOn: $book.unpublished)
                    if book.unpublished {
                        Picker("Kind", selection: $book.unpublishedForm) {
                            ForEach(UnpublishedForm.allCases) { Text($0.label).tag($0) }
                        }
                        Toggle("Title devised, not on the item", isOn: $book.titleDevised)
                    }
                } header: {
                    Text("Publication")
                } footer: {
                    Text(book.unpublished
                         ? "Cataloged from the item and never looked up. The record gives where and when it was made, not a publisher."
                         : "Turn on for a binder, typescript or anything else that was never published.")
                }
                if book.unpublished {
                    Section("Made") {
                        TextField("Place made", text: $book.publicationPlace)
                        TextField("Producer, if any", text: $book.publisher)
                        TextField("Date made, e.g. 2019 or 2015-2019", text: $book.year)
                        TextField("Description, e.g. 1 binder (120 leaves) ; 30 cm", text: $book.physicalDescription)
                    }
                } else {
                    Section("Edition and imprint") {
                        TextField("Edition, e.g. 1st ed.", text: $book.edition)
                        TextField("Place of publication", text: $book.publicationPlace)
                        TextField("Publisher", text: $book.publisher)
                        TextField("Year", text: $book.year)
                        TextField("Description, e.g. 24 pages : illustrations ; 38 cm", text: $book.physicalDescription)
                    }
                }
                Section("Catalog") {
                    TextField("LC call number", text: $book.lcCallNumber).font(Theme.mono(15))
                        .textInputAutocapitalization(.characters)
                    Toggle("Assigned locally", isOn: $book.callNumberLocal)
                    Button("Assign call number") { assigning = true }
                    TextField("ISBN", text: $book.isbn)
                    TextField("LCCN", text: $book.lccn)
                    TextField("Subjects (separate with |, subdivisions with --)", text: $book.subjectsText, axis: .vertical)
                    TextField("Genre (separate with |)", text: $book.genresText, axis: .vertical)
                }
                Section {
                    DisclosureGroup("More cataloging detail", isExpanded: $moreDetail) {
                        TextField("Other names and roles, one per line: Heading — role", text: $book.addedEntries, axis: .vertical)
                            .lineLimit(2...8)
                        TextField("Catalog notes, one per line", text: $book.catalogNotes, axis: .vertical)
                            .lineLimit(2...8)
                        TextField("Contents", text: $book.tableOfContents, axis: .vertical)
                            .lineLimit(2...8)
                        TextField("Record source, e.g. Avery Library (Columbia)", text: $book.recordSource)
                        TextField("OCLC number", text: $book.oclcNumber)
                            .keyboardType(.numberPad)
                    }
                }
                Section("Your notes") {
                    TextField("Condition, provenance, loans…", text: $book.notes, axis: .vertical)
                }
            }
            .navigationTitle("Edit book")
            .sheet(isPresented: $assigning) { AssignCallNumberView(book: book) }
            .toolbar {
                Button("Done") {
                    // Keep hand-entered data in the same LC form as everything else.
                    let original = book.lcCallNumber
                    book.lcCallNumber = LCCallNumber.normalize(book.lcCallNumber)
                    book.lcClass = LCCallNumber.classLetters(book.lcCallNumber)
                    book.subjectsText = LCSH.normalize(book.subjectsText.split(separator: "|").map(String.init))
                        .joined(separator: " | ")
                    book.genresText = MARCText.splitList(book.genresText)
                        .map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
                        .joined(separator: " | ")
                    book.addedEntries = AddedEntry.normalize(book.addedEntries)
                    book.catalogNotes = MARCText.splitLines(book.catalogNotes).joined(separator: "\n")
                    book.tableOfContents = MARCText.trim(book.tableOfContents)
                    book.physicalDescription = MARCText.trim(book.physicalDescription)
                    book.recordSource = MARCText.trim(book.recordSource)
                    book.oclcNumber = book.oclcNumber.filter { $0.isASCII && $0.isNumber }
                    if book.callNumberLocal && !book.lcCallNumber.isEmpty {
                        book.callNumberSource = "Assigned locally"
                    } else if !book.callNumberLocal && book.callNumberSource == "Assigned locally" {
                        book.callNumberSource = "Entered by hand"
                        book.callNumberBasis = ""
                    }
                    if !original.isEmpty && book.callNumberSource.isEmpty { book.callNumberSource = "Entered by hand" }
                    if !book.lcCallNumber.isEmpty { book.catalogStatus = .matched }
                    if book.unpublished { book.markUnpublished(book.unpublishedForm) }
                    dismiss()
                }
            }
        }
    }
}

/// Gives a book a call number assigned locally, the way a cataloger would when the Library of
/// Congress has no record: one option per subject heading, each numbered from how LC (and the
/// owner's own library) classes books on that subject, with the book's neighbors on the shelf.
struct AssignCallNumberView: View {
    @Bindable var book: Book
    /// Opened from "Accept — no LC record exists": confirming also records that there is no LC record.
    var acceptMode = false
    @Query private var library: [Book]
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var options: [CallNumberOption] = []
    @State private var selected: Int?
    @State private var number = ""
    @State private var loading = true
    @State private var started = false
    @State private var snapshots: [BookSnapshot] = []
    @State private var uid = ""

    private var chosen: CallNumberOption? { options.first { $0.id == selected } }
    private var normalized: String { LCCallNumber.normalize(number) }
    /// The next number in the local series, offered for an unpublished item.
    private var nextLocal: String { LocalSeries.next(after: library.filter { $0.uid != book.uid }.map(\.lcCallNumber)) }

    /// How the number in the field was reached; editing it makes it "Entered by hand".
    private var basis: String {
        if LocalSeries.isLocal(normalized) { return LocalSeries.basis }
        if let o = chosen, !o.number.isEmpty, normalized == o.number { return o.basis }
        return normalized.isEmpty ? "" : "Entered by hand"
    }

    var body: some View {
        NavigationStack {
            Form {
                if book.unpublished {
                    Section {
                        Button { selected = nil; number = nextLocal } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Image(systemName: normalized == nextLocal ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(normalized == nextLocal ? Theme.signal : Theme.inkMuted)
                                Text("→ \(nextLocal)").font(Theme.mono(13, weight: .bold)).foregroundStyle(Theme.signal)
                                Text("next in the series").font(.caption).foregroundStyle(Theme.inkMuted)
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } header: {
                        Text("Local series")
                    } footer: {
                        Text("Unpublished items numbered in the local series shelve together, in order, after every Library of Congress class.")
                    }
                }
                Section {
                    if options.isEmpty && !loading {
                        Text("There are no subject headings or main entry to classify by. Type a call number below.")
                            .font(.footnote).foregroundStyle(Theme.inkMuted)
                    }
                    ForEach(options) { o in
                        Button { select(o) } label: { optionRow(o) }
                            .buttonStyle(.plain)
                    }
                    if loading {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Looking for Library of Congress precedent…").font(.footnote).foregroundStyle(Theme.inkMuted)
                        }
                    }
                } header: {
                    Text("Main subject")
                }

                if !normalized.isEmpty {
                    Section("Shelf neighbors") {
                        Text(CallNumberAssigner.neighborText(normalized, uid: uid, library: snapshots))
                            .font(.footnote)
                    }
                }

                Section {
                    TextField("Call number", text: $number)
                        .font(Theme.mono(17, weight: .bold))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                } header: {
                    Text("Call number")
                } footer: {
                    if !basis.isEmpty { Text(basis) }
                }
            }
            .navigationTitle("Assign call number")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Confirm") { confirm() }
                        .disabled(normalized.isEmpty)
                }
            }
            .task { await load() }
        }
    }

    private func optionRow(_ o: CallNumberOption) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: selected == o.id ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(selected == o.id ? Theme.signal : Theme.inkMuted)
            VStack(alignment: .leading, spacing: 3) {
                Text(o.heading).font(.callout.italic()).foregroundStyle(Theme.ink).multilineTextAlignment(.leading)
                HStack(spacing: 8) {
                    Text("→ \(o.number.isEmpty ? "—" : o.number)").font(Theme.mono(13, weight: .bold)).foregroundStyle(Theme.signal)
                    Text(o.short).font(.caption).foregroundStyle(Theme.inkMuted)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    @MainActor private func select(_ o: CallNumberOption) {
        selected = o.id
        if !o.number.isEmpty { number = o.number }
    }

    /// Snapshots the library, lists the options at once, then fills in their numbers.
    @MainActor private func load() async {
        guard !started else { return }
        started = true
        if book.uid.isEmpty { book.uid = UUID().uuidString }
        let me = BookSnapshot(book)
        let lib = library.map(BookSnapshot.init)
        uid = me.uid
        snapshots = lib
        let headings = CallNumberAssigner.optionHeadings(me)
        options = headings.enumerated().map { item in
            CallNumberOption(id: item.offset, heading: item.element,
                             mainHeading: CallNumberAssigner.mainHeading(item.element), short: "searching…")
        }
        if !headings.isEmpty {
            selected = CallNumberAssigner.proposedIndex(headings, title: me.title, subtitle: me.subtitle)
        }
        let result = await CallNumberAssigner.run(book: me, library: lib)
        options = result
        loading = false
        if number.isEmpty, let o = chosen { number = o.number }
    }

    @MainActor private func confirm() {
        let n = normalized
        guard !n.isEmpty else { return }
        let how = basis
        book.lcCallNumber = n
        book.lcClass = LCCallNumber.classLetters(n)
        book.callNumberLocal = true
        book.callNumberSource = "Assigned locally"
        book.callNumberBasis = how
        // The chosen subject becomes the first (main) subject.
        var subjects = book.subjects
        if let o = chosen, let k = subjects.firstIndex(of: o.heading), k > 0 {
            let main = subjects.remove(at: k)
            subjects.insert(main, at: 0)
            book.subjectsText = subjects.joined(separator: " | ")
        }
        book.verified = true
        if acceptMode {
            book.noLCRecord = true
            book.catalogStatus = .matched
        }
        if book.recordSource.isEmpty { book.recordSource = "From the item" }
        try? context.save()
        dismiss()
    }
}

/// Catalogs something that was never published (a binder, a typescript, a bound set of drawings)
/// from the item itself: what it is, its title, who made it, where and when, and a call number from
/// the local series or by subject. It is never looked up in library catalogs afterwards.
struct UnpublishedItemView: View {
    @Bindable var book: Book
    @Query private var library: [Book]
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var form: UnpublishedForm = .papers
    @State private var title = ""
    @State private var devised = false
    @State private var maker = ""
    @State private var place = ""
    @State private var date = ""
    @State private var extent = ""
    @State private var numbering: Numbering = .local
    @State private var assigning = false
    @State private var loaded = false

    enum Numbering: Hashable { case keep, local, subject }

    private var nextLocal: String { LocalSeries.next(after: library.filter { $0.uid != book.uid }.map(\.lcCallNumber)) }
    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section("What it is") {
                    ForEach(UnpublishedForm.allCases) { f in
                        Button { form = f } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Image(systemName: form == f ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(form == f ? Theme.signal : Theme.inkMuted)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(f.label).font(.callout).foregroundStyle(Theme.ink)
                                    Text(f.detail).font(.caption).foregroundStyle(Theme.inkMuted)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                Section {
                    TextField("Title", text: $title, axis: .vertical)
                    Toggle("I made up this title", isOn: $devised)
                } header: {
                    Text("Title")
                } footer: {
                    Text("Use the title on the spine, cover or first page if there is one. If there isn't, give it a short descriptive title and turn this on; the record notes that the title was devised.")
                }

                Section("Made") {
                    TextField(form == .papers ? "Compiled by" : "Made by", text: $maker)
                    TextField("Place", text: $place)
                    TextField("Date, e.g. 2019 or 2015-2019", text: $date)
                    TextField("Description, e.g. 1 binder (120 leaves) ; 30 cm", text: $extent, axis: .vertical)
                }

                Section {
                    Picker("Call number", selection: $numbering) {
                        if !book.lcCallNumber.isEmpty {
                            Text("Keep \(book.lcCallNumber)").tag(Numbering.keep)
                        }
                        if !LocalSeries.isLocal(book.lcCallNumber) {
                            Text("Local series: \(nextLocal)").tag(Numbering.local)
                        }
                        Text("By subject, LC-style…").tag(Numbering.subject)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("Call number")
                } footer: {
                    switch numbering {
                    case .local: Text("Unpublished items in the local series shelve together, in order, after every Library of Congress class.")
                    case .subject: Text("Shelves it among published books on the same subject. Add a subject on the next screen, or type a number.")
                    case .keep: Text("The item keeps the call number it has.")
                    }
                }
            }
            .navigationTitle("Not published")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(numbering == .subject ? "Next" : "Save") { save() }
                        .disabled(trimmedTitle.isEmpty)
                }
            }
            .onAppear(perform: load)
            // After a call number by subject is chosen (or the sheet is cancelled), this sheet closes too.
            .sheet(isPresented: $assigning, onDismiss: { dismiss() }) { AssignCallNumberView(book: book) }
        }
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        if book.unpublished { form = book.unpublishedForm }
        title = book.title
        devised = book.titleDevised
        maker = book.authorsText
        place = book.publicationPlace
        date = book.year
        extent = book.physicalDescription
        numbering = book.lcCallNumber.isEmpty ? .local : .keep
    }

    @MainActor private func save() {
        book.title = trimmedTitle
        book.titleDevised = devised
        book.authorsText = maker.trimmingCharacters(in: .whitespacesAndNewlines)
        book.publicationPlace = place.trimmingCharacters(in: .whitespacesAndNewlines)
        book.year = date.trimmingCharacters(in: .whitespacesAndNewlines)
        book.physicalDescription = MARCText.trim(extent)
        book.markUnpublished(form)
        book.verified = true
        if numbering == .local {
            book.lcCallNumber = nextLocal
            book.lcClass = ""
            book.callNumberLocal = true
            book.callNumberSource = "Assigned locally"
            book.callNumberBasis = LocalSeries.basis
        }
        try? context.save()
        if numbering == .subject { assigning = true } else { dismiss() }
    }
}

/// The book's generated MARC record in tagged form.
struct MARCRecordView: View {
    let book: Book
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(MARCExport.text(MARCExport.record(BookSnapshot(book))))
                    .font(Theme.mono(12, weight: .regular))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .background(Theme.ground)
            .navigationTitle("MARC record")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

/// Simple wrapping layout for subject tags.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxX: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x + s.width > width, x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            x += s.width + spacing
            rowH = max(rowH, s.height)
            maxX = max(maxX, x)
        }
        return CGSize(width: min(maxX, width), height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x + s.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing
            rowH = max(rowH, s.height)
        }
    }
}
