import SwiftUI
import SwiftData

/// The visual finding aid: every bookcase in the collection drawn as an elevation,
/// with the sought-for book lit up and everything else dimmed. A second mode shows
/// the book in the actual shelf photograph.
struct FindingAidView: View {
    @Environment(Router.self) private var router
    @Environment(\.modelContext) private var context
    @Query(sort: \Bookcase.sortOrder) private var bookcases: [Bookcase]
    @Query(sort: \Room.sortOrder) private var rooms: [Room]
    @Query private var books: [Book]

    @State private var mode: Mode = .plan
    @State private var query = ""
    @State private var zoom: CGFloat = 1
    @State private var inspected: Book?
    @State private var focusToken = 0
    @State private var fitToken = 0
    /// Where the highlighted book's bookcase sits on the canvas, measured after layout.
    @State private var targetFrame: CGRect?
    @State private var wantsFocus = true

    enum Mode: String, CaseIterable, Identifiable { case plan = "Elevation", photo = "Photo"; var id: String { rawValue } }

    private var target: Book? { router.highlighted }
    /// Other copies of the target book, lit up with it (worked out when the target changes).
    @State private var copies: [Book] = []
    private let minZoom: CGFloat = 0.3
    private let maxZoom: CGFloat = 6
    private var effectiveZoom: CGFloat { clampZoom(zoom) }
    private func clampZoom(_ z: CGFloat) -> CGFloat { min(max(z, minZoom), maxZoom) }

    private var matches: [Book] {
        let terms = query.split(separator: " ").map(String.init)
        guard !terms.isEmpty else { return [] }
        return books.filter { b in terms.allSatisfy { b.searchBlob.localizedStandardContains($0) } }
            .sorted { $0.title < $1.title }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                searchBar
                if !matches.isEmpty && !query.isEmpty { resultsStrip }
                if let target {
                    TargetCard(book: target, copies: copies, show: { select($0) }) { router.highlighted = nil }
                }
                Picker("View", selection: $mode) {
                    ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 10)

                if bookcases.isEmpty {
                    ContentUnavailableView("No bookcases yet", systemImage: "books.vertical",
                                           description: Text("Scan a shelf to start building the finding aid."))
                } else if mode == .plan {
                    planView
                } else {
                    PhotoFinder(book: target)
                }
            }
            .background(Theme.ground)
            .onChange(of: router.highlighted, initial: true) { _, t in
                copies = t.map { CopyKey.others(of: $0, in: books).filter { !$0.isOffShelf } } ?? []
            }
            .navigationTitle("Finder")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $inspected) { book in
                NavigationStack { BookDetailView(book: book) }
                    .presentationDetents([.medium, .large])
            }
        }
    }

    // MARK: Search

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.inkMuted)
            TextField("Find a book…", text: $query)
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                .onSubmit { if let first = matches.first { select(first) } }
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.inkMuted) }
            }
        }
        .padding(12)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
        .padding(.top, 8)
    }

    private var resultsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(matches.prefix(25)) { b in
                    Button { select(b) } label: {
                        HStack(spacing: 8) {
                            SpineSwatch(colorHex: b.colorHex, accentHex: b.accentColorHex, title: b.shortTitle,
                                        width: 8, height: 34, minFont: 3)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(b.title).font(.caption.weight(.bold)).lineLimit(1)
                                Text(b.address).font(Theme.mono(10)).foregroundStyle(Theme.signal)
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: 200, alignment: .leading)
                        .background(Theme.panelRaised, in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)
        }
    }

    private func select(_ book: Book) {
        withAnimation(.spring(duration: 0.5)) { router.highlighted = book }
        query = ""
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    // MARK: Elevation

    private var planView: some View {
        ZoomableScrollView(zoom: $zoom, minZoom: minZoom, maxZoom: maxZoom,
                           focusRect: targetFrame, focusToken: focusToken, fitToken: fitToken) { z in
            layoutCanvas(z)
                .padding(.horizontal, 40)
                .padding(.top, 30)
                .padding(.bottom, 30)
                .coordinateSpace(name: "finderCanvas")
                .onPreferenceChange(TargetFrameKey.self) { frame in
                    targetFrame = frame
                    // Center on the bookcase once its position is known.
                    if wantsFocus, frame != nil { wantsFocus = false; focusToken += 1 }
                }
                // The canvas is hosted in UIKit, so pass along what its views read from the environment.
                .environment(router)
                .modelContext(context)
                .tint(Theme.signal)
        }
        .overlay(alignment: .bottomTrailing) { zoomControls(fit: 0) }
        .onAppear {
            LibraryLayout.ensureDefault(context)
            if target == nil { fitToken += 1 } else { wantsFocus = true; focusToken += 1 }
        }
        .onChange(of: router.highlighted) { _, new in
            wantsFocus = new != nil
            if new != nil { focusToken += 1 }
        }
    }

    /// Rooms stacked down the canvas; within each, clusters side by side with wider gaps between
    /// them than between the bookcases of one cluster.
    private func layoutCanvas(_ z: CGFloat) -> some View {
        let unplaced = bookcases.filter { $0.cluster == nil }
        return VStack(alignment: .leading, spacing: 56 * z) {
            ForEach(rooms) { room in
                VStack(alignment: .leading, spacing: 10 * z) {
                    if rooms.count > 1 || !room.name.isEmpty {
                        roomHeader(room, z: z)
                    }
                    HStack(alignment: .bottom, spacing: 72 * z) {
                        ForEach(room.orderedClusters) { cluster in
                            VStack(alignment: .leading, spacing: 6 * z) {
                                if room.clusters.count > 1 || !cluster.name.isEmpty {
                                    Text(cluster.displayName.uppercased())
                                        .font(Theme.mono(11 * min(z, 1.6), weight: .bold))
                                        .tracking(1.2)
                                        .foregroundStyle(Theme.inkMuted)
                                        .padding(.bottom, 4 * z)
                                        .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
                                }
                                HStack(alignment: .bottom, spacing: 26 * z) {
                                    if cluster.bookcases.isEmpty {
                                        Text("empty cluster")
                                            .font(Theme.mono(10 * min(z, 1.5)))
                                            .foregroundStyle(Theme.inkMuted)
                                            .frame(width: 140 * z, height: 120 * z)
                                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1, dash: [4])))
                                    }
                                    ForEach(cluster.orderedBookcases) { bc in elevation(bc, z: z) }
                                }
                            }
                        }
                    }
                }
            }
            if !unplaced.isEmpty {
                HStack(alignment: .bottom, spacing: 26 * z) {
                    ForEach(unplaced) { bc in elevation(bc, z: z) }
                }
            }
        }
    }

    private func roomHeader(_ room: Room, z: CGFloat) -> some View {
        let hot = target?.shelf?.bookcase?.cluster?.room == room
            || copies.contains { $0.shelf?.bookcase?.cluster?.room == room }
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(room.name).font(Theme.display(30 * min(z, 1.6)))
                .foregroundStyle(hot ? Theme.signal : Theme.ink)
            Text("\(room.bookcases.count) bookcase\(room.bookcases.count == 1 ? "" : "s")")
                .font(Theme.mono(11 * min(z, 1.5))).foregroundStyle(Theme.inkMuted)
        }
        .opacity(target != nil && !hot ? 0.45 : 1)
    }

    private func elevation(_ bc: Bookcase, z: CGFloat) -> some View {
        BookcaseElevation(bookcase: bc, target: target,
                          copies: Set(copies.filter { $0.shelf?.bookcase == bc }.map(\.persistentModelID)),
                          zoom: z) { inspected = $0 }
            .background {
                if target?.shelf?.bookcase == bc {
                    GeometryReader { g in
                        Color.clear.preference(key: TargetFrameKey.self, value: g.frame(in: .named("finderCanvas")))
                    }
                }
            }
    }

    private func zoomControls(fit _: CGFloat) -> some View {
        VStack(spacing: 0) {
            Button { zoom = clampZoom(zoom * 1.4) } label: {
                Image(systemName: "plus").frame(width: 44, height: 40)
            }
            Divider().frame(width: 44)
            Button { zoom = clampZoom(zoom / 1.4) } label: {
                Image(systemName: "minus").frame(width: 44, height: 40)
            }
            Divider().frame(width: 44)
            Button { fitToken += 1 } label: {
                Image(systemName: "arrow.down.right.and.arrow.up.left").frame(width: 44, height: 40)
            }
            .accessibilityLabel("Fit all bookcases")
            Divider().frame(width: 44)
            Text("\(Int((effectiveZoom * 100).rounded()))%")
                .font(Theme.mono(10, weight: .bold))
                .foregroundStyle(Theme.inkMuted)
                .frame(width: 44, height: 26)
        }
        .font(.system(size: 15, weight: .bold))
        .foregroundStyle(Theme.ink)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        .padding()
    }
}

// MARK: - Target card

private struct TargetCard: View {
    let book: Book
    var copies: [Book] = []
    var show: (Book) -> Void = { _ in }
    let clear: () -> Void
    @Environment(Router.self) private var router

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            card
            if !copies.isEmpty {
                // Every copy is lit up on the elevation; tap one to go to it.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text("\(copies.count + 1) copies").font(Theme.mono(10, weight: .bold)).foregroundStyle(Theme.signal)
                        ForEach(copies) { c in
                            Button { show(c) } label: { AddressBadge(address: c.address) }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Show the copy at \(c.address)")
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(Theme.signalSoft, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.signal.opacity(0.6)))
        .padding(.horizontal)
        .padding(.top, 8)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var card: some View {
        HStack(spacing: 12) {
            SpineSwatch(colorHex: book.colorHex, accentHex: book.accentColorHex, title: book.shortTitle,
                        width: 14, height: 54, minFont: 3)
            VStack(alignment: .leading, spacing: 4) {
                Text(book.title.isEmpty ? "Unidentified spine" : book.title).font(.headline).lineLimit(1)
                Text(book.addressDescription).font(.caption).foregroundStyle(Theme.inkMuted).lineLimit(2)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 6) {
                AddressBadge(address: book.address)
                if let shelf = book.shelf {
                    Button { router.reviewShelf = shelf } label: {
                        Text("Review shelf").font(.caption2.bold())
                    }
                }
            }
            Button(action: clear) { Image(systemName: "xmark").font(.caption.weight(.bold)).padding(6) }
                .foregroundStyle(Theme.inkMuted)
        }
    }
}

// MARK: - Bookcase elevation

/// One bookcase drawn front-on: carcass, shelves numbered from the top, and every
/// cataloged spine in proportion and in its captured color.
struct BookcaseElevation: View {
    let bookcase: Bookcase
    let target: Book?
    /// Other copies of the target on this bookcase, lit up with it.
    var copies: Set<PersistentIdentifier> = []
    let zoom: CGFloat
    let onTap: (Book) -> Void
    @Environment(Router.self) private var router

    private var caseWidth: CGFloat { 280 * zoom }
    private var containsTarget: Bool { target?.shelf?.bookcase == bookcase }
    private var dimmed: Bool { target != nil && !containsTarget && copies.isEmpty }

    var body: some View {
        // Books sit where they are in the shelf photos; every shelf of the case is drawn the same height.
        let layout = BookcaseLayout(bookcase: bookcase)
        let shelfHeight = layout.shelfHeight(forWidth: caseWidth)
        VStack(alignment: .leading, spacing: 8) {
            header
            VStack(spacing: 0) {
                ForEach(bookcase.orderedShelves) { shelf in
                    shelfRow(shelf, layout: layout, shelfHeight: shelfHeight)
                }
            }
            .padding(.horizontal, 8 * zoom)
            .padding(.top, 8 * zoom)
            .background(Theme.wood.opacity(0.55))
            .overlay(Rectangle().stroke(Theme.wood, lineWidth: 6 * zoom))
            .frame(width: caseWidth + 16 * zoom)
        }
        .opacity(dimmed ? 0.35 : 1)
        .saturation(dimmed ? 0.2 : 1)
        .zIndex(containsTarget ? 1 : 0)
    }

    private var header: some View {
        Button { router.fullBookcase = bookcase } label: { headerLabel }
            .buttonStyle(.plain)
            .accessibilityHint("Shows the whole bookcase with spine titles")
    }

    private var headerLabel: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(bookcase.code)
                .font(Theme.display(26 * min(zoom, 1.4)))
                .lineLimit(1)
                .foregroundStyle(containsTarget ? Theme.signal : Theme.ink)
            VStack(alignment: .leading, spacing: 0) {
                Text(bookcase.name).font(.subheadline.weight(.bold)).lineLimit(1)
            }
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.caption.weight(.bold)).foregroundStyle(Theme.inkMuted)
        }
    }

    private func shelfRow(_ shelf: Shelf, layout: BookcaseLayout, shelfHeight: CGFloat) -> some View {
        let isTargetShelf = target?.shelf == shelf
        let books = shelf.orderedBooks

        return ZStack(alignment: .bottomLeading) {
            // Back of the shelf bay.
            Rectangle().fill(Color.black.opacity(isTargetShelf ? 0.25 : 0.45))
            if shelf.holdsNonBooks {
                NonBookShelfFill(note: shelf.contentsNote, objects: shelf.drawnObjects)
            } else if books.isEmpty {
                Text("shelf \(shelf.number) · not scanned")
                    .font(Theme.mono(10 * min(zoom, 1.3)))
                    .foregroundStyle(Theme.inkMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            ForEach(layout.spines(on: shelf)) { placed in
                let frame = placed.frame(shelfWidth: caseWidth, shelfHeight: shelfHeight)
                spine(placed.book, size: frame.size)
                    .offset(x: frame.minX)
            }
        }
        .frame(width: caseWidth, height: shelfHeight)
        .overlay(alignment: .leading) {
            // Shelf number tab on the left edge.
            Text("\(shelf.number)")
                .font(Theme.mono(10 * min(zoom, 1.5), weight: .black))
                .padding(.horizontal, 4).padding(.vertical, 2)
                .background(isTargetShelf ? Theme.signal : Theme.wood)
                .foregroundStyle(isTargetShelf ? .black : Theme.inkMuted)
                .offset(x: -(14 * zoom + 10))
        }
        .overlay(alignment: .bottom) {
            // The shelf board.
            Rectangle().fill(isTargetShelf ? Theme.signal : Theme.wood).frame(height: 5 * zoom).offset(y: 5 * zoom)
        }
        .padding(.bottom, 8 * zoom)
        .zIndex(isTargetShelf ? 1 : 0)
    }

    private func spine(_ book: Book, size: CGSize) -> some View {
        let isTarget = target == book
        let isCopy = copies.contains(book.persistentModelID)
        let othersDim = target != nil && !isTarget && !isCopy

        return SpineSwatch(colorHex: book.colorHex, accentHex: book.accentColorHex,
                           title: book.shortTitle, author: zoom > 1.8 ? book.authorSurname : "",
                           width: size.width, height: size.height, minFont: 3)
            .saturation(othersDim ? 0.15 : 1)
            .opacity(othersDim ? 0.45 : 1)
            .overlay { if isTarget { PulseRing() } else if isCopy { Rectangle().stroke(Theme.signal, lineWidth: 2) } }
            .overlay(alignment: .top) { if isTarget { LocationFlag(book: book).offset(y: -58) } }
            .scaleEffect(isTarget ? 1.12 : 1, anchor: .bottom)
            .shadow(color: isTarget ? Theme.signal.opacity(0.9) : isCopy ? Theme.signal.opacity(0.5) : .clear,
                    radius: isTarget ? 10 : isCopy ? 6 : 0)
            .zIndex(isTarget ? 2 : 0)
            .contentShape(Rectangle())
            .onTapGesture { onTap(book) }
            .accessibilityLabel("\(book.title), \(book.address)")
    }
}

/// An animated outline that draws the eye to the target spine.
private struct PulseRing: View {
    @State private var on = false
    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .stroke(Theme.signal, lineWidth: 3)
            .padding(-4)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Theme.signal.opacity(on ? 0 : 0.8), lineWidth: 2)
                    .padding(on ? -14 : -4)
            )
            .onAppear { withAnimation(.easeOut(duration: 1.2).repeatForever(autoreverses: false)) { on = true } }
    }
}

/// The marker flag above the target: address plus a leader line down to the spine.
private struct LocationFlag: View {
    let book: Book
    var body: some View {
        VStack(spacing: 0) {
            Text(book.address)
                .font(Theme.mono(12, weight: .black))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Theme.signal, in: RoundedRectangle(cornerRadius: 5))
                .foregroundStyle(.black)
                .fixedSize()
            Rectangle().fill(Theme.signal).frame(width: 2, height: 22)
            Image(systemName: "arrowtriangle.down.fill").font(.system(size: 10)).foregroundStyle(Theme.signal).offset(y: -3)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Photo finder

/// The book shown in the actual shelf photograph: everything else darkened, the spine outlined.
struct PhotoFinder: View {
    let book: Book?
    @State private var pulse = false

    var body: some View {
        if let book, let photo = book.photo, let ui = UIImage(data: photo.imageData) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    let aspect = ui.size.width / max(ui.size.height, 1)
                    Image(uiImage: ui)
                        .resizable()
                        .aspectRatio(aspect, contentMode: .fit)
                        .frame(height: 420)
                        .overlay {
                            GeometryReader { geo in
                                let r = CGRect(x: book.box.minX * geo.size.width, y: book.box.minY * geo.size.height,
                                               width: book.box.width * geo.size.width, height: book.box.height * geo.size.height)
                                    .insetBy(dx: -4, dy: -4)
                                ZStack {
                                    // Dim everything except the spine.
                                    Path { p in
                                        p.addRect(CGRect(origin: .zero, size: geo.size))
                                        p.addRoundedRect(in: r, cornerSize: CGSize(width: 4, height: 4))
                                    }
                                    .fill(Color.black.opacity(0.72), style: FillStyle(eoFill: true))

                                    RoundedRectangle(cornerRadius: 4)
                                        .stroke(Theme.signal, lineWidth: 3)
                                        .frame(width: r.width, height: r.height)
                                        .position(x: r.midX, y: r.midY)
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(Theme.signal.opacity(pulse ? 0 : 0.9), lineWidth: 2)
                                        .frame(width: r.width + (pulse ? 28 : 0), height: r.height + (pulse ? 28 : 0))
                                        .position(x: r.midX, y: r.midY)
                                    Color.clear.frame(width: 1, height: 1).position(x: r.midX, y: r.midY).id("target")
                                }
                            }
                        }
                }
                .onAppear {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        withAnimation { proxy.scrollTo("target", anchor: .center) }
                    }
                    withAnimation(.easeOut(duration: 1.2).repeatForever(autoreverses: false)) { pulse = true }
                }
            }
            VStack(spacing: 6) {
                AddressBadge(address: book.address, large: true)
                Text(book.addressDescription).font(.footnote).foregroundStyle(Theme.inkMuted).multilineTextAlignment(.center)
                if let shelf = book.shelf, shelf.photos.count > 1 {
                    Text("Photo \(photo.order + 1) of \(shelf.photos.count) for this shelf")
                        .font(Theme.mono(10)).foregroundStyle(Theme.inkMuted)
                }
            }
            .padding()
            Spacer()
        } else {
            ContentUnavailableView(book == nil ? "Search for a book" : "No photo for this book",
                                   systemImage: "photo",
                                   description: Text(book == nil
                                                     ? "Find a book above to see it in its shelf photograph."
                                                     : "This book was added without a shelf photograph."))
        }
    }
}

/// Reports where the highlighted book's bookcase is drawn on the Finder canvas.
private struct TargetFrameKey: PreferenceKey {
    static var defaultValue: CGRect? = nil
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) { value = nextValue() ?? value }
}
