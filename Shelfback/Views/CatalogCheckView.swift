import SwiftUI
import SwiftData

/// Lists books whose catalog record doesn't match their spine and fixes them.
struct CatalogCheckView: View {
    @Environment(\.modelContext) private var context
    @Query private var books: [Book]
    @State private var running = false
    @State private var done = 0
    @State private var total = 0
    @State private var results: [(book: Book, outcome: CatalogCheck.Outcome)] = []

    var body: some View {
        let suspects = CatalogCheck.suspects(books)
        List {
            Section {
                if running {
                    HStack { ProgressView(); Text("Checking \(done) of \(total)…") }
                } else if suspects.isEmpty && results.isEmpty {
                    Label("Every record matches its spine.", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                } else if !suspects.isEmpty {
                    Button { Task { await fixAll(suspects) } } label: {
                        Label("Fix \(suspects.count) book\(suspects.count == 1 ? "" : "s")", systemImage: "wand.and.stars")
                    }
                    .bold()
                }
            } footer: {
                Text("A book is listed when its catalog record names a different title or author from the one read on its spine. Fixing looks each one up again from the spine, matching title and author first and taking the Library of Congress number last. If no matching record is found, the wrong one is removed and the book keeps its spine title for you to identify. Books you’ve confirmed are never changed.")
            }

            if !results.isEmpty {
                Section("Results") {
                    ForEach(Array(results.enumerated()), id: \.offset) { _, r in
                        NavigationLink { BookDetailView(book: r.book) } label: {
                            switch r.outcome {
                            case .fixed(let was, let now):
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(now).bold()
                                    Text("was “\(was)”").font(.caption).foregroundStyle(Theme.inkMuted)
                                    Text(r.book.lcCallNumber.isEmpty ? "No call number yet" : r.book.lcCallNumber)
                                        .font(Theme.mono(11)).foregroundStyle(Theme.signal)
                                }
                            case .unidentified(let was):
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(r.book.title.isEmpty ? "Unidentified spine" : r.book.title).bold()
                                    Text("was “\(was)” · no matching record found; identify it by cover").font(.caption).foregroundStyle(.yellow)
                                }
                            }
                        }
                    }
                }
            }

            if !suspects.isEmpty && !running {
                Section("Records that don’t match the spine") {
                    ForEach(suspects) { b in
                        NavigationLink { BookDetailView(book: b) } label: {
                            HStack(spacing: 12) {
                                SpineSwatch(colorHex: b.colorHex, accentHex: b.accentColorHex, title: b.shortTitle, width: 14, height: 50, minFont: 3)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(b.title).bold().lineLimit(2)
                                    Text(CatalogCheck.problem(b) ?? "").font(.caption).foregroundStyle(.yellow).lineLimit(2)
                                    Text(b.address).font(Theme.mono(10)).foregroundStyle(Theme.inkMuted)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Check catalog matches")
    }

    private func fixAll(_ list: [Book]) async {
        running = true
        total = list.count
        done = 0
        results = []
        for b in list {
            let outcome = await CatalogCheck.repair(b)
            results.append((b, outcome))
            done += 1
            try? context.save()
        }
        running = false
    }
}
