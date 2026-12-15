import Foundation
import SwiftData
import CryptoKit
import UIKit

/// Keeps the catalog in step with a Shelfback server, which the web companion reads and edits.
///
/// How it works: every record (bookcase, shelf, photo, book) has a stable `uid`. On each sync the
/// app serializes every record and compares it with a fingerprint of what the server last had;
/// anything different is sent, anything gone is sent as a deletion. The server answers with
/// everything changed since this device's cursor, which is applied locally. Conflicts resolve
/// to the most recent edit. Shelf photos are uploaded once, and downloaded if missing.
@MainActor
@Observable
final class SyncManager {
    static let shared = SyncManager()

    private(set) var isSyncing = false
    private(set) var lastSync: Date?
    private(set) var lastError: String?

    /// The library whose connection this manager works with: always the current library.
    /// Every stored setting is kept per library; the first library keeps the original keys.
    private(set) var libraryID: String
    /// Bumped when the stored connection changes, so views showing it refresh.
    private var revision = 0
    /// Bumped on every switch of library. Work begun for an earlier library stops at its next step.
    private var generation = 0

    // MARK: Stored settings, per library

    private static func key(_ base: String, _ id: String) -> String {
        id == LibraryInfo.defaultID ? base : "\(base).\(id)"
    }

    static func serverURL(libraryID id: String) -> String {
        UserDefaults.standard.string(forKey: key("syncServerURL", id)) ?? ""
    }
    static func libraryName(libraryID id: String) -> String {
        UserDefaults.standard.string(forKey: key("syncLibraryName", id)) ?? ""
    }
    static func token(libraryID id: String) -> String {
        KeychainStore.get(key("sync-token", id)) ?? ""
    }
    /// The server's id for the library (blank for connections made before accounts, until claimed).
    static func serverLibraryID(libraryID id: String) -> String {
        UserDefaults.standard.string(forKey: key("syncServerLibraryID", id)) ?? ""
    }
    static func setServerLibraryID(_ value: String, libraryID id: String) {
        UserDefaults.standard.set(value, forKey: key("syncServerLibraryID", id))
    }
    /// True for a library restored from an account whose records haven't arrived yet. Its default
    /// room is held back, so it doesn't duplicate the rooms about to be downloaded.
    static func awaitingFirstPull(libraryID id: String) -> Bool {
        UserDefaults.standard.bool(forKey: key("syncAwaitingFirstPull", id))
    }
    static func isConnected(libraryID id: String) -> Bool {
        !token(libraryID: id).isEmpty && !serverURL(libraryID: id).isEmpty
    }

    /// The server to offer when connecting a library: its own earlier server, or else the server
    /// another library on this iPhone is connected to.
    static func suggestedServer(for id: String, among ids: [String]) -> String {
        let own = serverURL(libraryID: id)
        if !own.isEmpty { return own }
        return ids.first { $0 != id && isConnected(libraryID: $0) }.map { serverURL(libraryID: $0) } ?? ""
    }

    var serverURL: String {
        get { _ = revision; return Self.serverURL(libraryID: libraryID) }
        set { UserDefaults.standard.set(newValue, forKey: Self.key("syncServerURL", libraryID)); revision += 1 }
    }
    var libraryName: String {
        get { _ = revision; return Self.libraryName(libraryID: libraryID) }
        set { UserDefaults.standard.set(newValue, forKey: Self.key("syncLibraryName", libraryID)); revision += 1 }
    }
    private var token: String {
        get { Self.token(libraryID: libraryID) }
        set { KeychainStore.set(newValue, for: Self.key("sync-token", libraryID)); revision += 1 }
    }
    private var cursor: Int {
        get { UserDefaults.standard.integer(forKey: Self.key("syncCursor", libraryID)) }
        set { UserDefaults.standard.set(newValue, forKey: Self.key("syncCursor", libraryID)) }
    }
    var isConnected: Bool { _ = revision; return !token.isEmpty && !serverURL.isEmpty }

    // Fingerprints of what the server holds, and which photos it has.
    private struct State: Codable { var hashes: [String: String] = [:]; var uploadedPhotos: Set<String> = [] }
    private var state = State()

    private static func stateURL(libraryID id: String) -> URL {
        let dir = id == LibraryInfo.defaultID ? LibraryStorage.applicationSupport : LibraryStorage.folder(for: id)
        return dir.appendingPathComponent("sync-state.json")
    }

    private static func loadState(libraryID id: String) -> State {
        guard let data = try? Data(contentsOf: stateURL(libraryID: id)),
              let s = try? JSONDecoder().decode(State.self, from: data) else { return State() }
        return s
    }

    private static func writeState(_ state: State, libraryID id: String) {
        let url = stateURL(libraryID: id)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) { try? data.write(to: url, options: .atomic) }
    }

    private var autoTask: Task<Void, Never>?
    private var saveObserver: NSObjectProtocol?
    private var pendingKick: Task<Void, Never>?

    private init() {
        let id = UserDefaults.standard.string(forKey: LibraryStorage.currentKey) ?? LibraryInfo.defaultID
        libraryID = id
        state = Self.loadState(libraryID: id)
    }

    private func saveState() {
        Self.writeState(state, libraryID: libraryID)
    }

    /// Points the manager at another library: stops syncing the one before and loads the new
    /// one's bookkeeping. Syncing for it starts when its interface calls `startAutoSync`.
    func activate(libraryID id: String) {
        guard id != libraryID else { return }
        stopAutoSync()
        generation += 1
        libraryID = id
        state = Self.loadState(libraryID: id)
        isSyncing = false
        applyingRemote = false
        lastSync = nil
        lastError = nil
        revision += 1
    }

    /// Removes everything stored about a deleted library's connection.
    static func forget(libraryID id: String) {
        for base in ["syncServerURL", "syncLibraryName", "syncCursor", "syncServerLibraryID", "syncAwaitingFirstPull"] {
            UserDefaults.standard.removeObject(forKey: key(base, id))
        }
        KeychainStore.set("", for: key("sync-token", id))
        try? FileManager.default.removeItem(at: stateURL(libraryID: id))
    }

    /// True if the context belongs to the library that's open now. Work handed a context from a
    /// library that has since been switched away from is dropped.
    private func isCurrent(_ context: ModelContext) -> Bool {
        LibraryManager.shared.isCurrent(context)
    }

    private func checkCurrent(_ gen: Int) throws {
        if gen != generation { throw CancellationError() }
    }

    // MARK: Connecting

    struct ServerError: LocalizedError { let message: String; var errorDescription: String? { message } }

    /// Connects a library just made on this iPhone to a library already on the server (one restored
    /// from a Shelfback account). Its records download on its first sync.
    static func adopt(libraryID id: String, server: String, token: String, serverLibraryID: String, name: String) {
        let defaults = UserDefaults.standard
        defaults.set(normalize(server), forKey: key("syncServerURL", id))
        defaults.set(name, forKey: key("syncLibraryName", id))
        defaults.set(0, forKey: key("syncCursor", id))
        defaults.set(serverLibraryID, forKey: key("syncServerLibraryID", id))
        defaults.set(true, forKey: key("syncAwaitingFirstPull", id))
        KeychainStore.set(token, for: key("sync-token", id))
        writeState(State(), libraryID: id)
        if id == shared.libraryID { shared.state = State(); shared.revision += 1 }
    }

    /// Forgets a library's sign-in on the server (after the server copy was deleted), keeping the
    /// server address so it can be connected again.
    static func dropConnection(libraryID id: String) {
        if id == shared.libraryID { shared.disconnect(); return }
        KeychainStore.set("", for: key("sync-token", id))
        UserDefaults.standard.set(0, forKey: key("syncCursor", id))
        UserDefaults.standard.removeObject(forKey: key("syncAwaitingFirstPull", id))
        writeState(State(), libraryID: id)
    }

    /// Creates a library on the server for this iPhone and uploads the whole catalog. When this
    /// iPhone is signed in to a Shelfback account on the same server, the library joins the account.
    func connect(server: String, signupCode: String, name: String, context: ModelContext) async throws {
        let lib = libraryID
        let gen = generation
        let base = Self.normalize(server)
        guard URL(string: base) != nil else { throw ServerError(message: "That server address isn't valid.") }
        let libName = name.isEmpty ? "My library" : name
        var body: [String: Any] = ["name": libName]
        if !signupCode.isEmpty { body["signupCode"] = signupCode }
        let session = AccountManager.shared.sessionToken(forServer: base)
        let res = try await request(Connection(base: base, token: session ?? ""), path: "/api/libraries", method: "POST",
                                    json: body, auth: session != nil)
        guard let newToken = res["token"] as? String else { throw ServerError(message: "The server didn't return a token.") }
        UserDefaults.standard.set(res["libraryId"] as? String ?? "", forKey: Self.key("syncServerLibraryID", lib))
        if res["onAccount"] as? Bool == true { Task { await AccountManager.shared.refresh() } }
        // Saved for the library that asked, even if another has been opened meanwhile.
        UserDefaults.standard.set(base, forKey: Self.key("syncServerURL", lib))
        UserDefaults.standard.set(libName, forKey: Self.key("syncLibraryName", lib))
        KeychainStore.set(newToken, for: Self.key("sync-token", lib))
        UserDefaults.standard.set(0, forKey: Self.key("syncCursor", lib))
        Self.writeState(State(), libraryID: lib)
        guard gen == generation else { return }
        state = State()
        revision += 1
        await sync(context: context)
        startAutoSync(context: context)
    }

    func disconnect() {
        stopAutoSync()
        token = ""
        UserDefaults.standard.removeObject(forKey: Self.key("syncAwaitingFirstPull", libraryID))
        cursor = 0
        state = State()
        saveState()
        lastSync = nil
        lastError = nil
    }

    /// Renames the library on the server (the name shown in the web companion).
    func renameOnServer(libraryID id: String, name: String) async throws {
        let conn = Connection(base: Self.serverURL(libraryID: id), token: Self.token(libraryID: id))
        guard !conn.base.isEmpty, !conn.token.isEmpty else { return }
        _ = try await request(conn, path: "/api/me", method: "PATCH", json: ["name": name])
        UserDefaults.standard.set(name, forKey: Self.key("syncLibraryName", id))
        revision += 1
    }

    /// Deletes the library and all its data from the server.
    func deleteFromServer(libraryID id: String) async throws {
        let conn = Connection(base: Self.serverURL(libraryID: id), token: Self.token(libraryID: id))
        guard !conn.base.isEmpty, !conn.token.isEmpty else { return }
        if id == libraryID { stopAutoSync() }
        _ = try await request(conn, path: "/api/me", method: "DELETE")
    }

    /// A six-digit code (valid ten minutes) and link that sign a browser in to this library.
    func browserSignIn() async throws -> (code: String, url: URL?, expires: Date) {
        let res = try await request(connection, path: "/api/login-codes", method: "POST", json: [:])
        let code = res["code"] as? String ?? ""
        let url = (res["url"] as? String).flatMap(URL.init(string:))
        let expires = Date(timeIntervalSince1970: ((res["expiresAt"] as? NSNumber)?.doubleValue ?? 0) / 1000)
        return (code, url, expires)
    }

    static func normalize(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.lowercased().hasPrefix("http://") && !t.lowercased().hasPrefix("https://") {
            // A server on the home network (a Mac's ".local" name or an IP address) runs plain HTTP;
            // anything else is assumed to be a hosted server with HTTPS.
            let host = t.split(separator: "/").first.map(String.init)?.split(separator: ":").first.map(String.init) ?? t
            let isLocal = host.lowercased().hasSuffix(".local") || host == "localhost"
                || host.allSatisfy { $0.isNumber || $0 == "." }
            t = (isLocal ? "http://" : "https://") + t
        }
        while t.hasSuffix("/") { t.removeLast() }
        return t
    }

    // MARK: Automatic sync

    /// Syncs now, then every minute while the app is open, and shortly after any local save.
    /// Safe to call again (for example with the context of a library just switched to): any
    /// earlier automatic sync is stopped first.
    func startAutoSync(context: ModelContext) {
        stopAutoSync()
        guard isConnected, isCurrent(context) else { return }
        let gen = generation
        autoTask = Task { [weak self] in
            while !Task.isCancelled {
                guard self?.generation == gen else { return }
                await self?.sync(context: context)
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
        saveObserver = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard self?.generation == gen else { return }
                self?.kick(context: context)
            }
        }
    }

    /// Stops the timer, the save observer and any pending debounced sync.
    func stopAutoSync() {
        autoTask?.cancel()
        autoTask = nil
        pendingKick?.cancel()
        pendingKick = nil
        if let saveObserver { NotificationCenter.default.removeObserver(saveObserver) }
        saveObserver = nil
    }

    /// Debounced sync after local edits.
    func kick(context: ModelContext, delay: Double = 3) {
        guard isConnected, !applyingRemote, isCurrent(context) else { return }
        let gen = generation
        pendingKick?.cancel()
        pendingKick = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, self?.generation == gen else { return }
            await self?.sync(context: context)
        }
    }

    private var applyingRemote = false

    // MARK: Sync

    func sync(context: ModelContext) async {
        guard isConnected, !isSyncing, isCurrent(context) else { return }
        let gen = generation
        let conn = connection
        isSyncing = true
        defer { if gen == generation { isSyncing = false } }
        do {
            ensureUIDs(context)
            let local = snapshot(context)
            let now = Date().timeIntervalSince1970 * 1000

            var changes: [[String: Any]] = []
            var pushed: [String: String] = [:]
            for (key, e) in local where state.hashes[key] != e.hash {
                changes.append(["kind": e.kind, "uid": e.uid, "updatedAt": now, "data": e.data])
                pushed[key] = e.hash
            }
            var removed: [String] = []
            for key in state.hashes.keys where local[key] == nil {
                let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                changes.append(["kind": parts[0], "uid": parts[1], "updatedAt": now, "deleted": true])
                removed.append(key)
            }

            let res = try await request(conn, path: "/api/sync", method: "POST", json: ["since": cursor, "changes": changes])
            // If another library was opened while waiting, this answer belongs to the one before.
            try checkCurrent(gen)
            let remote = res["changes"] as? [[String: Any]] ?? []

            // Record what the server now holds for what we sent.
            for (k, h) in pushed { state.hashes[k] = h }
            for k in removed { state.hashes.removeValue(forKey: k) }

            if !remote.isEmpty {
                applyingRemote = true
                let appliedKeys = apply(remote, context: context)
                try? context.save()
                applyingRemote = false
                // Fingerprint the applied records as they now stand locally.
                let after = snapshot(context)
                for key in appliedKeys {
                    if let e = after[key] { state.hashes[key] = e.hash } else { state.hashes.removeValue(forKey: key) }
                }
                // Bookcase codes follow where cases stand. Recoding after the fingerprints makes any
                // changed code a local edit, sent back on the next sync.
                if LibraryLayout.recode(context) { try? context.save() }
            }
            cursor = (res["cursor"] as? NSNumber)?.intValue ?? cursor
            saveState()
            if Self.awaitingFirstPull(libraryID: libraryID) {
                // A restored library's records are here; now it can be given a room if it had none.
                UserDefaults.standard.removeObject(forKey: Self.key("syncAwaitingFirstPull", libraryID))
                LibraryLayout.ensureDefault(context)
                try? context.save()
            }

            try await syncPhotos(context: context, conn: conn, gen: gen)
            try checkCurrent(gen)
            lastSync = .now
            lastError = nil
        } catch {
            guard gen == generation else { return }
            applyingRemote = false
            lastError = error.localizedDescription
        }
    }

    // MARK: Photos

    private func syncPhotos(context: ModelContext, conn: Connection, gen: Int) async throws {
        let photos = (try? context.fetch(FetchDescriptor<ShelfPhoto>())) ?? []
        for photo in photos where !photo.uid.isEmpty {
            if !photo.imageData.isEmpty && !state.uploadedPhotos.contains(photo.uid) {
                _ = try await request(conn, path: "/api/photos/\(photo.uid)", method: "PUT", body: photo.imageData, contentType: "image/jpeg")
                try checkCurrent(gen)
                state.uploadedPhotos.insert(photo.uid)
                saveState()
            } else if photo.imageData.isEmpty {
                if let data = try? await download(conn, path: "/api/photos/\(photo.uid)") {
                    try checkCurrent(gen)
                    photo.imageData = data
                    state.uploadedPhotos.insert(photo.uid)
                }
            }
        }
        try? context.save()
    }

    // MARK: Identifiers

    /// Gives every record a stable uid (older records predate sync) and fixes any duplicates.
    private func ensureUIDs(_ context: ModelContext) {
        var seen = Set<String>()
        func fix(_ uid: inout String) {
            if uid.isEmpty || seen.contains(uid) { uid = UUID().uuidString }
            seen.insert(uid)
        }
        var changed = false
        for x in (try? context.fetch(FetchDescriptor<Room>())) ?? [] { let o = x.uid; fix(&x.uid); changed = changed || o != x.uid }
        for x in (try? context.fetch(FetchDescriptor<Cluster>())) ?? [] { let o = x.uid; fix(&x.uid); changed = changed || o != x.uid }
        for x in (try? context.fetch(FetchDescriptor<Bookcase>())) ?? [] { let o = x.uid; fix(&x.uid); changed = changed || o != x.uid }
        for x in (try? context.fetch(FetchDescriptor<Shelf>())) ?? [] { let o = x.uid; fix(&x.uid); changed = changed || o != x.uid }
        for x in (try? context.fetch(FetchDescriptor<ShelfPhoto>())) ?? [] { let o = x.uid; fix(&x.uid); changed = changed || o != x.uid }
        for x in (try? context.fetch(FetchDescriptor<Book>())) ?? [] { let o = x.uid; fix(&x.uid); changed = changed || o != x.uid }
        if changed {
            applyingRemote = true
            try? context.save()
            applyingRemote = false
        }
    }

    // MARK: Serializing

    private struct Entry { let kind: String; let uid: String; let data: [String: Any]; let hash: String }

    private func snapshot(_ context: ModelContext) -> [String: Entry] {
        var out: [String: Entry] = [:]
        func add(_ kind: String, _ uid: String, _ data: [String: Any]) {
            guard !uid.isEmpty else { return }
            out["\(kind):\(uid)"] = Entry(kind: kind, uid: uid, data: data, hash: Self.fingerprint(data))
        }
        for r in (try? context.fetch(FetchDescriptor<Room>())) ?? [] {
            add("room", r.uid, ["name": r.name, "sortOrder": r.sortOrder, "createdAt": ms(r.createdAt)])
        }
        for k in (try? context.fetch(FetchDescriptor<Cluster>())) ?? [] {
            add("cluster", k.uid, ["roomUid": k.room?.uid ?? "", "name": k.name, "sortOrder": k.sortOrder])
        }
        for c in (try? context.fetch(FetchDescriptor<Bookcase>())) ?? [] {
            add("bookcase", c.uid, ["name": c.name, "code": c.code, "room": c.roomName, "sortOrder": c.sortOrder,
                                    "shelfCount": c.shelfCount, "createdAt": ms(c.createdAt), "clusterUid": c.cluster?.uid ?? ""])
        }
        for s in (try? context.fetch(FetchDescriptor<Shelf>())) ?? [] {
            add("shelf", s.uid, ["bookcaseUid": s.bookcase?.uid ?? "", "number": s.number,
                                 "lastScanned": s.lastScanned.map { ms($0) as Any } ?? NSNull(), "contentsNote": s.contentsNote, "objects": s.objectsJSON])
        }
        for p in (try? context.fetch(FetchDescriptor<ShelfPhoto>())) ?? [] {
            add("photo", p.uid, ["shelfUid": p.shelf?.uid ?? "", "order": p.order, "pixelWidth": p.pixelWidth,
                                 "pixelHeight": p.pixelHeight, "capturedAt": ms(p.capturedAt), "fromVideo": p.fromVideo,
                                 "shelfX0": p.shelfX0, "shelfX1": p.shelfX1])
        }
        for b in (try? context.fetch(FetchDescriptor<Book>())) ?? [] {
            add("book", b.uid, bookData(b))
        }
        return out
    }

    private func bookData(_ b: Book) -> [String: Any] {
        [
            "title": b.title, "authorsText": b.authorsText, "spineText": b.spineText, "graphicNotes": b.graphicNotes,
            "colorHex": b.colorHex, "accentColorHex": b.accentColorHex, "confidence": b.confidence,
            "publisher": b.publisher, "year": b.year, "isbn": b.isbn, "lccn": b.lccn, "lcCallNumber": b.lcCallNumber,
            "lcClass": b.lcClass, "subjectsText": b.subjectsText, "catalogSource": b.catalogSource,
            "catalogStatusRaw": b.catalogStatusRaw, "notes": b.notes, "subtitle": b.subtitle, "edition": b.edition,
            "publicationPlace": b.publicationPlace, "authorHeading": b.authorHeading, "callNumberSource": b.callNumberSource,
            "catalogURL": b.catalogURL, "verified": b.verified, "position": b.position,
            "boxX0": b.boxX0, "boxX1": b.boxX1, "boxY0": b.boxY0, "boxY1": b.boxY1, "dateAdded": ms(b.dateAdded),
            "shelfUid": b.shelf?.uid ?? "", "photoUid": b.photo?.uid ?? "",
            "spineTitle": b.spineTitle, "spineAuthors": b.spineAuthors,
            "physicalDescription": b.physicalDescription, "genresText": b.genresText,
            "tableOfContents": b.tableOfContents, "catalogNotes": b.catalogNotes, "addedEntries": b.addedEntries,
            "recordSource": b.recordSource, "oclcNumber": b.oclcNumber, "callNumberLocal": b.callNumberLocal,
            "callNumberBasis": b.callNumberBasis, "noLCRecord": b.noLCRecord,
            "unpublished": b.unpublished, "unpublishedFormRaw": b.unpublishedFormRaw, "titleDevised": b.titleDevised,
            "offShelfSince": b.offShelfSince.map(ms) ?? 0, "lastAddress": b.lastAddress,
            "titleOriginal": b.titleOriginal, "authorsOriginal": b.authorsOriginal, "language": b.language
        ]
    }

    /// Book fields added with RDA/MARC detail. While empty they are left out of the fingerprint, so
    /// adding them doesn't make every existing book look changed (and overwrite newer web edits).
    private static let optionalBookKeys: Set<String> = [
        "physicalDescription", "genresText", "tableOfContents", "catalogNotes", "addedEntries",
        "recordSource", "oclcNumber", "callNumberLocal", "callNumberBasis", "noLCRecord",
        "unpublished", "unpublishedFormRaw", "titleDevised",
        "offShelfSince", "lastAddress", "titleOriginal", "authorsOriginal", "language"
    ]

    private func ms(_ d: Date) -> Double { (d.timeIntervalSince1970 * 1000).rounded() }

    private static func fingerprint(_ data: [String: Any]) -> String {
        var data = data
        for key in optionalBookKeys {
            if let s = data[key] as? String, s.isEmpty { data.removeValue(forKey: key) }
            else if let b = data[key] as? Bool, !b { data.removeValue(forKey: key) }
            else if let n = data[key] as? Double, n == 0 { data.removeValue(forKey: key) }
        }
        let json = (try? JSONSerialization.data(withJSONObject: data, options: [.sortedKeys])) ?? Data()
        return SHA256.hash(data: json).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Applying remote changes

    /// Applies server changes, parents before children. Returns the keys touched.
    private func apply(_ changes: [[String: Any]], context: ModelContext) -> [String] {
        let order = ["room": 0, "cluster": 1, "bookcase": 2, "shelf": 3, "photo": 4, "book": 5]
        let sorted = changes.sorted { (order[$0["kind"] as? String ?? ""] ?? 9) < (order[$1["kind"] as? String ?? ""] ?? 9) }

        var rooms = Dictionary(((try? context.fetch(FetchDescriptor<Room>())) ?? []).map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        var clusters = Dictionary(((try? context.fetch(FetchDescriptor<Cluster>())) ?? []).map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        var cases = Dictionary(((try? context.fetch(FetchDescriptor<Bookcase>())) ?? []).map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        var shelves = Dictionary(((try? context.fetch(FetchDescriptor<Shelf>())) ?? []).map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        var photos = Dictionary(((try? context.fetch(FetchDescriptor<ShelfPhoto>())) ?? []).map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        var books = Dictionary(((try? context.fetch(FetchDescriptor<Book>())) ?? []).map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })

        var keys: [String] = []
        for c in sorted {
            guard let kind = c["kind"] as? String, let uid = c["uid"] as? String, !uid.isEmpty else { continue }
            keys.append("\(kind):\(uid)")
            let deleted = c["deleted"] as? Bool ?? false
            let d = c["data"] as? [String: Any] ?? [:]

            switch kind {
            case "room":
                if deleted { if let x = rooms.removeValue(forKey: uid) { context.delete(x) }; continue }
                let x = rooms[uid] ?? {
                    let n = Room(name: "", sortOrder: 0); n.uid = uid; context.insert(n); rooms[uid] = n; return n
                }()
                x.name = str(d, "name"); x.sortOrder = int(d, "sortOrder")

            case "cluster":
                if deleted { if let x = clusters.removeValue(forKey: uid) { context.delete(x) }; continue }
                let x = clusters[uid] ?? {
                    let n = Cluster(sortOrder: 0); n.uid = uid; context.insert(n); clusters[uid] = n; return n
                }()
                x.name = str(d, "name"); x.sortOrder = int(d, "sortOrder")
                x.room = rooms[str(d, "roomUid")] ?? x.room

            case "bookcase":
                if deleted { if let x = cases.removeValue(forKey: uid) { context.delete(x) }; continue }
                let x = cases[uid] ?? {
                    let n = Bookcase(name: "", code: "", sortOrder: 0, shelfCount: 1)
                    n.uid = uid; context.insert(n); cases[uid] = n; return n
                }()
                x.name = str(d, "name"); x.code = str(d, "code"); x.room = str(d, "room")
                x.sortOrder = int(d, "sortOrder"); x.shelfCount = max(int(d, "shelfCount"), 1)
                x.cluster = clusters[str(d, "clusterUid")] ?? x.cluster

            case "shelf":
                if deleted { if let x = shelves.removeValue(forKey: uid) { context.delete(x) }; continue }
                let x = shelves[uid] ?? {
                    let n = Shelf(number: int(d, "number")); n.uid = uid; context.insert(n); shelves[uid] = n; return n
                }()
                x.number = int(d, "number")
                x.contentsNote = str(d, "contentsNote")
                // Only when sent: a record from an older version leaves the objects alone.
                if d["objects"] != nil { x.objectsJSON = str(d, "objects") }
                if let t = (d["lastScanned"] as? NSNumber)?.doubleValue { x.lastScanned = Date(timeIntervalSince1970: t / 1000) }
                x.bookcase = cases[str(d, "bookcaseUid")] ?? x.bookcase

            case "photo":
                if deleted { if let x = photos.removeValue(forKey: uid) { context.delete(x) }; continue }
                let x = photos[uid] ?? {
                    let n = ShelfPhoto(order: int(d, "order"), imageData: Data(),
                                       pixelSize: CGSize(width: dbl(d, "pixelWidth"), height: dbl(d, "pixelHeight")),
                                       fromVideo: d["fromVideo"] as? Bool ?? false)
                    n.uid = uid; context.insert(n); photos[uid] = n; return n
                }()
                x.order = int(d, "order")
                x.pixelWidth = dbl(d, "pixelWidth"); x.pixelHeight = dbl(d, "pixelHeight")
                x.shelfX0 = (d["shelfX0"] as? NSNumber)?.doubleValue ?? -1
                x.shelfX1 = (d["shelfX1"] as? NSNumber)?.doubleValue ?? -1
                x.shelf = shelves[str(d, "shelfUid")] ?? x.shelf

            case "book":
                if deleted { if let x = books.removeValue(forKey: uid) { context.delete(x) }; continue }
                let x = books[uid] ?? {
                    let n = Book(title: "", authorsText: "", spineText: "", graphicNotes: "", colorHex: "", accentColorHex: "",
                                 confidence: 0, box: .zero, position: 0)
                    n.uid = uid; context.insert(n); books[uid] = n; return n
                }()
                applyBook(d, to: x)
                // No shelf: the book is "Not on shelf" (an older record always names one).
                let shelfUid = str(d, "shelfUid")
                if shelfUid.isEmpty {
                    x.shelf = nil; x.photo = nil
                } else {
                    x.shelf = shelves[shelfUid] ?? x.shelf
                    x.photo = photos[str(d, "photoUid")] ?? x.photo
                }

            default:
                break
            }
        }
        return keys
    }

    private func applyBook(_ d: [String: Any], to b: Book) {
        b.title = str(d, "title"); b.authorsText = str(d, "authorsText"); b.spineText = str(d, "spineText")
        b.graphicNotes = str(d, "graphicNotes"); b.colorHex = str(d, "colorHex"); b.accentColorHex = str(d, "accentColorHex")
        b.confidence = dbl(d, "confidence"); b.publisher = str(d, "publisher"); b.year = str(d, "year")
        b.isbn = str(d, "isbn"); b.lccn = str(d, "lccn"); b.lcCallNumber = str(d, "lcCallNumber"); b.lcClass = str(d, "lcClass")
        b.subjectsText = str(d, "subjectsText"); b.catalogSource = str(d, "catalogSource")
        b.catalogStatusRaw = str(d, "catalogStatusRaw").isEmpty ? CatalogStatus.pending.rawValue : str(d, "catalogStatusRaw")
        b.notes = str(d, "notes"); b.subtitle = str(d, "subtitle"); b.edition = str(d, "edition")
        b.publicationPlace = str(d, "publicationPlace"); b.authorHeading = str(d, "authorHeading")
        b.callNumberSource = str(d, "callNumberSource"); b.catalogURL = str(d, "catalogURL")
        b.verified = d["verified"] as? Bool ?? false
        b.spineTitle = str(d, "spineTitle"); b.spineAuthors = str(d, "spineAuthors")
        // Newer fields: only when the server sends them, so an older server can't blank them.
        if let v = d["physicalDescription"] as? String { b.physicalDescription = v }
        if let v = d["genresText"] as? String { b.genresText = v }
        if let v = d["tableOfContents"] as? String { b.tableOfContents = v }
        if let v = d["catalogNotes"] as? String { b.catalogNotes = v }
        if let v = d["addedEntries"] as? String { b.addedEntries = v }
        if let v = d["recordSource"] as? String { b.recordSource = v }
        if let v = d["oclcNumber"] as? String { b.oclcNumber = v }
        if let v = d["callNumberBasis"] as? String { b.callNumberBasis = v }
        if let v = d["callNumberLocal"] as? Bool { b.callNumberLocal = v }
        if let v = d["noLCRecord"] as? Bool { b.noLCRecord = v }
        if let v = d["unpublished"] as? Bool { b.unpublished = v }
        if let v = d["unpublishedFormRaw"] as? String { b.unpublishedFormRaw = v }
        if let v = d["titleDevised"] as? Bool { b.titleDevised = v }
        if let t = (d["offShelfSince"] as? NSNumber)?.doubleValue {
            b.offShelfSince = t > 0 ? Date(timeIntervalSince1970: t / 1000) : nil
        }
        if let v = d["lastAddress"] as? String { b.lastAddress = v }
        if let v = d["titleOriginal"] as? String { b.titleOriginal = v }
        if let v = d["authorsOriginal"] as? String { b.authorsOriginal = v }
        if let v = d["language"] as? String { b.language = v }
        b.position = int(d, "position")
        b.boxX0 = dbl(d, "boxX0"); b.boxX1 = dbl(d, "boxX1"); b.boxY0 = dbl(d, "boxY0"); b.boxY1 = dbl(d, "boxY1")
        if let t = (d["dateAdded"] as? NSNumber)?.doubleValue, t > 0 { b.dateAdded = Date(timeIntervalSince1970: t / 1000) }
    }

    private func str(_ d: [String: Any], _ k: String) -> String { d[k] as? String ?? "" }
    private func int(_ d: [String: Any], _ k: String) -> Int { (d[k] as? NSNumber)?.intValue ?? 0 }
    private func dbl(_ d: [String: Any], _ k: String) -> Double { (d[k] as? NSNumber)?.doubleValue ?? 0 }

    // MARK: HTTP

    /// A server address and the token for one library, captured when a piece of work begins.
    private struct Connection { let base: String; let token: String }
    private var connection: Connection { Connection(base: serverURL, token: token) }

    private func request(_ conn: Connection, path: String, method: String, json: [String: Any]? = nil,
                         body: Data? = nil, contentType: String? = nil, auth: Bool = true) async throws -> [String: Any] {
        guard let url = URL(string: conn.base + path) else { throw ServerError(message: "Invalid server address.") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 60
        if auth { req.setValue("Bearer \(conn.token)", forHTTPHeaderField: "Authorization") }
        if let json {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: json)
        } else if let body {
            req.setValue(contentType ?? "application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status) else {
            throw ServerError(message: obj["error"] as? String ?? "The server returned an error (\(status)).")
        }
        return obj
    }

    private func download(_ conn: Connection, path: String) async throws -> Data {
        guard let url = URL(string: conn.base + path) else { throw ServerError(message: "Invalid server address.") }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(conn.token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ServerError(message: "Photo not on server") }
        return data
    }
}

/// The research cache shared on the web companion's server, reached with the current library's
/// connection. Without one, these do nothing.
enum ServerResearchCache {
    private static func connection() -> (base: String, token: String)? {
        let id = UserDefaults.standard.string(forKey: "currentLibraryID") ?? LibraryInfo.defaultID
        let suffix = id == LibraryInfo.defaultID ? "" : ".\(id)"
        let base = UserDefaults.standard.string(forKey: "syncServerURL" + suffix) ?? ""
        let token = KeychainStore.get("sync-token" + suffix) ?? ""
        guard !base.isEmpty, !token.isEmpty else { return nil }
        return (base.hasSuffix("/") ? String(base.dropLast()) : base, token)
    }

    static func get(_ key: String) async -> CatalogRecord? {
        guard let conn = connection(),
              var c = URLComponents(string: conn.base + "/api/research-cache") else { return nil }
        c.queryItems = [URLQueryItem(name: "key", value: key)]
        guard let url = c.url else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Bearer \(conn.token)", forHTTPHeaderField: "Authorization")
        guard let result = try? await URLSession.shared.data(for: req),
              (result.1 as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        let data = result.0
        struct Envelope: Decodable { let record: CachedRecord }
        guard let record = (try? JSONDecoder().decode(Envelope.self, from: data))?.record.record,
              !record.title.isEmpty else { return nil }
        return record
    }

    static func put(_ key: String, record: CatalogRecord) async {
        guard let conn = connection(), let url = URL(string: conn.base + "/api/research-cache") else { return }
        struct Body: Encodable { let key: String; let record: CachedRecord }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue("Bearer \(conn.token)", forHTTPHeaderField: "Authorization")
        req.httpBody = try? JSONEncoder().encode(Body(key: key, record: CachedRecord(record)))
        _ = try? await URLSession.shared.data(for: req)
    }
}
