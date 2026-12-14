import SwiftUI
import SwiftData

@main
struct ShelfbackApp: App {
    @State private var router = Router()
    @State private var queue = ScanQueue()

    var body: some Scene {
        WindowGroup {
            LibraryHost()
                .environment(router)
                .environment(queue)
                .preferredColorScheme(.dark)
                .tint(Theme.signal)
        }
    }
}

/// Opens the current library and builds the interface on it. The interface is rebuilt from
/// scratch whenever the library changes, so no screen keeps records from the one before.
struct LibraryHost: View {
    @Environment(Router.self) private var router
    @Environment(ScanQueue.self) private var queue
    @State private var libraries = LibraryManager.shared
    @State private var showNotice = false

    var body: some View {
        Group {
            if let container = libraries.container {
                RootView()
                    .modelContainer(container)
                    .id(libraries.currentID)
            } else {
                // The library's store couldn't be opened: say so, and offer the other libraries.
                NavigationStack { LibrariesView() }
            }
        }
        .environment(libraries)
        .onAppear { libraries.attach(router: router, queue: queue) }
        .onChange(of: libraries.notice) { _, notice in showNotice = notice != nil }
        .alert("Libraries", isPresented: $showNotice) {
            Button("OK") { libraries.notice = nil }
        } message: {
            Text(libraries.notice ?? "")
        }
    }
}

/// App-wide navigation: lets any screen jump to the finding aid with a book highlighted.
@Observable
final class Router {
    enum Tab: Hashable { case library, catalog, scan, finder, settings }
    var tab: Tab = .library
    var highlighted: Book?
    /// Shelf being reviewed one book at a time (presented full screen from anywhere).
    var reviewShelf: Shelf?
    /// Bookcase shown as a full illustrated elevation.
    var fullBookcase: Bookcase?
    /// The room open in the Library tab (nil on the whole-library map); Scan starts there.
    var currentRoom: Room?

    /// A shelf to open in Scan, ready to photograph again and check for changes.
    var scanShelf: Shelf?

    func scan(_ shelf: Shelf) {
        scanShelf = shelf
        // Scan follows `currentRoom` when its tab opens; point it at this shelf's room so that
        // doesn't pick another room's bookcase over the requested shelf.
        if let room = shelf.bookcase?.cluster?.room { currentRoom = room }
        tab = .scan
    }

    func find(_ book: Book) {
        highlighted = book
        tab = .finder
    }

    /// Clears everything that points into the current library (used when switching libraries).
    func reset() {
        tab = .library
        highlighted = nil
        reviewShelf = nil
        fullBookcase = nil
        currentRoom = nil
        scanShelf = nil
    }
}

struct RootView: View {
    @Environment(Router.self) private var router
    @Environment(ScanQueue.self) private var queue
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        @Bindable var router = router
        TabView(selection: $router.tab) {
            LibraryMapView()
                .tabItem { Label("Library", systemImage: "map") }
                .tag(Router.Tab.library)
            CatalogView()
                .tabItem { Label("Catalog", systemImage: "books.vertical.fill") }
                .tag(Router.Tab.catalog)
            ScanView()
                .tabItem { Label("Scan", systemImage: "camera.viewfinder") }
                .tag(Router.Tab.scan)
                // Badge counts shelves still processing plus those ready to review.
                .badge(queue.jobs.count)
            FindingAidView()
                .tabItem { Label("Finder", systemImage: "scope") }
                .tag(Router.Tab.finder)
            SettingsView()
                .tabItem { Label("Settings", systemImage: "slider.horizontal.3") }
                .tag(Router.Tab.settings)
        }
        .background(Theme.ground)
        .task {
            LibraryLayout.ensureDefault(context)
            // Scans queued when the app last closed (an update, or iOS ending it) start again.
            queue.restore(context: context, library: LibraryManager.shared.currentID)
            await SyncManager.shared.startAutoSync(context: context)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: Task { await SyncManager.shared.sync(context: context) }
            case .background:
                BackupManager.backUpIfDue(context: context)
                Task { await SyncManager.shared.sync(context: context) }
            default: break
            }
        }
        .fullScreenCover(item: $router.reviewShelf) { shelf in
            ReviewModeView(shelf: shelf)
        }
        .fullScreenCover(item: $router.fullBookcase) { bookcase in
            BookcaseFullView(bookcase: bookcase)
        }
    }
}

/// Why a shelf can't be cleared or deleted right now, or nil if it can.
@MainActor
func shelfEditBlockedReason(_ shelf: Shelf, queue: ScanQueue, deleting: Bool) -> String? {
    if queue.jobs.contains(where: { $0.shelfID == shelf.persistentModelID }) {
        return "A scan of shelf \(shelf.label) is still in progress or waiting for review. Finish or discard it first."
    }
    if deleting, let bc = shelf.bookcase, bc.shelves.count <= 1 {
        return "A bookcase needs at least one shelf. To remove it entirely, delete the bookcase under Settings › Library layout."
    }
    return nil
}

/// Empties a shelf, keeping the shelf: its books go to "Not on shelf" with their records,
/// and its photos and contents note are removed.
@MainActor
func clearShelf(_ shelf: Shelf, context: ModelContext, router: Router) {
    if router.highlighted?.shelf == shelf { router.highlighted = nil }
    if router.reviewShelf == shelf { router.reviewShelf = nil }
    for book in shelf.books { book.takeOffShelf() }
    for photo in shelf.photos { context.delete(photo) }
    shelf.contentsNote = ""; shelf.objects = nil
    shelf.lastScanned = nil
    try? context.save()
}

/// Deletes a shelf with its books and photos, and renumbers the shelves below it so addresses
/// stay continuous (shelf 4 becomes shelf 3, and so on).
@MainActor
func deleteShelf(_ shelf: Shelf, context: ModelContext, router: Router) {
    if router.highlighted?.shelf == shelf { router.highlighted = nil }
    if router.reviewShelf == shelf { router.reviewShelf = nil }
    let bookcase = shelf.bookcase
    let number = shelf.number
    let others = bookcase?.shelves.filter { $0 != shelf } ?? []
    // Its books are kept, in "Not on shelf".
    for book in shelf.books { book.takeOffShelf() }
    context.delete(shelf)
    for s in others where s.number > number { s.number -= 1 }
    if let bookcase { bookcase.shelfCount = max(others.count, 1) }
    try? context.save()
}

/// Deletes a book, keeps the shelf's numbering continuous, and clears any highlight on it.
@MainActor
func deleteBook(_ book: Book, context: ModelContext, router: Router) {
    if router.highlighted == book { router.highlighted = nil }
    let shelf = book.shelf
    context.delete(book)
    try? context.save()
    shelf?.renumberBooks()
    try? context.save()
}
