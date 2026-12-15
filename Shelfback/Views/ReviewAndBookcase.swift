import SwiftUI
import SwiftData

// MARK: - Review mode

/// Steps across a shelf one book at a time, left to right, showing each spine as photographed
/// beside its catalog record. One tap confirms a book and moves on.
struct ReviewModeView: View {
    let shelf: Shelf
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(Router.self) private var router
    @State private var index = 0
    @State private var editing: Book?
    @State private var identifying: Book?
    @State private var confirmDelete = false
    @State private var dragOffset: CGFloat = 0
    @State private var spineZoomed = false
    @State private var markingUnpublished: Book?

    private var books: [Book] { shelf.orderedBooks }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if books.isEmpty {
                    ContentUnavailableView("No books on this shelf", systemImage: "books.vertical")
                } else if allVerified && index >= books.count {
                    finished
                } else {
                    let book = books[min(index, books.count - 1)]
                    header
                    ShelfStrip(books: books, current: min(index, books.count - 1)) { index = $0 }
                        .frame(maxHeight: 110)
                        .padding(.horizontal)
                    GeometryReader { geo in
                        ScrollView {
                            VStack(spacing: 14) {
                                // Sized to the screen so the book's details show below it without scrolling;
                                // pinch, double-tap or the full-screen button for a closer look.
                                SpineInPhoto(book: book) { spineZoomed = $0 }
                                    .frame(height: min(300, max(150, geo.size.height * 0.4)))
                                ReviewCard(book: book) { markingUnpublished = book }
                            }
                            .padding(.horizontal)
                            .padding(.vertical, 10)
                            .offset(x: dragOffset)
                        }
                        .scrollDisabled(spineZoomed)
                        // Swiping sideways steps between books (vertical drags scroll), except while
                        // the spine picture is zoomed in.
                        .simultaneousGesture(DragGesture(minimumDistance: 30)
                            .onChanged { v in
                                guard abs(v.translation.width) > abs(v.translation.height) * 1.5 else { return }
                                dragOffset = v.translation.width / 3
                            }
                            .onEnded { v in
                                withAnimation(.snappy) {
                                    if abs(v.translation.width) > abs(v.translation.height) * 1.5 {
                                        if v.translation.width < -80 { step(1) } else if v.translation.width > 80 { step(-1) }
                                    }
                                    dragOffset = 0
                                }
                            }, including: spineZoomed ? .subviews : .all)
                    }
                    .safeAreaInset(edge: .bottom, spacing: 0) { actions(book) }
                }
            }
            .background(Theme.ground)
            .navigationTitle("Review \(shelf.label)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(item: $editing) { BookEditor(book: $0) }
            .sheet(item: $markingUnpublished) { UnpublishedItemView(book: $0) }
            .sheet(item: $identifying) { book in
                IdentifyBookView(initialTitle: book.title, initialAuthors: book.authorsText,
                                 spineText: book.spineText, designNotes: book.graphicNotes) { record, clues in
                    applyIdentification(record, clues, to: book)
                    try? context.save()
                }
            }
        }
        .onAppear {
            // Start at the first book not yet confirmed.
            index = books.firstIndex { !$0.verified } ?? 0
        }
    }

    private var allVerified: Bool { !books.isEmpty && books.allSatisfy(\.verified) }

    private var header: some View {
        let verified = books.filter(\.verified).count
        return VStack(spacing: 6) {
            HStack {
                Text("Book \(min(index, books.count - 1) + 1) of \(books.count)").font(Theme.display(22))
                Spacer()
                Text("\(verified) confirmed").font(Theme.mono(12, weight: .bold)).foregroundStyle(Theme.signal)
            }
            ProgressBar(value: Double(verified) / Double(max(books.count, 1)), height: 5)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    @MainActor private func actions(_ book: Book) -> some View {
        VStack(spacing: 8) {
            Button {
                book.verified = true
                try? context.save()
                withAnimation(.snappy) { advanceToNextUnverified() }
            } label: {
                Label(book.isUnidentified ? "Confirm as is" : "Correct", systemImage: "checkmark")
            }
            .buttonStyle(SignalButtonStyle())

            HStack(spacing: 10) {
                Button { withAnimation(.snappy) { step(-1) } } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(SignalButtonStyle(filled: false)).frame(width: 56)
                Button { identifying = book } label: { Label("Identify", systemImage: "camera.viewfinder") }
                    .buttonStyle(SignalButtonStyle(filled: false))
                Button { editing = book } label: { Label("Edit", systemImage: "pencil") }
                    .buttonStyle(SignalButtonStyle(filled: false))
                Button(role: .destructive) { confirmDelete = true } label: { Image(systemName: "trash") }
                    .buttonStyle(SignalButtonStyle(filled: false)).frame(width: 56)
                Button { withAnimation(.snappy) { step(1) } } label: { Image(systemName: "chevron.right") }
                    .buttonStyle(SignalButtonStyle(filled: false)).frame(width: 56)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .confirmationDialog("Delete “\(book.title.isEmpty ? "this spine" : book.title)” from the catalog?",
                            isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                deleteBook(book, context: context, router: router)
                index = min(index, max(books.count - 1, 0))
            }
        }
    }

    private var finished: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.seal.fill").font(.system(size: 56)).foregroundStyle(Theme.signal)
            Text("Shelf \(shelf.label) confirmed").font(Theme.display(30))
            Text("All \(books.count) books have been checked.").foregroundStyle(Theme.inkMuted)
            Button("Review again from the start") { index = 0 }.buttonStyle(SignalButtonStyle(filled: false)).padding(.horizontal, 60)
            Button("Done") { dismiss() }.buttonStyle(SignalButtonStyle()).padding(.horizontal, 60)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func step(_ delta: Int) {
        index = min(max(index + delta, 0), books.count - 1)
    }

    private func advanceToNextUnverified() {
        if let next = books.indices.first(where: { $0 > index && !books[$0].verified }) { index = next }
        else if let earlier = books.firstIndex(where: { !$0.verified }) { index = earlier }
        else { index = books.count }   // all confirmed
    }
}

/// Applies the result of the identify flow to a saved book.
@MainActor
func applyIdentification(_ record: CatalogRecord?, _ clues: BookClues, to book: Book) {
    // Start from a clean record so nothing from the earlier identification survives.
    clearCatalogFields(book)
    if let record {
        apply(record, to: book)
        if book.authorsText.isEmpty { book.authorsText = clues.authors.joined(separator: ", ") }
        if book.title.isEmpty { book.title = clues.title }
    } else {
        book.title = clues.title
        book.authorsText = clues.authors.joined(separator: ", ")
        book.publisher = clues.publisher
        book.isbn = clues.isbn
        book.catalogStatus = book.title.isEmpty ? .pending : .notFound
    }
    // The owner identified it, so it counts as confirmed.
    if !book.title.isEmpty { book.verified = true }
}

/// The book's spine cut from the shelf photograph, with its neighbours dimmed for context.
/// A spine as photographed, with a few spine-widths of the shelf on each side and the spine
/// outlined. Pinch to zoom and drag to look around; double-tap zooms in on the spine (or back out).
/// "Turn" rotates the strip so lettering that runs down the spine reads left to right, and the
/// expand button opens it full screen.
struct SpineInPhoto: View {
    let book: Book
    /// Told whether the picture is zoomed in, so the screen can pause its own swipe gesture.
    var onZoomChange: (Bool) -> Void = { _ in }
    var fullScreen = false

    @State private var strip: UIImage?
    @State private var spine: CGRect = .zero      // the spine within the strip, 0–1
    @State private var turned = false
    @State private var scale: CGFloat = 1
    @State private var pinch: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var dragStart: CGSize = .zero
    @State private var expanded = false

    private var zoom: CGFloat { min(max(scale * pinch, 1), 8) }

    var body: some View {
        Group {
            if let strip {
                GeometryReader { geo in
                    let shown = turned ? UIImage(cgImage: strip.cgImage!, scale: 1, orientation: .left) : strip
                    let size = fit(aspect: shown.size.width / max(shown.size.height, 1), in: geo.size)
                    // The spine's box in the shown picture; turning rotates it a quarter turn counterclockwise.
                    let r = turned ? CGRect(x: spine.minY, y: 1 - spine.maxX, width: spine.height, height: spine.width) : spine
                    let hx = r.minX * size.width, hy = r.minY * size.height
                    let hw = r.width * size.width, hh = r.height * size.height
                    ZStack(alignment: .topLeading) {
                        Image(uiImage: shown).resizable().frame(width: size.width, height: size.height)
                        Path { p in
                            p.addRect(CGRect(origin: .zero, size: size))
                            p.addRect(CGRect(x: hx, y: hy, width: hw, height: hh))
                        }
                        .fill(Color.black.opacity(0.5), style: FillStyle(eoFill: true))
                        RoundedRectangle(cornerRadius: 3).stroke(Theme.signal, lineWidth: 3 / zoom)
                            .frame(width: hw + 6 / zoom, height: hh + 6 / zoom)
                            .offset(x: hx - 3 / zoom, y: hy - 3 / zoom)
                    }
                    .frame(width: size.width, height: size.height)
                    .scaleEffect(zoom)
                    .offset(offset)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
                    .gesture(MagnificationGesture()
                        .onChanged { pinch = $0 }
                        .onEnded { _ in
                            scale = zoom; pinch = 1
                            if scale <= 1.01 { reset() } else { onZoomChange(true) }
                        })
                    // Dragging pans only while zoomed in; otherwise the screen's own swipe works.
                    .simultaneousGesture(DragGesture()
                        .onChanged { v in
                            offset = CGSize(width: dragStart.width + v.translation.width, height: dragStart.height + v.translation.height)
                        }
                        .onEnded { _ in dragStart = offset },
                        including: zoom > 1.01 ? .all : .subviews)
                    .onTapGesture(count: 2) {
                        withAnimation(.snappy) {
                            if zoom > 1.01 { reset() } else {
                                // Zoom in on the spine, centered.
                                let target: CGFloat = 3
                                scale = target
                                offset = CGSize(width: -(hx + hw / 2 - size.width / 2) * target,
                                                height: -(hy + hh / 2 - size.height / 2) * target)
                                dragStart = offset
                                onZoomChange(true)
                            }
                        }
                    }
                }
                .overlay(alignment: .bottomTrailing) { controls }
            } else if book.photo == nil {
                SpineSwatch(colorHex: book.colorHex, accentHex: book.accentColorHex,
                            title: book.shortTitle, author: book.authorSurname, width: 50, height: 220)
                    .frame(maxWidth: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: book.persistentModelID) { await load() }
        .fullScreenCover(isPresented: $expanded) {
            NavigationStack {
                SpineInPhoto(book: book, fullScreen: true)
                    .padding()
                    .background(Color.black)
                    .navigationTitle(book.title.isEmpty ? "Spine" : book.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { expanded = false } } }
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Button { withAnimation(.snappy) { turned.toggle(); reset() } } label: {
                Image(systemName: "rotate.left")
            }
            .accessibilityLabel(turned ? "Show the spine upright" : "Turn so the lettering reads across")
            if !fullScreen {
                Button { expanded = true } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                    .accessibilityLabel("Show full screen")
            }
        }
        .font(.callout.weight(.bold))
        .foregroundStyle(.white)
        .padding(8)
        .background(.black.opacity(0.55), in: Capsule())
        .padding(8)
    }

    private func reset() {
        scale = 1; pinch = 1; offset = .zero; dragStart = .zero
        onZoomChange(false)
    }

    /// Decodes the photo and cuts the strip off the main thread, once per book.
    private func load() async {
        reset()
        strip = nil
        guard let data = book.photo?.imageData else { return }
        let box = book.box
        // About three spine-widths of context on each side (more when zoomed full screen).
        let pad = max(box.width * (fullScreen ? 5 : 3), 0.04)
        let x0 = max(box.minX - pad, 0), x1 = min(box.maxX + pad, 1)
        let window = CGRect(x: x0, y: 0, width: x1 - x0, height: 1)
        let cut: CGImage? = await offMain {
            guard let cg = UIImage(data: data)?.cgImage else { return nil }
            return ImageUtils.crop(cg, normalized: window)
        }
        guard let cut else { return }
        spine = CGRect(x: (box.minX - window.minX) / window.width, y: box.minY,
                       width: box.width / window.width, height: box.height)
        strip = UIImage(cgImage: cut)
    }

    private func fit(aspect: CGFloat, in s: CGSize) -> CGSize {
        let h = min(s.height, s.width / max(aspect, 0.01))
        return CGSize(width: h * aspect, height: h)
    }
}

/// The catalog record laid out for quick checking.
private struct ReviewCard: View {
    let book: Book
    /// Opens "Not published" for an item no catalog has.
    var markUnpublished: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                AddressBadge(address: book.address)
                Spacer()
                if book.verified {
                    Label("Confirmed", systemImage: "checkmark.seal.fill").font(.caption.bold()).foregroundStyle(.green)
                } else {
                    StatusDot(status: book.catalogStatus, unpublished: book.unpublished)
                }
            }
            Text(book.title.isEmpty ? "Unidentified spine" : book.title).font(Theme.display(26))
                .foregroundStyle(book.title.isEmpty ? Theme.inkMuted : Theme.ink)
            if !book.subtitle.isEmpty { Text(book.subtitle).font(.callout) }
            if !book.authorsText.isEmpty { Text(book.authorsText).font(.title3).foregroundStyle(Theme.inkMuted) }
            let imprint = [book.edition, book.publisher, book.year].filter { !$0.isEmpty }.joined(separator: " · ")
            if !imprint.isEmpty { Text(imprint).font(.subheadline) }
            if !book.lcCallNumber.isEmpty {
                HStack {
                    Text(book.lcCallNumber).font(Theme.mono(18, weight: .bold)).foregroundStyle(Theme.signal)
                    Spacer()
                    Text(book.callNumberSource).font(.caption2).foregroundStyle(Theme.inkMuted)
                }
            }
            if !book.spineText.isEmpty {
                Text("Spine: “\(book.spineText)”").font(.caption.italic()).foregroundStyle(Theme.inkMuted)
            }
            if book.isUnidentified {
                Label("Not identified. Tap Identify to photograph the cover or type the title.", systemImage: "questionmark.circle")
                    .font(.footnote).foregroundStyle(.yellow)
            }
            if book.unpublished {
                Text("\(book.unpublishedForm.label), not published").font(.caption).foregroundStyle(Theme.inkMuted)
            } else if book.callNumberSource != "Library of Congress"
                        && (book.isUnidentified || book.catalogStatus == .notFound || book.noLCRecord) {
                Button(action: markUnpublished) {
                    Label("Never published? Catalog it from the item", systemImage: "doc.text")
                        .font(.footnote.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.signal)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// The whole shelf as a row of colored spines with the current book marked.
private struct ShelfStrip: View {
    let books: [Book]
    let current: Int
    let select: (Int) -> Void

    private var shelf: Shelf? { books.first?.shelf }

    var body: some View {
        let layout = BookcaseLayout(shelves: shelf.map { [$0] } ?? [])
        GeometryReader { geo in
            // The shelf as photographed, scaled as a whole: full width, at the shelf's own proportions.
            let size = layout.shelfSize(fitting: geo.size)
            let indices = Dictionary(books.enumerated().map { ($0.element.persistentModelID, $0.offset) },
                                     uniquingKeysWith: { first, _ in first })
            ZStack(alignment: .bottomLeading) {
                ForEach(shelf.map { layout.spines(on: $0) } ?? []) { placed in
                    let i = indices[placed.id] ?? -1
                    let frame = placed.frame(shelfWidth: size.width, shelfHeight: size.height)
                    SpineSwatch(colorHex: placed.book.colorHex, accentHex: placed.book.accentColorHex,
                                title: placed.book.shortTitle, width: frame.width, height: frame.height, minFont: 3)
                        .overlay(alignment: .top) {
                            if placed.book.verified { Circle().fill(.green).frame(width: 4, height: 4).padding(.top, 2) }
                        }
                        .overlay { if i == current { Rectangle().stroke(Theme.signal, lineWidth: 2) } }
                        .opacity(i == current ? 1 : 0.6)
                        .onTapGesture { if i >= 0 { select(i) } }
                        .offset(x: frame.minX)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .bottomLeading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .aspectRatio(1 / max(layout.heightRatio, 0.01), contentMode: .fit)
    }
}

// MARK: - Full illustrated bookcase

/// A bookcase drawn full screen, every spine in its measured color with an abbreviated title
/// and the author's surname. Pinch or use the buttons to zoom; tap a spine for its record.
struct BookcaseFullView: View {
    let bookcase: Bookcase
    @Environment(\.dismiss) private var dismiss
    @Environment(Router.self) private var router
    @State private var zoom: CGFloat = 1
    @State private var inspected: Book?
    @State private var editingContents: Shelf?
    @State private var clearing: Shelf?
    @State private var deleting: Shelf?
    @State private var refusal: String?
    @Environment(\.modelContext) private var context
    @Environment(ScanQueue.self) private var queue

    private var z: CGFloat { min(max(zoom, 1), 6) }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                // Books sit where they are in the shelf photos; every shelf of the case is drawn the same height.
                let layout = BookcaseLayout(bookcase: bookcase)
                let width = (geo.size.width - 60) * z
                let shelfHeight = layout.shelfHeight(forWidth: width)
                ZoomableScrollView(zoom: $zoom, minZoom: 1, maxZoom: 6) { _ in
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(bookcase.orderedShelves) { shelf in
                            shelfRow(shelf, width: width, layout: layout, shelfHeight: shelfHeight)
                        }
                    }
                    .padding(10)
                    .background(Theme.wood.opacity(0.55))
                    .overlay(Rectangle().stroke(Theme.wood, lineWidth: 8))
                    .padding(.leading, 34)
                    .padding(.trailing, 16)
                    .padding(.vertical, 20)
                    // The canvas is hosted in UIKit, so pass along what its views read from the environment.
                    .environment(router)
                    .tint(Theme.signal)
                }
            }
            .background(Theme.ground)
            .navigationTitle("\(bookcase.code) · \(bookcase.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button { zoom = max(zoom / 1.4, 1) } label: { Image(systemName: "minus.magnifyingglass") }
                    Spacer()
                    Button { zoom = 1 } label: {
                        Text("\(bookcase.bookCount) books · \(Int((z * 100).rounded()))%")
                            .font(Theme.mono(12)).foregroundStyle(Theme.inkMuted)
                    }
                    Spacer()
                    Button { zoom = min(zoom * 1.4, 6) } label: { Image(systemName: "plus.magnifyingglass") }
                }
            }
            .sheet(item: $inspected) { book in
                NavigationStack { BookDetailView(book: book) }.presentationDetents([.medium, .large])
            }
            .sheet(item: $editingContents) { ShelfContentsEditor(shelf: $0) }
            .confirmationDialog("Clear this shelf?", isPresented: Binding(get: { clearing != nil }, set: { if !$0 { clearing = nil } }),
                                titleVisibility: .visible, presenting: clearing) { shelf in
                Button("Clear shelf \(shelf.label)", role: .destructive) { clearShelf(shelf, context: context, router: router) }
            } message: { shelf in
                Text("Its \(shelf.books.count) books move to Not on shelf with their records, and its \(shelf.photos.count) photos are removed. The empty shelf stays, ready to scan again.")
            }
            .confirmationDialog("Delete this shelf?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { shelf in
                Button("Delete shelf \(shelf.label)", role: .destructive) { deleteShelf(shelf, context: context, router: router) }
            } message: { shelf in
                Text(deleteShelfMessage(shelf))
            }
            .alert("Can't change this shelf", isPresented: Binding(get: { refusal != nil }, set: { if !$0 { refusal = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(refusal ?? "") }
        }
    }

    private func ask(clear shelf: Shelf) {
        if let reason = shelfEditBlockedReason(shelf, queue: queue, deleting: false) { refusal = reason } else { clearing = shelf }
    }

    private func ask(delete shelf: Shelf) {
        if let reason = shelfEditBlockedReason(shelf, queue: queue, deleting: true) { refusal = reason } else { deleting = shelf }
    }

    private func shelfRow(_ shelf: Shelf, width: CGFloat, layout: BookcaseLayout, shelfHeight: CGFloat) -> some View {
        let books = shelf.orderedBooks

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("SHELF \(shelf.number)").font(Theme.mono(10, weight: .black)).foregroundStyle(Theme.inkMuted)
                if !books.isEmpty {
                    Text("\(books.count) books · \(books.filter(\.verified).count) confirmed")
                        .font(Theme.mono(10)).foregroundStyle(Theme.inkMuted)
                }
                Spacer()
                Menu {
                    if !books.isEmpty {
                        Button { dismiss(); router.reviewShelf = shelf } label: { Label("Review one by one", systemImage: "checkmark.circle") }
                        Button { dismiss(); router.scan(shelf) } label: { Label("Check for changes…", systemImage: "arrow.triangle.2.circlepath.camera") }
                    }
                    Button { editingContents = shelf } label: { Label("Shelf holds something else…", systemImage: "square.dashed") }
                    Divider()
                    if !books.isEmpty || !shelf.photos.isEmpty || shelf.holdsNonBooks {
                        Button(role: .destructive) { ask(clear: shelf) } label: { Label("Clear shelf…", systemImage: "eraser") }
                    }
                    Button(role: .destructive) { ask(delete: shelf) } label: { Label("Delete shelf…", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis.circle").foregroundStyle(Theme.inkMuted)
                }
            }
            ZStack(alignment: .bottomLeading) {
                Rectangle().fill(Color.black.opacity(0.45))
                if shelf.holdsNonBooks {
                    NonBookShelfFill(note: shelf.contentsNote, objects: shelf.drawnObjects)
                } else if books.isEmpty {
                    Text("not scanned").font(Theme.mono(11)).foregroundStyle(Theme.inkMuted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                ForEach(layout.spines(on: shelf)) { placed in
                    let b = placed.book
                    let frame = placed.frame(shelfWidth: width, shelfHeight: shelfHeight)
                    SpineSwatch(colorHex: b.colorHex, accentHex: b.accentColorHex,
                                title: b.shortTitle, author: b.authorSurname,
                                width: frame.width, height: frame.height)
                        .overlay(alignment: .top) {
                            if b.verified { Circle().fill(.green).frame(width: 5, height: 5).padding(.top, 3) }
                        }
                        .onTapGesture { inspected = b }
                        .offset(x: frame.minX)
                }
            }
            .frame(width: width, height: shelfHeight)
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.wood).frame(height: 6).offset(y: 6) }
            .padding(.bottom, 14)
        }
    }
}

/// Explains what deleting a shelf does, including how the shelves below it are renumbered.
@MainActor
func deleteShelfMessage(_ shelf: Shelf) -> String {
    let contents = shelf.books.isEmpty ? "The shelf is empty." : "Its \(shelf.books.count) books and photos are removed from the catalog on every device."
    let below = (shelf.bookcase?.shelves ?? []).filter { $0.number > shelf.number }.count
    let renumber = below == 0 ? "" : " The \(below) shelf\(below == 1 ? "" : "s") below move up one number, so their books' addresses change (\(shelf.bookcase?.code ?? "")-\(shelf.number + 1)-01 becomes \(shelf.bookcase?.code ?? "")-\(shelf.number)-01)."
    return contents + renumber
}

/// Hatched fill with a label, for a shelf holding something other than books. When the objects
/// on it were read (and "Draw objects" is on), they are drawn in place instead, like books.
struct NonBookShelfFill: View {
    let note: String
    var objects: [PlacedObject] = []
    var body: some View {
        if objects.isEmpty { hatch } else { drawn }
    }

    private var drawn: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottomLeading) {
                ForEach(objects) { o in
                    let f = o.frame(shelfWidth: geo.size.width, shelfHeight: geo.size.height)
                    ObjectSwatch(colorHex: o.colorHex, label: o.label, round: o.round,
                                 width: f.width, height: f.height)
                        .offset(x: f.minX)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .bottomLeading)
            .overlay(alignment: .topLeading) {
                if geo.size.height >= 30 {
                    Text(note.uppercased())
                        .font(Theme.mono(9, weight: .bold))
                        .foregroundStyle(Theme.inkMuted)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Theme.ground.opacity(0.7), in: Capsule())
                        .padding(4)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(note): \(objects.map(\.label).joined(separator: ", "))")
    }

    private var hatch: some View {
        ZStack {
            Canvas { ctx, size in
                var p = Path()
                var x: CGFloat = -size.height
                while x < size.width {
                    p.move(to: CGPoint(x: x, y: size.height))
                    p.addLine(to: CGPoint(x: x + size.height, y: 0))
                    x += 10
                }
                ctx.stroke(p, with: .color(.white.opacity(0.08)), lineWidth: 1)
            }
            Text(note.uppercased())
                .font(Theme.mono(11, weight: .bold))
                .foregroundStyle(Theme.inkMuted)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Theme.ground.opacity(0.7), in: Capsule())
        }
    }
}

// MARK: - Shelf contents

/// Marks a shelf as holding something other than books, or back to books.
struct ShelfContentsEditor: View {
    let shelf: Shelf
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(Router.self) private var router
    @State private var note = ""
    @State private var removeBooks = true

    private let suggestions = ["Empty", "Records", "Magazines", "Photographs", "Ceramics", "Objects",
                               "Boxes and files", "Plants", "Art", "Games"]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("What's on shelf \(shelf.label)?", text: $note)
                    FlowLayout(spacing: 6) {
                        ForEach(suggestions, id: \.self) { s in
                            Button(s) { note = s }
                                .font(.caption)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(note == s ? Theme.signal : Theme.panelRaised, in: Capsule())
                                .foregroundStyle(note == s ? Color.black : Theme.ink)
                                .buttonStyle(.plain)
                        }
                    }
                } footer: {
                    Text("The shelf appears in the finding aid with this description instead of books.")
                }
                if !shelf.books.isEmpty {
                    Section {
                        Toggle("Move the \(shelf.books.count) cataloged books to Not on shelf", isOn: $removeBooks)
                    }
                }
                if shelf.holdsNonBooks {
                    Section {
                        Button("This shelf holds books again") {
                            shelf.contentsNote = ""; shelf.objects = nil
                            try? context.save()
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("Shelf \(shelf.label)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        shelf.contentsNote = note.trimmingCharacters(in: .whitespaces)
                        if removeBooks {
                            for b in shelf.books {
                                if router.highlighted == b { router.highlighted = nil }
                                b.takeOffShelf()
                            }
                            for p in shelf.photos { context.delete(p) }
                        }
                        shelf.lastScanned = .now
                        try? context.save()
                        dismiss()
                    }
                    .disabled(note.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear { note = shelf.contentsNote }
        }
    }
}
