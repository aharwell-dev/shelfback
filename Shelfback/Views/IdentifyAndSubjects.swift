import SwiftUI
import SwiftData
import PhotosUI

// MARK: - Identify a book

/// Identifies a book the spine reader couldn't, or got wrong, either from a typed title and author
/// or from a photograph of the cover, title page or copyright page, then looks up its catalog record.
///
/// It starts from a clean slate: nothing from the current record (title, ISBN, publisher, or the
/// original spine reading) is used in the search, so a wrong identification can't steer the new one.
/// The current identification is only shown for reference.
struct IdentifyBookView: View {
    /// The book's current (possibly wrong) title and authors, shown for reference only.
    let initialTitle: String
    let initialAuthors: String
    var spineText: String = ""
    var designNotes: String = ""
    let onUse: (CatalogRecord?, BookClues) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var authors = ""
    @State private var publisher = ""
    @State private var isbn = ""
    @State private var keywords = ""
    @State private var candidates: [CatalogRecord] = []
    @State private var chosen: Int?
    @State private var coverImage: UIImage?
    @State private var coverItem: PhotosPickerItem?
    @State private var status: String?
    @State private var working = false
    @State private var record: CatalogRecord?
    @State private var searched = false
    @State private var loaded = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        Button {
                            CameraPresenter.present(photoOnly: true) { result in
                                if case .photo(let img) = result { Task { await readCover(img) } }
                            }
                        } label: {
                            Label("Photograph cover", systemImage: "camera.fill").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        PhotosPicker(selection: $coverItem, matching: .images) {
                            Label("Choose photo", systemImage: "photo").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    if let coverImage {
                        Image(uiImage: coverImage).resizable().scaledToFit().frame(maxHeight: 160)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                } header: {
                    Text("From the cover")
                } footer: {
                    Text("The front cover, title page, or the copyright page with the ISBN all work. The copyright page identifies the edition most precisely.")
                }

                if !initialTitle.isEmpty {
                    Section {
                        Text("Currently identified as “\(initialTitle)”\(initialAuthors.isEmpty ? "" : " by \(initialAuthors)"). This won’t be used in the search; choosing a new record replaces it entirely.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    TextField("Title, or part of it", text: $title)
                    TextField("Author, editor or institution", text: $authors)
                    TextField("Publisher (optional)", text: $publisher)
                    TextField("ISBN (optional)", text: $isbn).keyboardType(.numbersAndPunctuation)
                    TextField("Other details, e.g. exhibition catalogue, 1990s", text: $keywords, axis: .vertical)
                    Button(working ? "Searching…" : "Find possible matches") { Task { await search() } }
                        .disabled(working || (title.isEmpty && authors.isEmpty && keywords.isEmpty && isbn.isEmpty))
                } header: {
                    Text("Or describe it")
                } footer: {
                    Text("Use whatever you know. For an exhibition catalogue, try the subject plus the museum and the decade.")
                }

                if !candidates.isEmpty {
                    Section("Choose the book you have") {
                        ForEach(Array(candidates.enumerated()), id: \.offset) { i, c in
                            Button { Task { await choose(i) } } label: {
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text([c.title, c.subtitle].filter { !$0.isEmpty }.joined(separator: " : ")).bold()
                                            .foregroundStyle(Theme.ink).multilineTextAlignment(.leading)
                                        Text([c.authors.joined(separator: ", "), c.publisher, c.year].filter { !$0.isEmpty }.joined(separator: " · "))
                                            .font(.caption).foregroundStyle(Theme.inkMuted)
                                        if !c.isbn.isEmpty { Text("ISBN \(c.isbn)").font(Theme.mono(10)).foregroundStyle(Theme.inkMuted) }
                                    }
                                    Spacer()
                                    if chosen == i { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.signal) }
                                }
                            }
                            .disabled(working)
                        }
                    }
                }

                if let status {
                    Section { HStack { if working { ProgressView() }; Text(status).font(.footnote) } }
                }

                if let record {
                    Section("Match") {
                        CatalogRecordSummary(record: record)
                        Button("Use this record") { onUse(record, clues); dismiss() }
                            .bold()
                    }
                } else if searched && !working && candidates.isEmpty {
                    Section {
                        Text("Nothing found. Try fewer or different words, or save what you typed.")
                            .font(.footnote)
                        Button("Save without a catalog record") { onUse(nil, clues); dismiss() }
                    }
                }
            }
            .navigationTitle("Identify book")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .onAppear { loaded = true }
            .onChange(of: coverItem) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: data) {
                        await readCover(img)
                    }
                }
            }
        }
    }

    private var clues: BookClues {
        BookClues(title: title,
                  authors: authors.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
                  publisher: publisher, spineText: "", designNotes: "",
                  isbn: isbn.filter(\.isNumber), keywords: keywords)
    }

    private func readCover(_ image: UIImage) async {
        coverImage = image
        working = true
        status = "Reading the cover…"
        defer { working = false }
        guard let cg = ImageUtils.normalized(image, maxEdge: 2000), let jpeg = ImageUtils.jpegData(cg, quality: 0.85) else { return }

        // On the device first: the ISBN barcode, then the printed title, checked against the free catalogs.
        let seen = await CoverScanner.read(cg)
        if !seen.isbn.isEmpty {
            title = ""; authors = ""; publisher = ""; keywords = ""
            isbn = seen.isbn
            await search(deep: false)
            if !candidates.isEmpty { return }
            // Nothing for the barcode: keep going with the printed text.
            working = true; searched = false
            status = "Reading the cover…"
        }
        if let first = seen.lines.first {
            let printed = seen.lines.joined(separator: " ")
            let found = await CatalogService().findCandidates(
                BookClues(title: first, authors: [], publisher: "", spineText: "", designNotes: "",
                          isbn: "", keywords: seen.lines.dropFirst().prefix(3).joined(separator: " ")),
                deep: false)
            let sure = found.filter { MatchCheck.coverage(of: $0.title, in: printed) >= 0.8 }
            if !sure.isEmpty {
                title = first
                keywords = seen.lines.dropFirst().prefix(3).joined(separator: " ")
                isbn = ""
                record = nil; chosen = nil
                candidates = sure + found.filter { c in !sure.contains { $0.title == c.title && $0.isbn == c.isbn } }
                searched = true
                status = "Choose the book you have."
                return
            }
        }

        status = "Reading the cover with Claude…"
        do {
            let r = try await CoverReader().identify(jpeg: jpeg)
            title = [r.title, r.subtitle].filter { !$0.isEmpty }.joined(separator: ": ")
            authors = r.authors.joined(separator: ", ")
            publisher = r.publisher
            isbn = r.isbn
            keywords = [r.edition, r.year].filter { !$0.isEmpty }.joined(separator: ", ")
            await search()
        } catch {
            status = error.localizedDescription
        }
    }

    /// Lists the possible books for what was entered.
    private func search(deep: Bool = AppSettings.deepCatalogSearch) async {
        working = true
        record = nil; chosen = nil; candidates = []
        status = deep ? "Searching library catalogs, booksellers and the web…" : "Searching library catalogs…"
        defer { working = false; searched = true }
        candidates = await CatalogService().findCandidates(clues, deep: deep)
        status = candidates.isEmpty ? nil : "Choose the book you have."
    }

    /// The owner picked a book: get its Library of Congress record (verified), or use the match as found.
    private func choose(_ i: Int) async {
        guard candidates.indices.contains(i) else { return }
        let c = candidates[i]
        chosen = i
        working = true
        status = "Getting the Library of Congress record for this book…"
        defer { working = false }
        let exact = BookClues(title: c.title, authors: c.authors, publisher: c.publisher, isbn: c.isbn)
        if let r = await CatalogService().lookup(exact, deep: AppSettings.deepCatalogSearch) {
            record = r
            status = r.lcCallNumber.isEmpty ? "No Library of Congress number yet; you can use this and look it up again later." : "Found the Library of Congress record."
        } else {
            record = c
            status = "No Library of Congress record found; you can still use this match."
        }
    }
}

/// Compact display of a catalog record for confirming a match.
struct CatalogRecordSummary: View {
    let record: CatalogRecord
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text([record.title, record.subtitle].filter { !$0.isEmpty }.joined(separator: " : ")).bold()
            if !record.authors.isEmpty { Text(record.authors.joined(separator: ", ")).font(.subheadline) }
            Text([record.edition, record.publisher, record.year].filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
            if !record.lcCallNumber.isEmpty {
                Text(record.lcCallNumber).font(Theme.mono(14, weight: .bold)).foregroundStyle(Theme.signal)
                Text(record.callNumberSource).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Subjects

/// Every book in the collection carrying a subject heading. Books whose headings share the
/// same main heading (before " -- ") are listed separately as related. With `genre`, lists the
/// books carrying a genre/form term instead.
struct SubjectBooksView: View {
    let heading: String
    var genre = false
    @Query private var books: [Book]

    var body: some View {
        let exact = books.filter { b in
            (genre ? b.genres : b.subjects).contains { $0.caseInsensitiveCompare(heading) == .orderedSame }
        }
        let main = LCSH.main(heading)
        let related = genre ? [] : books.filter { b in
            !exact.contains(b) && b.subjects.contains { LCSH.main($0).caseInsensitiveCompare(main) == .orderedSame }
        }
        List {
            Section {
                ForEach(sorted(exact)) { b in NavigationLink { BookDetailView(book: b) } label: { BookRow(book: b) } }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } header: {
                Text("\(exact.count) book\(exact.count == 1 ? "" : "s")")
            }
            if !related.isEmpty {
                Section("Also under “\(main)”") {
                    ForEach(sorted(related)) { b in NavigationLink { BookDetailView(book: b) } label: { BookRow(book: b) } }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Theme.ground)
        .navigationTitle(heading)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func sorted(_ list: [Book]) -> [Book] {
        list.sorted { LCCallNumber.sortKey($0.lcCallNumber) < LCCallNumber.sortKey($1.lcCallNumber) }
    }
}

/// All subject headings in the collection with counts, then genre/form terms in their own section.
struct SubjectIndexView: View {
    @Query private var books: [Book]
    @State private var filter = ""

    var body: some View {
        var counts: [String: Int] = [:]
        var genreCounts: [String: Int] = [:]
        for b in books {
            for s in b.subjects { counts[s, default: 0] += 1 }
            for g in b.genres { genreCounts[g, default: 0] += 1 }
        }
        let headings = matching(counts)
        let genres = matching(genreCounts)
        return List {
            Section {
                ForEach(headings, id: \.self) { h in
                    NavigationLink { SubjectBooksView(heading: h) } label: { row(h, counts[h] ?? 0) }
                }
            } header: {
                if !genres.isEmpty { Text("Subjects") }
            }
            if !genres.isEmpty {
                Section("Genre and form") {
                    ForEach(genres, id: \.self) { g in
                        NavigationLink { SubjectBooksView(heading: g, genre: true) } label: { row(g, genreCounts[g] ?? 0) }
                    }
                }
            }
        }
        .searchable(text: $filter, prompt: "Filter subjects")
        .navigationTitle("Subjects")
        .overlay {
            if counts.isEmpty && genreCounts.isEmpty {
                ContentUnavailableView("No subject headings yet", systemImage: "tag",
                                       description: Text("Subject headings appear as books are matched to Library of Congress records."))
            }
        }
    }

    private func matching(_ counts: [String: Int]) -> [String] {
        counts.keys
            .filter { filter.isEmpty || $0.localizedStandardContains(filter) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func row(_ heading: String, _ count: Int) -> some View {
        HStack {
            Text(heading).font(.subheadline)
            Spacer()
            Text("\(count)").font(Theme.mono(12)).foregroundStyle(Theme.inkMuted)
        }
    }
}
