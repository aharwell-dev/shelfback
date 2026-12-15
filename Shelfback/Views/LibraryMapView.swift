import SwiftUI
import SwiftData
import Combine

// MARK: - Library map

/// The Library tab: a map of the open library, room by room. Each room shows its clusters of
/// bookcases as small front-on drawings; tapping a cluster isolates it, drawn larger, and tapping a
/// bookcase there isolates the case with a plain-language synopsis of what it holds.
@MainActor
struct LibraryMapView: View {
    @Environment(Router.self) private var router
    @Environment(LibraryManager.self) private var libraries
    @Query(sort: \Room.sortOrder) private var rooms: [Room]
    @Query(sort: \Bookcase.sortOrder) private var bookcases: [Bookcase]

    /// Drawings of every bookcase, rebuilt when the library is saved rather than on every render.
    @State private var sketches: [PersistentIdentifier: CaseSketch] = [:]
    /// Bumped on each rebuild, so an isolated case refreshes its synopsis when its contents change.
    @State private var version = 0
    @State private var stale = true
    /// The room the map is narrowed to, if any.
    @State private var focusedRoom: Room?
    @State private var focusedCluster: Cluster?
    @State private var focusedCase: Bookcase?
    @State private var newLibrary = false
    @State private var managingLibraries = false

    private var activeRoom: Room? { live(focusedRoom) }
    private var activeCluster: Cluster? { live(focusedCluster) }
    private var activeCase: Bookcase? { live(focusedCase) }
    private var isFocused: Bool { activeCluster != nil || activeCase != nil }

    /// A model that is still in the library (not deleted by an edit or a sync meanwhile).
    private func live<T: PersistentModel>(_ model: T?) -> T? {
        guard let model, model.modelContext != nil, !model.isDeleted else { return nil }
        return model
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ZStack {
                    Theme.ground.ignoresSafeArea()
                    map
                        .accessibilityHidden(isFocused)
                    if isFocused {
                        Color.black.opacity(0.78)
                            .ignoresSafeArea()
                            .accessibilityHidden(true)
                            .transition(.opacity)
                            .zIndex(1)
                    }
                    if let bookcase = activeCase {
                        FocusContainer(minHeight: geo.size.height, onBackground: { back() }) {
                            CaseFocusPanel(bookcase: bookcase, width: geo.size.width - 32,
                                           version: version, libraryID: libraries.currentID)
                        }
                        .id(bookcase.persistentModelID)
                        .transition(.scale(scale: 0.92).combined(with: .opacity))
                        .zIndex(3)
                    } else if let cluster = activeCluster {
                        FocusContainer(minHeight: geo.size.height, onBackground: { back() }) {
                            ClusterFocusPanel(cluster: cluster, sketches: sketches, width: geo.size.width - 32,
                                              openRoom: { cluster.room.map { focus(room: $0) } }) { bookcase in
                                focus(bookcase: bookcase)
                            }
                        }
                        .id(cluster.persistentModelID)
                        .transition(.scale(scale: 0.9).combined(with: .opacity))
                        .zIndex(2)
                    }
                }
            }
            .navigationTitle("Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if isFocused || activeRoom != nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { back() } label: {
                            Label("Back", systemImage: "chevron.left").labelStyle(.titleAndIcon)
                        }
                    }
                }
            }
            .navigationDestination(isPresented: $managingLibraries) { LibrariesView() }
            .newLibraryPrompt(isPresented: $newLibrary)
        }
        .onAppear { if stale || sketches.isEmpty { rebuild() } }
        .onChange(of: bookcases.count) { _, _ in rebuild() }
        .onChange(of: router.tab) { _, tab in
            // Redraw after the tab has switched, so the switch itself stays quick; the last
            // drawings show meanwhile.
            if tab == .library && stale {
                Task {
                    try? await Task.sleep(for: .milliseconds(350))
                    if stale && router.tab == .library { rebuild() }
                }
            }
        }
        // Edits, scans and syncs all save the library; redraw shortly after, or on return to this tab.
        .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave)
            .debounce(for: .milliseconds(400), scheduler: DispatchQueue.main)) { _ in
            if router.tab == .library { rebuild() } else { stale = true }
        }
    }

    // MARK: Navigation

    private func focus(cluster: Cluster) {
        withAnimation(.spring(duration: 0.4)) {
            focusedCase = nil
            focusedCluster = cluster
        }
        if let room = cluster.room { router.currentRoom = room }
    }

    private func focus(room: Room) {
        withAnimation(.spring(duration: 0.4)) {
            focusedCase = nil
            focusedCluster = nil
            focusedRoom = room
        }
        router.currentRoom = room
    }

    private func focus(bookcase: Bookcase) {
        withAnimation(.spring(duration: 0.4)) { focusedCase = bookcase }
        if let room = bookcase.cluster?.room { router.currentRoom = room }
    }

    /// One level up: from a case to its cluster, from a cluster to the map (or the room it was
    /// opened from), from a room to the whole library.
    private func back() {
        withAnimation(.spring(duration: 0.35)) {
            if activeCase != nil && activeCluster != nil {
                focusedCase = nil
            } else if activeCase != nil || activeCluster != nil {
                focusedCase = nil
                focusedCluster = nil
            } else {
                focusedRoom = nil
            }
        }
        router.currentRoom = activeRoom ?? activeCluster?.room ?? activeCase?.cluster?.room
    }

    // MARK: Drawings

    private func rebuild() {
        var next: [PersistentIdentifier: CaseSketch] = [:]
        for bookcase in bookcases { next[bookcase.persistentModelID] = CaseSketch.build(bookcase) }
        sketches = next
        version &+= 1
        stale = false
    }

    private func sketch(for bookcase: Bookcase) -> CaseSketch {
        sketches[bookcase.persistentModelID] ?? CaseSketch.placeholder(bookcase)
    }

    private func bookCount(_ cases: [Bookcase]) -> Int {
        cases.reduce(0) { $0 + sketch(for: $1).bookCount }
    }

    // MARK: Map

    private var map: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                header
                if bookcases.isEmpty {
                    emptyState
                } else {
                    if let room = activeRoom {
                        roomSection(room)
                    } else {
                        ForEach(rooms) { room in roomSection(room) }
                        let unplaced = bookcases.filter { $0.cluster == nil }
                        if !unplaced.isEmpty { unplacedSection(unplaced) }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 40)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The library selector and a one-line summary.
    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Menu {
                LibraryMenuItems(libraries: libraries, creating: $newLibrary, managing: $managingLibraries)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(libraries.current.name)
                        .font(Theme.display(36))
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 17, weight: .heavy))
                        .foregroundStyle(Theme.signal)
                }
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Library: \(libraries.current.name)")
            .accessibilityHint("Choose another library, or add or manage libraries")
            Text(summary)
                .font(Theme.mono(12))
                .foregroundStyle(Theme.inkMuted)
        }
    }

    private var summary: String {
        [countPhrase(rooms.count, "room"),
         countPhrase(bookcases.count, "bookcase"),
         countPhrase(bookCount(bookcases), "book")].joined(separator: " · ")
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            Image(systemName: "map")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Theme.signal)
            Text("No bookcases yet").font(Theme.display(28))
            Text("Add a bookcase and scan its first shelf. Your rooms, clusters and bookcases will appear here as a map of the library.")
                .multilineTextAlignment(.center)
                .foregroundStyle(Theme.inkMuted)
                .padding(.horizontal, 10)
            Button("Add a bookcase and scan") { router.tab = .scan }
                .buttonStyle(SignalButtonStyle())
                .padding(.horizontal, 30)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 50)
    }

    private func roomSection(_ room: Room) -> some View {
        let cases = room.bookcases
        let counts: String = cases.isEmpty ? "empty" : "\(countPhrase(cases.count, "bookcase")) · \(countPhrase(bookCount(cases), "book"))"
        let isolated = activeRoom == room
        return VStack(alignment: .leading, spacing: 12) {
            Button { if !isolated { focus(room: room) } } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(room.name.isEmpty ? "Room" : room.name)
                        .font(Theme.display(isolated ? 40 : 28))
                        .foregroundStyle(Theme.ink)
                    Text(counts)
                        .font(Theme.mono(11))
                        .foregroundStyle(Theme.inkMuted)
                    if !isolated {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .heavy))
                            .foregroundStyle(Theme.signal)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .allowsHitTesting(!isolated)
            .accessibilityHint(isolated ? "" : "Shows this room on its own")
            if cases.isEmpty {
                Text("No bookcases in this room yet")
                    .font(Theme.mono(11))
                    .foregroundStyle(Theme.inkMuted.opacity(0.7))
                    .frame(maxWidth: .infinity, minHeight: 70)
                    .overlay(RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1, dash: [5])))
            } else {
                FlowLayout(spacing: 14) {
                    ForEach(room.orderedClusters) { cluster in clusterCard(cluster) }
                }
            }
        }
    }

    /// Width of each miniature case, so a cluster's card stays within the screen.
    /// Larger when a single room is shown.
    private func thumbnailWidth(count: Int) -> CGFloat {
        activeRoom == nil ? max(22, min(54, 280 / CGFloat(max(count, 1)) - 4))
                          : max(30, min(90, 330 / CGFloat(max(count, 1)) - 4))
    }

    private func clusterCard(_ cluster: Cluster) -> some View {
        let cases = cluster.orderedBookcases
        let caseWidth = thumbnailWidth(count: cases.count)
        let rowWidth = CGFloat(cases.count) * caseWidth + CGFloat(max(cases.count - 1, 0)) * 4
        let books = bookCount(cases)
        let counts: String = cases.isEmpty ? "no bookcases" : "\(countPhrase(cases.count, "case")) · \(countPhrase(books, "book"))"
        return Button { focus(cluster: cluster) } label: {
            VStack(alignment: .leading, spacing: 8) {
                if cases.isEmpty {
                    Text("empty")
                        .font(Theme.mono(10))
                        .foregroundStyle(Theme.inkMuted)
                        .frame(width: 90, height: 70)
                        .overlay(RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1, dash: [4])))
                } else {
                    HStack(alignment: .bottom, spacing: 4) {
                        ForEach(cases) { bookcase in
                            VStack(spacing: 3) {
                                Text(bookcase.code)
                                    .font(Theme.mono(10, weight: .bold))
                                    .foregroundStyle(Theme.inkMuted)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.5)
                                    .frame(width: caseWidth)
                                CaseSketchView(sketch: sketch(for: bookcase), width: caseWidth, style: .thumbnail)
                            }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(cluster.displayName.uppercased())
                        .font(Theme.mono(10, weight: .bold))
                        .tracking(1.2)
                        .foregroundStyle(Theme.ink)
                        .lineLimit(1)
                    Text(counts)
                        .font(Theme.mono(9))
                        .foregroundStyle(Theme.inkMuted)
                        .lineLimit(1)
                }
                .frame(width: max(rowWidth, 90), alignment: .leading)
            }
            .padding(12)
            .background(Theme.panel, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.line))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(MapPressStyle())
        .disabled(cases.isEmpty)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(cluster.displayName), \(counts)")
        .accessibilityHint(cases.isEmpty ? String() : String("Shows this group of bookcases larger"))
        .accessibilityAddTraits(.isButton)
    }

    /// Bookcases not yet placed in a room (normally none: every case is given a cluster at launch).
    private func unplacedSection(_ cases: [Bookcase]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Not in a room").font(Theme.display(28)).foregroundStyle(Theme.ink)
            FlowLayout(spacing: 10) {
                ForEach(cases) { bookcase in
                    Button { focus(bookcase: bookcase) } label: {
                        VStack(spacing: 3) {
                            Text(bookcase.code).font(Theme.mono(10, weight: .bold)).foregroundStyle(Theme.inkMuted).lineLimit(1).minimumScaleFactor(0.6)
                            CaseSketchView(sketch: sketch(for: bookcase), width: 54, style: .thumbnail)
                        }
                        .padding(10)
                        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(MapPressStyle())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Bookcase \(bookcase.code), \(countPhrase(sketch(for: bookcase).bookCount, "book"))")
                    .accessibilityHint("Shows this bookcase and what it holds")
                    .accessibilityAddTraits(.isButton)
                }
            }
        }
    }
}

// MARK: - Focus container

/// Scrolls an isolated cluster or case over the dimmed map. Tapping anywhere outside the panel
/// goes back a level.
private struct FocusContainer<Content: View>: View {
    let minHeight: CGFloat
    let onBackground: () -> Void
    let content: () -> Content

    init(minHeight: CGFloat, onBackground: @escaping () -> Void, @ViewBuilder content: @escaping () -> Content) {
        self.minHeight = minHeight
        self.onBackground = onBackground
        self.content = content
    }

    var body: some View {
        ScrollView {
            content()
                // Taps on the panel itself stay there.
                .contentShape(Rectangle())
                .onTapGesture {}
                .padding(16)
                .frame(maxWidth: .infinity, minHeight: minHeight)
                .contentShape(Rectangle())
                .onTapGesture(perform: onBackground)
        }
        .accessibilityAction(.escape, onBackground)
    }
}

private struct MapPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.spring(duration: 0.2), value: configuration.isPressed)
    }
}

// MARK: - Isolated cluster

@MainActor
private struct ClusterFocusPanel: View {
    let cluster: Cluster
    let sketches: [PersistentIdentifier: CaseSketch]
    /// Width available to the panel.
    let width: CGFloat
    var openRoom: () -> Void = {}
    let open: (Bookcase) -> Void

    private func sketch(for bookcase: Bookcase) -> CaseSketch {
        sketches[bookcase.persistentModelID] ?? CaseSketch.placeholder(bookcase)
    }

    var body: some View {
        let cases = cluster.orderedBookcases
        let n = CGFloat(max(cases.count, 1))
        let caseWidth = min(max((width - 32 - 14 * (n - 1)) / n, 120), 240)
        let books = cases.reduce(0) { $0 + sketch(for: $1).bookCount }
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 6) {
                Button { openRoom() } label: {
                    Text(cluster.room?.name ?? "Room").foregroundStyle(Theme.signal)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows this room")
                Text("›").foregroundStyle(Theme.inkMuted)
                Text(cluster.displayName).foregroundStyle(Theme.ink)
            }
            .font(Theme.mono(11, weight: .bold))
            .lineLimit(1)
            HStack(alignment: .firstTextBaseline) {
                Text(cluster.displayName).font(Theme.display(32)).foregroundStyle(Theme.ink)
                Spacer(minLength: 8)
                Text("\(countPhrase(cases.count, "case")) · \(countPhrase(books, "book"))")
                    .font(Theme.mono(11))
                    .foregroundStyle(Theme.inkMuted)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .bottom, spacing: 14) {
                    ForEach(cases) { bookcase in
                        let drawing = sketch(for: bookcase)
                        Button { open(bookcase) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(bookcase.code).font(Theme.display(22)).foregroundStyle(Theme.ink).lineLimit(1).fixedSize()
                                    Text(bookcase.name)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Theme.inkMuted)
                                        .lineLimit(1)
                                }
                                .frame(width: caseWidth, alignment: .leading)
                                CaseSketchView(sketch: drawing, width: caseWidth, style: .large)
                                Text("\(countPhrase(drawing.shelves.count, "shelf", "shelves")) · \(countPhrase(drawing.bookCount, "book"))")
                                    .font(Theme.mono(10))
                                    .foregroundStyle(Theme.inkMuted)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(MapPressStyle())
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Bookcase \(bookcase.code), \(bookcase.name), \(countPhrase(drawing.shelves.count, "shelf", "shelves")), \(countPhrase(drawing.bookCount, "book"))")
                        .accessibilityHint("Shows this bookcase and what it holds")
                        .accessibilityAddTraits(.isButton)
                    }
                }
            }
            Text("Tap a bookcase to see what it holds.")
                .font(.footnote)
                .foregroundStyle(Theme.inkMuted)
        }
        .padding(16)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Theme.line))
    }
}

// MARK: - Isolated case

@MainActor
private struct CaseFocusPanel: View {
    let bookcase: Bookcase
    /// Width available to the panel.
    let width: CGFloat
    let version: Int
    let libraryID: String
    @Environment(Router.self) private var router
    @State private var synopsis = ""
    @State private var described: String?
    @State private var describing = false
    @State private var canDescribe = false
    @State private var inspected: Book?

    private struct Trigger: Hashable {
        let id: PersistentIdentifier
        let version: Int
    }

    private var breadcrumb: String {
        let room = bookcase.cluster?.room?.name ?? bookcase.roomName
        var parts: [String] = []
        if !room.isEmpty { parts.append(room) }
        if let cluster = bookcase.cluster { parts.append(cluster.displayName) }
        parts.append(bookcase.code)
        return parts.joined(separator: "  ›  ")
    }

    var body: some View {
        // Panel padding (16 each side), the case's own padding (8 each side) and the shelf-number gutter.
        let inner = max(width - 32 - 16 - 22, 60)
        let layout = BookcaseLayout(bookcase: bookcase)
        let shelfHeight = layout.shelfHeight(forWidth: inner)
        VStack(alignment: .leading, spacing: 16) {
            Text(breadcrumb)
                .font(Theme.mono(11, weight: .bold))
                .foregroundStyle(Theme.inkMuted)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(bookcase.code).font(Theme.display(34)).foregroundStyle(Theme.signal).lineLimit(1).minimumScaleFactor(0.6)
                VStack(alignment: .leading, spacing: 2) {
                    Text(bookcase.name).font(.headline).foregroundStyle(Theme.ink).lineLimit(2)
                    Text("\(countPhrase(bookcase.shelves.count, "shelf", "shelves")) · \(countPhrase(bookcase.bookCount, "book"))")
                        .font(Theme.mono(11))
                        .foregroundStyle(Theme.inkMuted)
                }
                Spacer(minLength: 0)
            }
            elevation(layout: layout, inner: inner, shelfHeight: shelfHeight)
            synopsisPanel
            Button { router.fullBookcase = bookcase } label: {
                Label("Open full bookcase", systemImage: "arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(SignalButtonStyle())
            shelfList
        }
        .padding(16)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Theme.line))
        .task(id: Trigger(id: bookcase.persistentModelID, version: version)) { await loadSynopsis() }
        .sheet(item: $inspected) { book in
            NavigationStack { BookDetailView(book: book) }
                .presentationDetents([.medium, .large])
        }
    }

    /// The case drawn large: books where they stand in the shelf photos, titled where they fit.
    private func elevation(layout: BookcaseLayout, inner: CGFloat, shelfHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            ForEach(bookcase.orderedShelves) { shelf in
                HStack(spacing: 6) {
                    Text("\(shelf.number)")
                        .font(Theme.mono(10, weight: .black))
                        .foregroundStyle(Theme.inkMuted)
                        .frame(width: 16)
                    ZStack(alignment: .bottomLeading) {
                        Rectangle().fill(Color.black.opacity(0.45))
                        if shelf.holdsNonBooks {
                            NonBookShelfFill(note: shelf.contentsNote, objects: shelf.drawnObjects)
                        } else if shelf.books.isEmpty {
                            Text("not scanned")
                                .font(Theme.mono(10))
                                .foregroundStyle(Theme.inkMuted)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        ForEach(layout.spines(on: shelf)) { placed in
                            let frame = placed.frame(shelfWidth: inner, shelfHeight: shelfHeight)
                            SpineSwatch(colorHex: placed.book.colorHex, accentHex: placed.book.accentColorHex,
                                        title: placed.book.shortTitle, author: placed.book.authorSurname,
                                        width: frame.width, height: frame.height)
                                .onTapGesture { inspected = placed.book }
                                .offset(x: frame.minX)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(spineLabel(placed.book))
                                .accessibilityAddTraits(.isButton)
                        }
                    }
                    .frame(width: inner, height: shelfHeight)
                    .clipped()
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(Theme.wood).frame(height: 4).offset(y: 4)
                    }
                }
                .padding(.bottom, 6)
            }
        }
        .padding(8)
        .background(Theme.wood.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
    }

    private func spineLabel(_ book: Book) -> String {
        "\(book.title.isEmpty ? "Unidentified spine" : book.title), \(book.address)"
    }

    private var synopsisPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "What's here")
            if let described {
                Text(described)
                    .font(.body)
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(synopsis)
                    .font(.footnote)
                    .foregroundStyle(Theme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(synopsis)
                    .font(.body)
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
                if describing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Writing a fuller description…")
                            .font(.caption)
                            .foregroundStyle(Theme.inkMuted)
                    }
                } else if canDescribe {
                    Button {
                        Task { await describe() }
                    } label: {
                        Label("Describe with Claude", systemImage: "sparkles").font(.caption.weight(.bold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(Theme.signal)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.panelRaised, in: RoundedRectangle(cornerRadius: 14))
    }

    private var shelfList: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionLabel(text: "Shelves").padding(.bottom, 6)
            ForEach(bookcase.orderedShelves) { shelf in
                HStack(spacing: 10) {
                    Text("Shelf \(shelf.number)")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                    Text(status(of: shelf))
                        .font(.caption)
                        .foregroundStyle(Theme.inkMuted)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if !shelf.books.isEmpty {
                        Button { router.reviewShelf = shelf } label: {
                            Label("Review", systemImage: "checkmark.circle").font(.caption.weight(.bold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(Theme.signal)
                        .accessibilityLabel("Review shelf \(shelf.number)")
                    }
                }
                .padding(.vertical, 8)
                Rectangle().fill(Theme.line).frame(height: 1)
            }
        }
    }

    private func status(of shelf: Shelf) -> String {
        if shelf.holdsNonBooks { return shelf.contentsNote }
        let books = shelf.books
        if books.isEmpty { return "not scanned" }
        return "\(countPhrase(books.count, "book")) · \(books.filter(\.verified).count) confirmed"
    }

    /// The on-device synopsis at once, and Claude's description when one is cached for the case's
    /// current contents. A new description is asked for only when the owner taps Describe.
    private func loadSynopsis() async {
        synopsis = CaseSynopsis.plain(bookcase)
        let request = CaseSynopsis.request(for: bookcase, libraryID: libraryID)
        let store = CaseSynopsisStore.shared
        describing = false
        if let cached = store.cached(request.key) {
            described = cached
            canDescribe = false
            return
        }
        described = nil
        canDescribe = request.worthAsking && !AppSettings.apiKey.isEmpty
    }

    private func describe() async {
        let request = CaseSynopsis.request(for: bookcase, libraryID: libraryID)
        let store = CaseSynopsisStore.shared
        store.forgetFailure(request.key)
        describing = true
        let text = await store.describe(key: request.key, prompt: request.prompt)
        // The panel may show another case, or changed contents, by now.
        guard CaseSynopsis.request(for: bookcase, libraryID: libraryID).key == request.key else { return }
        describing = false
        if let text { described = text; canDescribe = false }
    }
}

// MARK: - Case drawing

/// What the map draws for one bookcase, worked out once per rebuild: per shelf, each book's
/// place, width and height as in the shelf photos, and its color.
struct CaseSketch {
    struct Bar {
        let x: CGFloat
        let width: CGFloat
        let height: CGFloat
        let color: Color
        /// Objects only: drawn with rounded corners.
        var round = false
    }

    struct Row {
        let number: Int
        let note: String
        let bars: [Bar]
        /// Objects on a shelf that holds no books, drawn in place of the hatch.
        var objects: [Bar] = []
    }

    /// Drawn shelf height as a fraction of the shelf's inner width.
    let heightRatio: CGFloat
    let shelves: [Row]
    let bookCount: Int

    init(heightRatio: CGFloat, shelves: [Row], bookCount: Int) {
        self.heightRatio = heightRatio
        self.shelves = shelves
        self.bookCount = bookCount
    }

    static func build(_ bookcase: Bookcase) -> CaseSketch {
        let layout = BookcaseLayout(bookcase: bookcase)
        var count = 0
        let rows = bookcase.orderedShelves.map { shelf -> Row in
            let bars = layout.spines(on: shelf).map { placed in
                Bar(x: placed.x, width: placed.width, height: placed.height,
                    color: Color(hex: placed.book.colorHex, fallback: Theme.panelRaised))
            }
            count += bars.count
            let objects = shelf.drawnObjects.map { o in
                Bar(x: o.x, width: o.width, height: o.height,
                    color: Color(hex: o.colorHex, fallback: Theme.panelRaised), round: o.round)
            }
            return Row(number: shelf.number, note: shelf.contentsNote, bars: bars, objects: objects)
        }
        return CaseSketch(heightRatio: layout.heightRatio, shelves: rows, bookCount: count)
    }

    /// Shelves without books, shown for the moment before the drawings are built.
    static func placeholder(_ bookcase: Bookcase) -> CaseSketch {
        CaseSketch(heightRatio: 0.28,
                   shelves: bookcase.orderedShelves.map { Row(number: $0.number, note: $0.contentsNote, bars: []) },
                   bookCount: bookcase.bookCount)
    }
}

/// A bookcase drawn front-on: carcass, shelf bays, books as colored bars in proportion and in
/// place; shelves holding something else hatched; unscanned shelves left empty.
struct CaseSketchView: View {
    enum Style { case thumbnail, large }

    let sketch: CaseSketch
    let width: CGFloat
    let style: Style

    private var gutter: CGFloat { style == .large ? 16 : 0 }
    private var side: CGFloat { style == .large ? 6 : 2.5 }
    private var board: CGFloat { style == .large ? 4 : 1.5 }
    private var inner: CGFloat { max(width - gutter - side * 2, 4) }
    private var shelfHeight: CGFloat { inner * sketch.heightRatio }
    private var height: CGFloat {
        side * 2 + CGFloat(max(sketch.shelves.count, 1)) * (shelfHeight + board)
    }

    var body: some View {
        Canvas { context, _ in
            draw(in: &context)
        }
        .frame(width: width, height: height)
        .accessibilityHidden(true)
    }

    private func draw(in context: inout GraphicsContext) {
        let large = style == .large
        context.fill(Path(CGRect(x: gutter, y: 0, width: width - gutter, height: height)), with: .color(Theme.wood))
        let minWidth: CGFloat = large ? 1.5 : 0.6
        for (i, row) in sketch.shelves.enumerated() {
            let y = side + CGFloat(i) * (shelfHeight + board)
            let bay = CGRect(x: gutter + side, y: y, width: inner, height: shelfHeight)
            context.fill(Path(bay), with: .color(Color.black.opacity(0.55)))

            if !row.objects.isEmpty {
                for o in row.objects {
                    let h = o.height * shelfHeight
                    let rect = CGRect(x: bay.minX + o.x * inner, y: bay.maxY - h,
                                      width: max(o.width * inner, minWidth * 2), height: h)
                    let r = o.round ? min(rect.width, rect.height) * 0.4 : 0
                    context.fill(Path(roundedRect: rect, cornerRadius: r), with: .color(o.color))
                }
            } else if !row.note.isEmpty {
                var hatch = Path()
                let step: CGFloat = large ? 8 : 4
                var x = bay.minX - bay.height
                while x < bay.maxX {
                    hatch.move(to: CGPoint(x: x, y: bay.maxY))
                    hatch.addLine(to: CGPoint(x: x + bay.height, y: bay.minY))
                    x += step
                }
                context.drawLayer { layer in
                    layer.clip(to: Path(bay))
                    layer.stroke(hatch, with: .color(Color.white.opacity(0.14)), lineWidth: large ? 1 : 0.5)
                }
                if large && shelfHeight >= 14 {
                    context.draw(Text(row.note.uppercased())
                                    .font(Theme.mono(9, weight: .bold))
                                    .foregroundStyle(Theme.inkMuted),
                                 at: CGPoint(x: bay.midX, y: bay.midY))
                }
            } else if row.bars.isEmpty && large && shelfHeight >= 14 {
                context.draw(Text("not scanned")
                                .font(Theme.mono(9))
                                .foregroundStyle(Theme.inkMuted.opacity(0.7)),
                             at: CGPoint(x: bay.midX, y: bay.midY))
            }

            for bar in row.bars {
                let h = bar.height * shelfHeight
                let rect = CGRect(x: bay.minX + bar.x * inner, y: bay.maxY - h,
                                  width: max(bar.width * inner, minWidth), height: h)
                context.fill(Path(rect), with: .color(bar.color))
            }

            if large {
                context.draw(Text("\(row.number)")
                                .font(Theme.mono(9, weight: .bold))
                                .foregroundStyle(Theme.inkMuted),
                             at: CGPoint(x: gutter / 2, y: bay.midY))
            }
        }
    }
}

// MARK: - Synopsis

/// Plain-language descriptions of what a bookcase holds.
@MainActor
enum CaseSynopsis {
    struct Request {
        /// UserDefaults key: library, bookcase, and a fingerprint of its contents.
        let key: String
        let prompt: String
        /// False when there is nothing identified to describe.
        let worthAsking: Bool
    }

    /// Composed on the device from the catalog, with no network.
    static func plain(_ bookcase: Bookcase) -> String {
        let shelves = bookcase.orderedShelves
        let books = shelves.flatMap(\.orderedBooks)
        let name = bookcase.code.isEmpty ? (bookcase.name.isEmpty ? "This bookcase" : bookcase.name) : "Bookcase \(bookcase.code)"
        let shelfPhrase = countPhrase(shelves.count, "shelf", "shelves")
        var sentences: [String] = []

        if books.isEmpty {
            sentences.append(shelves.isEmpty ? "\(name) has no shelves yet." : "\(name) has \(shelfPhrase) and no cataloged books yet.")
        } else {
            var first = "\(name) holds \(countPhrase(books.count, "book")) on \(shelfPhrase)"
            if let classes = classPhrase(books) { first += ", " + classes }
            if let years = yearPhrase(books) { first += ", " + years }
            sentences.append(first + ".")

            if books.count == 1, let only = books.first, !only.title.isEmpty {
                let by = only.authorsText.isEmpty ? "" : " by \(only.authorsText)"
                sentences.append("It is “\(only.title)”\(by).")
            } else {
                var subjectCounts: [String: Int] = [:]
                var authorCounts: [String: Int] = [:]
                var genreCounts: [String: Int] = [:]
                for book in books {
                    for subject in Set(book.subjects.map { LCSH.main($0).trimmingCharacters(in: .whitespaces) }) where !subject.isEmpty {
                        subjectCounts[subject, default: 0] += 1
                    }
                    let surname = book.authorSurname.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !surname.isEmpty && !book.title.isEmpty { authorCounts[surname, default: 0] += 1 }
                    for genre in Set(book.genres) { genreCounts[genre, default: 0] += 1 }
                }
                let subjects = ranked(subjectCounts).prefix(3).map { $0.key }
                let authors = ranked(authorCounts).prefix(3).map { $0.key }
                var parts: [String] = []
                if !subjects.isEmpty {
                    parts.append(subjects.count == 1 ? "The largest subject is \(subjects[0])"
                                                     : "The largest subjects are \(list(subjects))")
                }
                if !authors.isEmpty {
                    parts.append((parts.isEmpty ? "Authors include " : "authors include ") + list(authors))
                }
                if !parts.isEmpty { sentences.append(parts.joined(separator: "; ") + ".") }
                let genres = ranked(genreCounts).prefix(2).map { lowerFirst($0.key) }
                if !genres.isEmpty { sentences.append("Genres include \(list(genres)).") }
            }
        }

        // Shelves holding something else.
        let others = shelves.filter(\.holdsNonBooks).map { shelf -> String in
            let note = shelf.contentsNote.trimmingCharacters(in: .whitespacesAndNewlines)
            return note.lowercased() == "empty" ? "shelf \(shelf.number) is empty" : "shelf \(shelf.number) holds \(lowerFirst(note))"
        }
        if !others.isEmpty { sentences.append(upperFirst(list(others)) + ".") }

        // Shelves not yet scanned.
        let unscanned = shelves.filter { $0.books.isEmpty && !$0.holdsNonBooks }.map(\.number)
        if !unscanned.isEmpty {
            if books.isEmpty && unscanned.count == shelves.count {
                sentences.append(shelves.count == 1 ? "Its shelf hasn't been scanned yet." : "None of its shelves has been scanned yet.")
            } else if unscanned.count == 1 {
                sentences.append("Shelf \(unscanned[0]) is not yet scanned.")
            } else {
                sentences.append("Shelves \(list(unscanned.map(String.init))) are not yet scanned.")
            }
        }

        // Books still to identify.
        let unidentified = books.filter(\.isUnidentified).count
        if unidentified > 0 {
            if unidentified == books.count {
                sentences.append(books.count == 1 ? "The book is not yet identified." : "None of the books is identified yet.")
            } else if unidentified == 1 {
                sentences.append("1 book is not yet identified.")
            } else {
                sentences.append("\(unidentified.formatted()) books are not yet identified.")
            }
        }
        return sentences.joined(separator: " ")
    }

    /// "mostly architecture (NA) and city planning (HT)", from the books' LC classes.
    private static func classPhrase(_ books: [Book]) -> String? {
        var counts: [String: Int] = [:]
        for book in books {
            let letters = LCCallNumber.classLetters(book.lcCallNumber)
            if !letters.isEmpty && letters.count <= 3 { counts[letters, default: 0] += 1 }
        }
        let all = ranked(counts)
        guard let lead = all.first else { return nil }
        let classed = counts.values.reduce(0, +)
        // The leading class, then up to two more that hold at least a tenth of the classed books.
        let top = [lead] + all.dropFirst().prefix(2).filter { $0.value * 10 >= classed }
        let names = top.map { "\(LCClassNames.name(for: $0.key) ?? "class \($0.key)") (\($0.key))" }
        let covered = top.reduce(0) { $0 + $1.value }
        if all.count == 1 && classed == books.count {
            return books.count == 1 ? "in \(names[0])" : "all in \(names[0])"
        }
        return Double(covered) / Double(classed) >= 0.6
            ? "mostly \(list(names))"
            : "on subjects including \(list(names))"
    }

    private static func yearPhrase(_ books: [Book]) -> String? {
        let years = books.filter { !$0.unpublished }.compactMap { year(from: $0.year) }
        guard let low = years.min(), let high = years.max() else { return nil }
        return low == high ? "published in \(low)" : "published between \(low) and \(high)"
    }

    /// The first plausible publication year in a date field ("c1961", "[1975?]").
    private static func year(from text: String) -> Int? {
        guard let range = text.range(of: #"(?<!\d)(1[4-9]|20)\d{2}(?!\d)"#, options: .regularExpression) else { return nil }
        return Int(text[range])
    }

    // MARK: Claude's description

    nonisolated static let system = """
        You describe one bookcase in a private library for its owner, from the catalog records of \
        the books on it. Write 2 to 4 sentences of plain prose: what the bookcase holds, how it is \
        organized across its shelves (numbered from the top), and anything notable, such as a \
        strong concentration, a run of one author or series, or a shelf that holds something other \
        than books. Use plain, specific language. No lists, headings, preamble or hype; don't \
        repeat the shelf counts back unless they matter, and don't guess beyond what the records support.
        """

    static func request(for bookcase: Bookcase, libraryID: String) -> Request {
        let shelves = bookcase.orderedShelves
        let total = bookcase.bookCount
        let cap = 200
        let room = bookcase.roomName
        var lines: [String] = []
        var fingerprint: [String] = []
        var listed = 0
        var identified = 0

        var title = "Bookcase \(bookcase.code)"
        if !bookcase.name.isEmpty { title += " (“\(bookcase.name)”)" }
        if !room.isEmpty { title += " in \(room)" }
        lines.append("\(title): \(countPhrase(shelves.count, "shelf", "shelves")), numbered from the top; \(countPhrase(total, "book")).")

        for shelf in shelves {
            let books = shelf.orderedBooks
            if shelf.holdsNonBooks {
                lines.append("Shelf \(shelf.number): holds \(shelf.contentsNote) rather than books.")
                fingerprint.append("note|\(shelf.number)|\(shelf.contentsNote)")
            }
            if books.isEmpty {
                if !shelf.holdsNonBooks { lines.append("Shelf \(shelf.number): not yet scanned.") }
                continue
            }
            lines.append("Shelf \(shelf.number) (\(countPhrase(books.count, "book")), left to right):")
            for book in books {
                fingerprint.append("\(book.uid)|\(book.title)|\(shelf.number)")
                if !book.title.isEmpty { identified += 1 }
                guard listed < cap else { continue }
                listed += 1
                let fields = [book.title.isEmpty ? "(unidentified spine)" : book.title,
                              book.authorsText, book.year, book.lcCallNumber, book.subjects.first ?? ""]
                lines.append("- " + fields.filter { !$0.isEmpty }.joined(separator: " | "))
            }
        }
        if listed < total { lines.append("(\(total - listed) more books not listed.)") }

        let caseID = bookcase.uid.isEmpty
            ? "\(bookcase.code)-\(Int(bookcase.createdAt.timeIntervalSince1970))"
            : bookcase.uid
        let key = "caseSynopsis.v1.\(libraryID).\(caseID).\(hash(fingerprint.sorted().joined(separator: "\n")))"
        let prompt = "Describe this bookcase.\n\n" + lines.joined(separator: "\n")
        return Request(key: key, prompt: prompt, worthAsking: identified > 0)
    }

    /// FNV-1a, so the fingerprint is the same from one launch to the next (Swift's own hashing isn't).
    private static func hash(_ text: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            h ^= UInt64(byte)
            h = h &* 0x100000001b3
        }
        return String(h, radix: 16)
    }

    // MARK: Wording

    private static func ranked(_ counts: [String: Int]) -> [(key: String, value: Int)] {
        counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
    }

    /// "a", "a and b", "a, b and c".
    static func list(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        default: return items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
        }
    }

    /// Lower-cases the first letter, leaving acronyms ("LP records") alone.
    static func lowerFirst(_ s: String) -> String {
        guard let first = s.first else { return s }
        if let second = s.dropFirst().first, second.isUppercase { return s }
        return first.lowercased() + s.dropFirst()
    }

    static func upperFirst(_ s: String) -> String {
        guard let first = s.first else { return s }
        return first.uppercased() + s.dropFirst()
    }
}

/// Claude's descriptions of bookcases: kept in UserDefaults until the case's contents change, and
/// asked for at most once per content (a request in flight is shared; a failure isn't retried
/// until the app is next launched).
@MainActor
final class CaseSynopsisStore {
    static let shared = CaseSynopsisStore()

    private var inFlight: [String: Task<String?, Never>] = [:]
    private var failed: Set<String> = []

    func cached(_ key: String) -> String? {
        UserDefaults.standard.string(forKey: key)
    }

    func hasFailed(_ key: String) -> Bool { failed.contains(key) }

    /// Lets the owner try again after a failed request.
    func forgetFailure(_ key: String) { failed.remove(key) }

    func describe(key: String, prompt: String) async -> String? {
        if let cached = cached(key) { return cached }
        if failed.contains(key) { return nil }
        let task: Task<String?, Never>
        if let running = inFlight[key] {
            task = running
        } else {
            // Not tied to the view: leaving the case doesn't waste a request already made.
            task = Task { await CaseSynopsisStore.ask(prompt) }
            inFlight[key] = task
        }
        let text = await task.value
        inFlight[key] = nil
        if let text {
            UserDefaults.standard.set(text, forKey: key)
        } else {
            failed.insert(key)
        }
        return text
    }

    private nonisolated static func ask(_ prompt: String) async -> String? {
        let body: [String: Any] = [
            "model": AppSettings.fastModel,
            "max_tokens": 2000,
            "system": CaseSynopsis.system,
            "output_config": ["effort": "low"],
            "messages": [["role": "user", "content": prompt]]
        ]
        do {
            let response = try await ClaudeClient().send(body, feature: .synopsis, timeout: 90)
            guard response["stop_reason"] as? String != "max_tokens",
                  let text = ClaudeClient.text(of: response)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            return text
        } catch {
            return nil
        }
    }
}

// MARK: - LC class names

/// Plain names for Library of Congress classes and their common subclasses.
enum LCClassNames {
    static let table: [String: String] = [
        "A": "general works", "AC": "collected works", "AE": "encyclopedias", "AG": "general reference works",
        "AI": "indexes", "AM": "museums and collecting", "AN": "newspapers", "AP": "periodicals",
        "AS": "learned societies", "AY": "yearbooks and almanacs", "AZ": "the history of scholarship",

        "B": "philosophy", "BC": "logic", "BD": "speculative philosophy", "BF": "psychology",
        "BH": "aesthetics", "BJ": "ethics", "BL": "religion and mythology", "BM": "Judaism",
        "BP": "Islam", "BQ": "Buddhism", "BR": "Christianity", "BS": "the Bible",
        "BT": "Christian doctrine", "BV": "practical theology", "BX": "Christian denominations",

        "C": "auxiliary sciences of history", "CB": "the history of civilization", "CC": "archaeology",
        "CD": "archives and manuscripts", "CE": "chronology", "CJ": "numismatics", "CN": "inscriptions",
        "CR": "heraldry", "CS": "genealogy", "CT": "biography",

        "D": "world history", "DA": "British history", "DAW": "Central European history",
        "DB": "Austrian and Hungarian history", "DC": "French history", "DD": "German history",
        "DE": "the Greco-Roman world", "DF": "Greek history", "DG": "Italian history",
        "DH": "Belgian history", "DJ": "Dutch history", "DJK": "Eastern European history",
        "DK": "Russian and Soviet history", "DL": "Scandinavian history", "DP": "Spanish and Portuguese history",
        "DQ": "Swiss history", "DR": "Balkan and Turkish history", "DS": "Asian history",
        "DT": "African history", "DU": "Australian and Pacific history", "DX": "Romani history",

        "E": "American history", "F": "local history of the Americas",

        "G": "geography and maps", "GA": "cartography", "GB": "physical geography", "GC": "oceanography",
        "GE": "environmental sciences", "GF": "human ecology", "GN": "anthropology", "GR": "folklore",
        "GT": "manners and customs", "GV": "recreation and sports",

        "H": "social sciences", "HA": "statistics", "HB": "economic theory", "HC": "economic history",
        "HD": "land, industry and labor", "HE": "transportation and communications", "HF": "commerce",
        "HG": "finance", "HJ": "public finance", "HM": "sociology", "HN": "social history and reform",
        "HQ": "family, marriage and gender", "HS": "societies and clubs", "HT": "cities and city planning",
        "HV": "social welfare and criminology", "HX": "socialism and communism",

        "J": "political science", "JA": "political science", "JC": "political theory",
        "JF": "political institutions", "JK": "American government", "JN": "European government",
        "JQ": "government in Asia, Africa and the Pacific", "JS": "local government",
        "JV": "colonies and migration", "JZ": "international relations",

        "K": "law", "KD": "British law", "KF": "American law",

        "L": "education", "LA": "the history of education", "LB": "the theory of education",
        "LC": "special aspects of education", "LD": "American universities and colleges",
        "LF": "European universities",

        "M": "music", "ML": "writings on music", "MT": "music instruction",

        "N": "fine arts", "NA": "architecture", "NB": "sculpture", "NC": "drawing and design",
        "ND": "painting", "NE": "printmaking", "NK": "decorative arts", "NX": "the arts in general",

        "P": "language and literature", "PA": "Greek and Latin literature", "PB": "Celtic languages",
        "PC": "Romance languages", "PD": "Germanic languages", "PE": "the English language",
        "PF": "West Germanic languages", "PG": "Slavic literature", "PH": "Finnish and Hungarian literature",
        "PJ": "Middle Eastern literature", "PK": "South Asian literature", "PL": "East Asian and African literature",
        "PM": "other languages", "PN": "literature, film and journalism",
        "PQ": "French, Italian and Spanish literature", "PR": "English literature", "PS": "American literature",
        "PT": "German and Dutch literature", "PZ": "fiction and children's books",

        "Q": "science", "QA": "mathematics and computing", "QB": "astronomy", "QC": "physics",
        "QD": "chemistry", "QE": "geology", "QH": "natural history and biology", "QK": "botany",
        "QL": "zoology", "QM": "human anatomy", "QP": "physiology", "QR": "microbiology",

        "R": "medicine", "RA": "public health", "RC": "internal medicine", "RJ": "pediatrics", "RT": "nursing",

        "S": "agriculture", "SB": "gardening and horticulture", "SD": "forestry", "SF": "animal husbandry",
        "SH": "fisheries", "SK": "hunting",

        "T": "technology", "TA": "engineering", "TC": "hydraulic engineering", "TD": "environmental engineering",
        "TE": "highway engineering", "TF": "railroad engineering", "TG": "bridge engineering",
        "TH": "building construction", "TJ": "mechanical engineering", "TK": "electrical engineering",
        "TL": "vehicles, aeronautics and astronautics", "TN": "mining and metallurgy",
        "TP": "chemical technology", "TR": "photography", "TS": "manufacturing", "TT": "handicrafts",
        "TX": "home economics and cooking",

        "U": "military science", "UA": "armies", "UG": "military engineering",
        "V": "naval science", "VM": "shipbuilding",

        "Z": "bibliography and library science", "ZA": "information resources"
    ]

    /// The most specific name for a class: "DJK", then "DJ", then "D".
    static func name(for letters: String) -> String? {
        var key = letters.uppercased()
        while !key.isEmpty {
            if let name = table[key] { return name }
            key.removeLast()
        }
        return nil
    }
}

// MARK: - Counts

/// "1 book", "1,284 books", "3 shelves".
func countPhrase(_ n: Int, _ one: String, _ many: String? = nil) -> String {
    "\(n.formatted()) \(n == 1 ? one : (many ?? one + "s"))"
}
