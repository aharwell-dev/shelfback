import Foundation
import SwiftData

/// One library on this iPhone: its own rooms, bookcases, books and photos, kept in its own store.
struct LibraryInfo: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var createdAt: Date

    /// The library that existed before there could be more than one. It keeps the original store,
    /// sync settings and backup names, so nothing had to be migrated.
    static let defaultID = "default"

    var isDefault: Bool { id == Self.defaultID }

    /// A few characters of the id, used to tell libraries apart in backup file names.
    var shortID: String {
        String(id.replacingOccurrences(of: "-", with: "").prefix(4)).lowercased()
    }
}

/// Where each library's data lives on disk, and where the list of libraries is remembered.
enum LibraryStorage {
    static let listKey = "libraries"
    static let currentKey = "currentLibraryID"

    static let schema = Schema([Room.self, Cluster.self, Bookcase.self, Shelf.self, ShelfPhoto.self, Book.self])

    static var applicationSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    /// The store SwiftData created for the app before libraries existed (Application Support/default.store),
    /// read from the default configuration rather than spelled out.
    static var defaultStoreURL: URL { ModelConfiguration(isStoredInMemoryOnly: false).url }

    /// Folder holding everything that belongs to an added library.
    static func folder(for id: String) -> URL {
        applicationSupport.appendingPathComponent("Libraries", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
    }

    static func storeURL(for id: String) -> URL {
        id == LibraryInfo.defaultID ? defaultStoreURL : folder(for: id).appendingPathComponent("Shelfmark.store")   // file name from the earlier app name; kept so libraries still open
    }

    static func makeContainer(for id: String) throws -> ModelContainer {
        let url = storeURL(for: id)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let configuration = ModelConfiguration(url: url)
        return try ModelContainer(for: schema, configurations: [configuration])
    }

    /// Deletes a library's store: the database, its journal files and the folder of photos kept
    /// outside the database. An added library's whole folder goes.
    static func removeFiles(for id: String) {
        let fm = FileManager.default
        guard id == LibraryInfo.defaultID else {
            try? fm.removeItem(at: folder(for: id))
            return
        }
        let store = defaultStoreURL
        let dir = store.deletingLastPathComponent()
        let file = store.lastPathComponent
        let base = store.deletingPathExtension().lastPathComponent
        for name in [file, file + "-shm", file + "-wal", "." + base + "_SUPPORT", "." + file + "_SUPPORT"] {
            let url = dir.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) { try? fm.removeItem(at: url) }
        }
    }
}

struct LibraryError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The libraries on this iPhone and which one is open. Only the current library's store is open;
/// switching closes it and opens another, and the whole interface is rebuilt around the new one.
@Observable
@MainActor
final class LibraryManager {
    static let shared = LibraryManager()

    static let scansInProgressMessage = "Finish or discard the scans in progress before switching libraries."

    private(set) var libraries: [LibraryInfo] = []
    private(set) var currentID: String = LibraryInfo.defaultID
    /// The open store for the current library; nil if it couldn't be opened (see `openError`).
    private(set) var container: ModelContainer?
    private(set) var openError: String?
    /// A message to show at the top level (it survives the interface being rebuilt on a switch).
    var notice: String?

    @ObservationIgnored private var router: Router?
    @ObservationIgnored private var queue: ScanQueue?

    var current: LibraryInfo {
        libraries.first { $0.id == currentID }
            ?? libraries.first
            ?? LibraryInfo(id: LibraryInfo.defaultID, name: "My Library", createdAt: .now)
    }

    private static let pendingRemovalKey = "libraries.pendingRemoval"

    private init() {
        let defaults = UserDefaults.standard
        var list: [LibraryInfo] = []
        if let data = defaults.data(forKey: LibraryStorage.listKey),
           let decoded = try? JSONDecoder().decode([LibraryInfo].self, from: data) {
            list = decoded
        }
        if list.isEmpty {
            // First launch with libraries: the existing catalog becomes the first library.
            let synced = SyncManager.libraryName(libraryID: LibraryInfo.defaultID).trimmingCharacters(in: .whitespacesAndNewlines)
            list = [LibraryInfo(id: LibraryInfo.defaultID, name: synced.isEmpty ? "My Library" : synced, createdAt: .now)]
        }
        var id = defaults.string(forKey: LibraryStorage.currentKey) ?? list[0].id
        if !list.contains(where: { $0.id == id }) { id = list[0].id }
        libraries = list
        currentID = id
        // Finish removing libraries deleted while they were open (see delete(_:)).
        for pending in defaults.stringArray(forKey: Self.pendingRemovalKey) ?? [] where !list.contains(where: { $0.id == pending }) {
            LibraryStorage.removeFiles(for: pending)
        }
        defaults.removeObject(forKey: Self.pendingRemovalKey)
        persist()
        SyncManager.shared.activate(libraryID: id)
        openCurrent()
    }

    /// Gives the manager the app-wide navigation and scan queue, so a switch can reset the one and
    /// be refused while the other has work for the current library.
    func attach(router: Router, queue: ScanQueue) {
        self.router = router
        self.queue = queue
        queue.libraryID = currentID
    }

    /// Why switching away from the current library isn't possible right now, if it isn't.
    var switchBlockedReason: String? {
        if let queue, !queue.jobs.isEmpty { return Self.scansInProgressMessage }
        return nil
    }

    /// Why a library can't be deleted right now, if it can't.
    func deletionBlockedReason(_ id: String) -> String? {
        if libraries.count <= 1 { return "This is your only library. Create another before deleting it." }
        if id == currentID { return switchBlockedReason }
        return nil
    }

    // MARK: Changing the list

    @discardableResult
    func create(name: String) -> LibraryInfo {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let info = LibraryInfo(id: UUID().uuidString.lowercased(),
                               name: clean.isEmpty ? "Library \(libraries.count + 1)" : clean,
                               createdAt: .now)
        libraries.append(info)
        persist()
        return info
    }

    /// Creates a library and opens it, or explains why it can't switch.
    func createAndSwitch(name: String) {
        if let reason = switchBlockedReason { notice = reason; return }
        let info = create(name: name)
        open(info.id)
    }

    /// Renames a library here and, if it's connected to a web companion, on the server too.
    /// Returns a note if the server couldn't be updated (the local rename stands).
    @discardableResult
    func rename(_ id: String, to name: String) async -> String? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let i = libraries.firstIndex(where: { $0.id == id }) else { return nil }
        libraries[i].name = clean
        persist()
        guard SyncManager.isConnected(libraryID: id) else { return nil }
        do {
            try await SyncManager.shared.renameOnServer(libraryID: id, name: clean)
            return nil
        } catch {
            return "Renamed on this iPhone. The web companion still shows the old name (\(error.localizedDescription))."
        }
    }

    /// Deletes a library's data from this iPhone. The current library is switched away from first.
    func delete(_ id: String) throws {
        if let reason = deletionBlockedReason(id) { throw LibraryError(message: reason) }
        guard libraries.contains(where: { $0.id == id }) else { return }
        let wasOpen = id == currentID
        if wasOpen, let next = libraries.first(where: { $0.id != id }) {
            try switchTo(next.id)
        }
        libraries.removeAll { $0.id == id }
        persist()
        if wasOpen {
            // The screens that were showing this library may still hold its database for a moment,
            // so its files are removed shortly afterwards, and again at the next launch if needed.
            let defaults = UserDefaults.standard
            defaults.set((defaults.stringArray(forKey: Self.pendingRemovalKey) ?? []) + [id], forKey: Self.pendingRemovalKey)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                LibraryStorage.removeFiles(for: id)
            }
        } else {
            LibraryStorage.removeFiles(for: id)
        }
        SyncManager.forget(libraryID: id)
        BackupManager.forget(libraryID: id)
    }

    // MARK: Switching

    func switchTo(_ id: String) throws {
        guard id != currentID || container == nil else { return }
        guard libraries.contains(where: { $0.id == id }) else { return }
        if id != currentID, let reason = switchBlockedReason { throw LibraryError(message: reason) }
        try? container?.mainContext.save()
        router?.reset()
        SyncManager.shared.activate(libraryID: id)
        currentID = id
        queue?.libraryID = id
        persist()
        openCurrent()
    }

    /// Switches, showing any refusal as a notice.
    func open(_ id: String) {
        do { try switchTo(id) } catch { notice = error.localizedDescription }
    }

    /// True if the context is the open library's main context (the one every screen uses).
    /// Work that was handed a context from a library since switched away from checks this.
    func isCurrent(_ context: ModelContext) -> Bool {
        guard let container else { return false }
        // Compare containers, not contexts: any context working on this library's store belongs to it.
        return context.container === container
    }

    /// Tries again to open the current library after a failure.
    func reopen() { openCurrent() }

    private func openCurrent() {
        container = nil
        do {
            container = try LibraryStorage.makeContainer(for: currentID)
            openError = nil
        } catch {
            openError = error.localizedDescription
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(libraries) {
            UserDefaults.standard.set(data, forKey: LibraryStorage.listKey)
        }
        UserDefaults.standard.set(currentID, forKey: LibraryStorage.currentKey)
    }
}
