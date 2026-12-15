import SwiftUI
import AuthenticationServices
import SwiftData
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(\.modelContext) private var context
    @Environment(Router.self) private var router
    @Environment(LibraryManager.self) private var libraries
    @Query(sort: \Bookcase.sortOrder) private var bookcases: [Bookcase]
    @Query(sort: \Room.sortOrder) private var rooms: [Room]
    /// The book count shown under About, counted when Settings opens rather than by loading every book.
    @State private var bookCount = 0

    /// Every book, fetched only when an action needs them.
    private var books: [Book] { (try? context.fetch(FetchDescriptor<Book>())) ?? [] }

    @State private var apiKey = AppSettings.apiKey
    @State private var draftKey = ""
    @State private var drawObjects = AppSettings.drawObjects
    @State private var keyCheck: String?
    @State private var checkingKey = false
    @State private var model = AppSettings.model
    @State private var fastModel = AppSettings.fastModel
    @State private var effort = AppSettings.spineEffort
    @State private var readTextOnDevice = AppSettings.readTextOnDevice
    @State private var exportURL: URL?
    @State private var recataloging = false
    @State private var recatalogProgress = 0
    @State private var deepSearch = AppSettings.deepCatalogSearch
    @State private var recoloring = false
    @State private var exportDoc: LibraryDocument?
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var pendingImport: LibraryArchive?
    @State private var pickingFolder = false
    @State private var autoBackup = BackupManager.automatic
    @State private var backupStatus: String?
    @State private var backingUp = false
    @State private var message: String?
    @State private var recordsURL: URL?
    @State private var exportingRecords = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        LibrariesView()
                    } label: {
                        LabeledContent("Libraries", value: libraries.current.name)
                    }
                }

                Section {
                    NavigationLink {
                        RoomsView()
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Rooms and bookcases")
                            Text("\(rooms.count) room\(rooms.count == 1 ? "" : "s") · \(bookcases.count) bookcase\(bookcases.count == 1 ? "" : "s")")
                                .font(.caption).foregroundStyle(Theme.inkMuted)
                        }
                    }
                } header: {
                    Text("Library layout")
                } footer: {
                    Text("Group bookcases into clusters, and clusters into rooms. The finding aid draws them the way they stand.")
                }

                Section {
                    if apiKey.isEmpty {
                        SecureField("Paste your key (sk-ant-…), then Return", text: $draftKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .onSubmit {
                                let key = draftKey.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !key.isEmpty else { return }
                                AppSettings.apiKey = key
                                apiKey = AppSettings.apiKey
                                draftKey = ""
                                Task { await testKey() }
                            }
                    } else {
                        LabeledContent("API key") {
                            Text("sk-ant-…\(String(apiKey.suffix(4)))").font(Theme.mono(14))
                        }
                    }
                    Button {
                        // iOS may ask once to allow pasting from the clipboard.
                        guard let pasted = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !pasted.isEmpty else {
                            keyCheck = "The clipboard is empty. Copy the key in the Claude Console first."
                            return
                        }
                        AppSettings.apiKey = pasted
                        apiKey = AppSettings.apiKey
                        Task { await testKey() }
                    } label: {
                        Label(apiKey.isEmpty ? "Paste key from clipboard" : "Replace with key from clipboard",
                              systemImage: "doc.on.clipboard")
                    }
                    if !apiKey.isEmpty {
                        Button {
                            Task { await testKey() }
                        } label: {
                            HStack {
                                Text("Test key")
                                Spacer()
                                if checkingKey { ProgressView() }
                            }
                        }
                        .disabled(checkingKey)
                        Button("Remove key", role: .destructive) {
                            AppSettings.apiKey = ""
                            apiKey = ""
                            keyCheck = nil
                        }
                    }
                    if let keyCheck {
                        Text(keyCheck).font(.footnote).foregroundStyle(Theme.inkMuted)
                    }
                    TextField("Model", text: $model)
                        .font(Theme.mono(14))
                        .textInputAutocapitalization(.never)
                        .onChange(of: model) { _, v in AppSettings.model = v }
                    Picker("Spine reading", selection: $effort) {
                        Text("Fast").tag("low")
                        Text("Careful").tag("medium")
                        Text("Most accurate (slow)").tag("high")
                    }
                    .onChange(of: effort) { _, v in AppSettings.spineEffort = v }
                    Toggle("Read spine text on device first (slower)", isOn: $readTextOnDevice)
                        .onChange(of: readTextOnDevice) { _, v in AppSettings.readTextOnDevice = v }
                    Toggle("Look for objects during book scans", isOn: $drawObjects)
                        .onChange(of: drawObjects) { _, v in AppSettings.drawObjects = v }
                    LabeledContent("Simple tasks") {
                        TextField("Model", text: $fastModel)
                            .font(Theme.mono(14))
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: fastModel) { _, v in AppSettings.fastModel = v }
                    }
                    NavigationLink {
                        UsageView()
                    } label: {
                        Label("Claude usage and cost", systemImage: "gauge.with.dots.needle.33percent")
                    }
                } header: {
                    Text("Spine recognition (Claude)")
                } footer: {
                    Text("Shelf photos are sent to the Claude API to identify spines. Each part of a shelf is read once, at the setting chosen here: Fast suits most shelves; Careful and Most accurate take longer and cost more. Bookcase descriptions, class numbers, Ask and shelves scanned as Objects use the simple-task model. A shelf scanned as Objects is marked with what it holds and its objects are drawn in place like books; with Look for objects on, a book scan that finds only objects does the same. Your key is stored in the iOS Keychain on this device only. To change it, copy the new key and tap Replace with key from clipboard; the app saves it and checks it with Claude, which costs nothing.")
                }

                Section {
                    Toggle(isOn: $deepSearch) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Research unmatched books online")
                            Text("Claude searches library catalogs, WorldCat and publisher records when the Library of Congress lookup comes up short. Slower, and uses a little more of your API credit.")
                                .font(.caption).foregroundStyle(Theme.inkMuted)
                        }
                    }
                    .onChange(of: deepSearch) { _, v in AppSettings.deepCatalogSearch = v }
                    Button {
                        Task { await recatalog() }
                    } label: {
                        Label(recataloging ? "Looking up… \(recatalogProgress)" : "Look up all unmatched books again",
                              systemImage: "building.columns")
                    }
                    .disabled(recataloging)
                    NavigationLink {
                        CatalogCheckView()
                    } label: {
                        Label("Check catalog matches", systemImage: "checkmark.shield")
                    }
                    Button {
                        Task { await recomputeColors() }
                    } label: {
                        Label(recoloring ? "Measuring colors…" : "Remeasure spine colors from photos", systemImage: "paintpalette")
                    }
                    .disabled(recoloring)
                    Button { exportURL = CatalogExport.csv(books, libraryName: libraries.current.name) } label: {
                        Label("Export catalog as spreadsheet (CSV)", systemImage: "tablecells")
                    }
                    if let exportURL {
                        ShareLink(item: exportURL) { Label("Share \(exportURL.lastPathComponent)", systemImage: "doc.text") }
                    }
                } header: {
                    Text("Catalog")
                }

                Section {
                    Button {
                        do {
                            let archive = try LibraryArchive.make(from: context)
                            exportDoc = LibraryDocument(data: try archive.encoded())
                            showExporter = true
                        } catch { message = "Export failed: \(error.localizedDescription)" }
                    } label: {
                        Label("Export library to a file", systemImage: "square.and.arrow.up")
                    }
                    Button { pickingFolder = false; showImporter = true } label: {
                        Label("Import a library file", systemImage: "square.and.arrow.down")
                    }
                    Button { exportRecords(.mrc) } label: {
                        Label("Export MARC records (.mrc)", systemImage: "books.vertical")
                    }
                    .disabled(exportingRecords)
                    Button { exportRecords(.marcxml) } label: {
                        Label("Export MARCXML", systemImage: "chevron.left.forwardslash.chevron.right")
                    }
                    .disabled(exportingRecords)
                    Button { exportRecords(.mods) } label: {
                        Label("Export MODS", systemImage: "chevron.left.forwardslash.chevron.right")
                    }
                    .disabled(exportingRecords)
                    if let recordsURL {
                        ShareLink(item: recordsURL) { Label("Share \(recordsURL.lastPathComponent)", systemImage: "doc.text") }
                    }
                } header: {
                    Text("Library file")
                } footer: {
                    Text("A library file holds everything: bookcases, shelves, shelf photos and every catalog record. Use it to move your library to another iPhone or keep a copy. MARC, MARCXML and MODS files hold the catalog records only, for library software such as Zotero or a library system.")
                }

                Section {
                    if BackupManager.isConfigured {
                        LabeledContent("Folder", value: BackupManager.folderName ?? "Unavailable")
                        Toggle("Back up automatically (daily)", isOn: $autoBackup)
                            .onChange(of: autoBackup) { _, v in BackupManager.automatic = v }
                        Button {
                            Task { await backUpNow() }
                        } label: {
                            Label(backingUp ? "Backing up…" : "Back up now", systemImage: "icloud.and.arrow.up")
                        }
                        .disabled(backingUp)
                        if let last = BackupManager.lastBackup(for: libraries.currentID) {
                            LabeledContent("Last backup", value: last.formatted(date: .abbreviated, time: .shortened))
                        }
                        Button("Choose a different folder") { pickingFolder = true; showImporter = true }
                    } else {
                        Button { pickingFolder = true; showImporter = true } label: {
                            Label("Choose an iCloud Drive folder", systemImage: "icloud")
                        }
                    }
                    if let backupStatus { Text(backupStatus).font(.caption).foregroundStyle(Theme.inkMuted) }
                } header: {
                    Text("iCloud backup")
                } footer: {
                    Text("Pick or create a folder in iCloud Drive (for example iCloud Drive › Shelfback). Backups are saved there and sync to your other devices; each library is backed up separately and its ten most recent backups are kept. To restore, use Import a library file and choose a backup.")
                }

                AccountSection()

                WebCompanionSection()

                Section("About") {
                    NavigationLink { AboutView() } label: {
                        LabeledContent("About Shelfback", value: "Version \(AboutView.version)")
                    }
                    LabeledContent("Books", value: "\(bookCount)")
                        .onAppear { bookCount = (try? context.fetchCount(FetchDescriptor<Book>())) ?? 0 }
                    LabeledContent("Address format", value: "Room–Cluster–Case–Shelf–Book")
                    Text("Addresses read room, cluster, bookcase, shelf counted from the top, then position counted from the left. LIV-A-2-3-07 is the seventh book on the third shelf of the second bookcase in cluster A of the living room.")
                        .font(.caption).foregroundStyle(Theme.inkMuted)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.ground)
            .navigationTitle("Settings")
            .fileExporter(isPresented: $showExporter, document: exportDoc, contentType: .json,
                          defaultFilename: "Shelfback Library (\(BackupManager.fileSafe(libraries.current.name))) \(Date().formatted(.iso8601.year().month().day()))") { result in
                if case .failure(let e) = result { message = "Export failed: \(e.localizedDescription)" }
            }
            // One importer serves both jobs (SwiftUI honors only one fileImporter per view).
            .fileImporter(isPresented: $showImporter, allowedContentTypes: pickingFolder ? [.folder] : [.json]) { result in
                switch result {
                case .success(let url) where pickingFolder:
                    do {
                        try BackupManager.setFolder(url)
                        backupStatus = "Backups will be saved to “\(url.lastPathComponent)”."
                        Task { await backUpNow() }
                    } catch { backupStatus = "Couldn't use that folder: \(error.localizedDescription)" }
                case .success(let url):
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    do { pendingImport = try LibraryArchive.decode(Data(contentsOf: url)) }
                    catch { message = "That file isn't a Shelfback library." }
                case .failure(let e):
                    message = e.localizedDescription
                }
            }
            .confirmationDialog("Import \(pendingImport?.bookCount ?? 0) books in \(pendingImport?.bookcases.count ?? 0) bookcases?",
                                isPresented: Binding(get: { pendingImport != nil }, set: { if !$0 { pendingImport = nil } }),
                                titleVisibility: .visible) {
                Button("Add to my library") { runImport(replacing: false) }
                Button("Replace my library", role: .destructive) { runImport(replacing: true) }
            } message: {
                Text("Adding keeps your current bookcases; clashing bookcase codes get a number added. Replacing deletes the current library first.")
            }
            .alert("Shelfback", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK") { message = nil }
            } message: { Text(message ?? "") }
        }
    }

    /// Writes every book's record as MARC (ISO 2709), MARCXML or MODS, then offers it to share.
    @MainActor private func exportRecords(_ format: MARCExport.Format) {
        // Records use each book's uid as their control number (001).
        var assigned = false
        let all = books
        for b in all where b.uid.isEmpty { b.uid = UUID().uuidString; assigned = true }
        if assigned { try? context.save() }
        let snapshots = all.map(BookSnapshot.init)
        exportingRecords = true
        recordsURL = nil
        Task {
            let url = await offMain { MARCExport.write(snapshots, format: format) }
            exportingRecords = false
            if let url { recordsURL = url } else { message = "Export failed." }
        }
    }

    private func recatalog() async {
        recataloging = true
        defer { recataloging = false }
        let service = CatalogService()
        // Unpublished items have nothing to find.
        let pending = books.filter { $0.catalogStatus != .matched && !$0.title.isEmpty && !$0.unpublished }
        for book in pending {
            let clues = BookClues(title: book.title,
                                  authors: book.authorsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) },
                                  publisher: book.publisher, spineText: book.spineText,
                                  designNotes: book.graphicNotes, isbn: book.isbn)
            if let r = await service.lookup(clues, deep: AppSettings.deepCatalogSearch) {
                // A locally assigned call number is kept; "Look up again" on the book asks before replacing it.
                apply(r, to: book, keepingCallNumber: book.callNumberLocal)
            } else if !book.callNumberLocal && !book.noLCRecord {
                book.catalogStatus = .notFound
            }
            recatalogProgress += 1
            try? context.save()
        }
        recatalogProgress = 0
    }

    /// Re-measures every spine's color from its shelf photo with the current method.
    private func recomputeColors() async {
        recoloring = true
        defer { recoloring = false }
        let photos = (try? context.fetch(FetchDescriptor<ShelfPhoto>())) ?? []
        for photo in photos where !photo.books.isEmpty {
            let data = photo.imageData
            let boxes = photo.books.map(\.box)
            let colors: [String?] = await offMain {
                guard let ui = UIImage(data: data), let cg = ui.cgImage else { return boxes.map { _ in nil } }
                return boxes.map { ImageUtils.averageColorHex(cg, normalized: $0) }
            }
            for (book, color) in zip(photo.books, colors) { if let color { book.colorHex = color } }
        }
        try? context.save()
        message = "Spine colors updated for \(books.count) books."
    }

    private func backUpNow() async {
        backingUp = true
        defer { backingUp = false }
        do {
            let name = try await BackupManager.backUp(context: context)
            backupStatus = "Saved “\(name)”."
        } catch {
            backupStatus = "Backup failed: \(error.localizedDescription)"
        }
    }

    @MainActor private func runImport(replacing: Bool) {
        guard let archive = pendingImport else { return }
        pendingImport = nil
        if replacing { router.highlighted = nil }
        do {
            try archive.restore(into: context, replacing: replacing)
            message = "Imported \(archive.bookCount) books."
        } catch {
            message = "Import failed: \(error.localizedDescription)"
        }
    }

    /// Asks the API for its model list, which costs nothing, to see whether the key is accepted.
    @MainActor
    private func testKey() async {
        checkingKey = true
        defer { checkingKey = false }
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/models?limit=1")!)
        request.setValue(AppSettings.apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        request.timeoutInterval = 20
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200: keyCheck = "Key works."
            case 401: keyCheck = "Claude didn't accept this key. Check in the Claude Console that it is active, then paste it again."
            case 403: keyCheck = "This key isn't allowed to use the API. Check its workspace and permissions in the Claude Console."
            case let code: keyCheck = "Couldn't confirm the key (error \(code)). Try again in a moment."
            }
        } catch {
            keyCheck = "Couldn't reach Claude: \(error.localizedDescription)"
        }
    }
}

/// Create or edit a bookcase.
struct BookcaseEditor: View {
    let bookcase: Bookcase?
    let nextOrder: Int
    /// The cluster a new bookcase goes into (defaults to the first cluster of the first room).
    var preset: Cluster? = nil
    let onSave: (Bookcase) -> Void

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Room.sortOrder) private var rooms: [Room]
    @State private var name = ""
    @State private var roomID: PersistentIdentifier?
    @State private var clusterID: PersistentIdentifier?
    @State private var shelves = 5
    @State private var clearing: Shelf?
    @State private var deleting: Shelf?
    @State private var refusal: String?
    @Environment(Router.self) private var router
    @Environment(ScanQueue.self) private var queue

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Room", selection: $roomID) {
                        ForEach(rooms) { room in
                            Text(room.name.isEmpty ? "Room" : room.name).tag(Optional(room.persistentModelID))
                        }
                    }
                    .onChange(of: roomID) { _, _ in
                        // Keep the cluster within the chosen room.
                        let clusters = selectedRoom?.orderedClusters ?? []
                        if !clusters.contains(where: { $0.persistentModelID == clusterID }) {
                            clusterID = clusters.first?.persistentModelID
                        }
                    }
                    Picker("Cluster", selection: $clusterID) {
                        ForEach(selectedRoom?.orderedClusters ?? []) { c in
                            Text(c.displayName).tag(Optional(c.persistentModelID))
                        }
                    }
                } header: {
                    Text("Where it stands")
                } footer: {
                    Text(clusterID == nil ? "This room has no clusters yet. Add one under Settings › Rooms and bookcases."
                                          : "Add rooms and clusters under Settings › Rooms and bookcases.")
                }
                Section {
                    TextField("Name (e.g. Left of the fireplace)", text: $name)
                    LabeledContent("Code") {
                        Text(code).font(Theme.mono(17, weight: .bold)).foregroundStyle(Theme.signal)
                    }
                    Stepper("Shelves: \(shelves)", value: $shelves, in: 1...14)
                } footer: {
                    Text("The code is set by where the bookcase stands: the room's first three letters, the cluster's letter in the room, and the bookcase's number in the cluster. It begins every address on this bookcase.")
                }
                if let bc = bookcase {
                    Section {
                        ForEach(bc.orderedShelves) { shelf in
                            HStack {
                                Text("Shelf \(shelf.number)")
                                Spacer()
                                Text(shelfSummary(shelf)).font(.caption).foregroundStyle(Theme.inkMuted)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button { ask(delete: shelf) } label: { Label("Delete", systemImage: "trash") }.tint(.red)
                                if !shelf.books.isEmpty || !shelf.photos.isEmpty || shelf.holdsNonBooks {
                                    Button { ask(clear: shelf) } label: { Label("Clear", systemImage: "eraser") }.tint(.orange)
                                }
                            }
                        }
                    } header: {
                        Text("Shelves")
                    } footer: {
                        Text("Swipe left on a shelf to clear it (its books and photos are removed; the shelf stays) or delete it (the shelves below move up one number).")
                    }
                }
                Section("Preview") {
                    HStack {
                        AddressBadge(address: "\(code)-1-01", large: true)
                        Spacer()
                        Text("first book, top shelf").font(.caption).foregroundStyle(Theme.inkMuted)
                    }
                }
            }
            .navigationTitle(bookcase == nil ? "New bookcase" : "Edit bookcase")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).disabled(clusterID == nil) }
            }
            .confirmationDialog("Clear this shelf?", isPresented: Binding(get: { clearing != nil }, set: { if !$0 { clearing = nil } }),
                                titleVisibility: .visible, presenting: clearing) { shelf in
                Button("Clear shelf \(shelf.label)", role: .destructive) { clearShelf(shelf, context: context, router: router) }
            } message: { shelf in
                Text("Its \(shelf.books.count) books move to Not on shelf with their records, and its \(shelf.photos.count) photos are removed. The empty shelf stays, ready to scan again.")
            }
            .confirmationDialog("Delete this shelf?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { shelf in
                Button("Delete shelf \(shelf.label)", role: .destructive) {
                    deleteShelf(shelf, context: context, router: router)
                    if let bc = bookcase { shelves = bc.shelfCount }
                }
            } message: { shelf in
                Text(deleteShelfMessage(shelf))
            }
            .alert("Can't change this shelf", isPresented: Binding(get: { refusal != nil }, set: { if !$0 { refusal = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(refusal ?? "") }
            .onAppear {
                LibraryLayout.ensureDefault(context)
                if let bc = bookcase {
                    name = bc.name; shelves = bc.shelfCount
                    clusterID = bc.cluster?.persistentModelID
                }
                if clusterID == nil { clusterID = (preset ?? rooms.first?.orderedClusters.first)?.persistentModelID }
                let cluster = clusterID.flatMap { context.model(for: $0) as? Cluster }
                roomID = (cluster?.room ?? rooms.first)?.persistentModelID
            }
        }
    }

    private var selectedRoom: Room? { rooms.first { $0.persistentModelID == roomID } }
    private var selectedCluster: Cluster? { clusterID.flatMap { context.model(for: $0) as? Cluster } }

    /// The code from where the bookcase will stand. A bookcase kept in its cluster keeps its code;
    /// one added or moved takes the next number in the chosen cluster.
    private var code: String {
        guard let cluster = selectedCluster else { return bookcase?.code ?? "—" }
        if let bc = bookcase, bc.cluster === cluster { return bc.code }
        return LibraryLayout.nextCode(in: cluster, context: context)
    }

    private func shelfSummary(_ shelf: Shelf) -> String {
        if shelf.holdsNonBooks { return shelf.contentsNote }
        return shelf.books.isEmpty ? "Empty" : "\(shelf.books.count) book\(shelf.books.count == 1 ? "" : "s")"
    }

    private func ask(clear shelf: Shelf) {
        if let reason = shelfEditBlockedReason(shelf, queue: queue, deleting: false) { refusal = reason } else { clearing = shelf }
    }

    private func ask(delete shelf: Shelf) {
        if let reason = shelfEditBlockedReason(shelf, queue: queue, deleting: true) { refusal = reason } else { deleting = shelf }
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let bc: Bookcase
        if let existing = bookcase {
            bc = existing
            bc.shelfCount = shelves
        } else {
            bc = Bookcase(name: "", code: code, sortOrder: nextOrder, shelfCount: shelves)
            context.insert(bc)
        }
        if let cluster = selectedCluster { LibraryLayout.assign(bc, to: cluster) }
        LibraryLayout.recode(context)
        bc.name = trimmed.isEmpty ? "Bookcase \(bc.code)" : trimmed
        bc.syncShelves(in: context)
        try? context.save()
        onSave(bc)
        dismiss()
    }
}

enum CatalogExport {
    static func csv(_ books: [Book], libraryName: String = "") -> URL? {
        let header = ["Address", "Title", "Subtitle", "Authors", "Main Entry", "Edition", "Place", "Publisher", "Year",
                      "LC Call Number", "LC Class", "Call Number Source", "ISBN", "LCCN", "Subjects",
                      "Bookcase", "Room", "Shelf", "Position", "Catalog Status", "Confirmed", "Notes",
                      "Description", "Genres", "Contents", "Catalog Notes", "Other Names", "Record Source", "OCLC Number",
                      "Call Number Assigned Locally", "Call Number Basis", "No LC Record",
                      "Unpublished", "Unpublished Form", "Title Devised"]
        func esc(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        let sorted = books.sorted { LCCallNumber.sortKey($0.lcCallNumber) < LCCallNumber.sortKey($1.lcCallNumber) }
        var lines = [header.map(esc).joined(separator: ",")]
        for b in sorted {
            var row: [String] = [b.address, b.title, b.subtitle, b.authorsText, b.authorHeading, b.edition,
                                 b.publicationPlace, b.publisher, b.year, b.lcCallNumber, b.lcClass, b.callNumberSource,
                                 b.isbn, b.lccn, b.subjectsText, b.shelf?.bookcase?.name ?? "", b.shelf?.bookcase?.roomName ?? "",
                                 "\(b.shelf?.number ?? 0)", "\(b.position)", b.catalogStatusRaw, b.verified ? "yes" : "no", b.notes]
            let local: String = b.callNumberLocal ? "yes" : "no"
            let noLC: String = b.noLCRecord ? "yes" : "no"
            row += [b.physicalDescription, b.genresText, b.tableOfContents, b.catalogNotes, b.addedEntries,
                    b.recordSource, b.oclcNumber, local, b.callNumberBasis, noLC,
                    b.unpublished ? "yes" : "no", b.unpublished ? b.unpublishedForm.label : "", b.titleDevised ? "yes" : "no"]
            lines.append(row.map(esc).joined(separator: ","))
        }
        let fileName = libraryName.isEmpty ? "Shelfback-catalog.csv" : "Shelfback catalog (\(BackupManager.fileSafe(libraryName))).csv"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        do { try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8); return url }
        catch { return nil }
    }
}

/// Signing in to a Shelfback account with Apple, the account's libraries, signing a browser in to
/// all of them, and deleting the account.
struct AccountSection: View {
    @Environment(LibraryManager.self) private var libraryManager
    @State private var account = AccountManager.shared
    @State private var server = ""
    @State private var nonce = ""
    @State private var working: String?
    @State private var message: String?
    @State private var signIn: (code: String, url: URL?, expires: Date)?
    @State private var confirmSignOut = false
    @State private var confirmDelete = false

    var body: some View {
        Section {
            if account.isSignedIn {
                if let u = account.user {
                    LabeledContent("Signed in as", value: u.name.isEmpty ? (u.email.isEmpty ? "Apple ID" : u.email) : u.name)
                    if !u.email.isEmpty && !u.name.isEmpty { LabeledContent("Email", value: u.email) }
                }
                LabeledContent("Server", value: account.server.replacingOccurrences(of: "https://", with: ""))
                ForEach(account.libraries) { remote in
                    if let local = account.localLibrary(for: remote, among: libraryManager.libraries) {
                        LabeledContent(remote.name) {
                            if local.id == libraryManager.currentID { Text("Open").foregroundStyle(Theme.signal) }
                            else { Button("Open") { libraryManager.open(local.id) } }
                        }
                    } else {
                        LabeledContent(remote.name) {
                            Button(working == remote.id ? "Downloading…" : "Download") { restore(remote) }
                                .disabled(working != nil)
                        }
                    }
                }
                if !account.isOnAccount(libraryManager.currentID) {
                    Button { addCurrent() } label: {
                        Label(working == "add" ? "Adding…" : "Add \(libraryManager.current.name) to your account", systemImage: "plus.circle")
                    }
                    .disabled(working != nil)
                }
                Button {
                    Task {
                        working = "code"; defer { working = nil }
                        do { signIn = try await account.browserSignIn() } catch { message = error.localizedDescription }
                    }
                } label: {
                    Label(working == "code" ? "Getting a code…" : "Sign in a browser", systemImage: "laptopcomputer")
                }
                .disabled(account.libraries.isEmpty || working != nil)
                if let signIn {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("On your computer, open the web companion and enter:").font(.caption).foregroundStyle(Theme.inkMuted)
                        Text(signIn.code).font(Theme.mono(34, weight: .black)).foregroundStyle(Theme.signal)
                        Text("Expires at \(signIn.expires.formatted(date: .omitted, time: .shortened)). The browser can then add a passkey, so it won't need a code again.")
                            .font(.caption2).foregroundStyle(Theme.inkMuted)
                        if let url = signIn.url {
                            ShareLink(item: url) { Label("Send the sign-in link to your computer", systemImage: "square.and.arrow.up") }
                                .font(.footnote)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Button("Sign out") { confirmSignOut = true }
                Button("Delete account", role: .destructive) { confirmDelete = true }
            } else {
                TextField("Server, e.g. https://shelfback.app", text: $server)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                SignInWithAppleButton(.signIn) { request in
                    nonce = AccountManager.makeNonce()
                    request.requestedScopes = [.fullName, .email]
                    request.nonce = AccountManager.sha256(nonce)
                } onCompletion: { result in
                    switch result {
                    case .success(let auth):
                        guard let credential = auth.credential as? ASAuthorizationAppleIDCredential else { return }
                        Task {
                            working = "signin"; defer { working = nil }
                            do {
                                try await account.signIn(server: server, credential: credential, nonce: nonce)
                                message = account.libraries.isEmpty ? "Signed in. Connect a library below, or add this one, to keep it on your account." : nil
                            } catch { message = error.localizedDescription }
                        }
                    case .failure(let error):
                        if (error as? ASAuthorizationError)?.code != .canceled { message = error.localizedDescription }
                    }
                }
                .signInWithAppleButtonStyle(.white)
                .frame(height: 44)
                .disabled(server.trimmingCharacters(in: .whitespaces).isEmpty || working != nil)
                if working == "signin" { ProgressView() }
            }
            if let message { Text(message).font(.caption).foregroundStyle(Theme.inkMuted) }
            if let e = account.lastError { Text(e).font(.caption).foregroundStyle(.red) }
        } header: {
            Text("Account")
        } footer: {
            Text(account.isSignedIn
                 ? "Your libraries belong to your account, not to this iPhone. Sign in on another iPhone to download them, or sign a browser in to all of them at once."
                 : "Sign in with Apple to keep your libraries on your account. You can then sign in on a new iPhone to get them back, and sign in on the web with a passkey instead of a code.")
        }
        .task {
            if server.isEmpty {
                server = account.server.isEmpty ? SyncManager.suggestedServer(for: libraryManager.currentID, among: libraryManager.libraries.map(\.id)) : account.server
            }
            await account.checkAppleCredential()
            await account.refresh()
        }
        .confirmationDialog("Sign out of your Shelfback account?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { Task { await account.signOut(); signIn = nil } }
        } message: {
            Text("Your libraries stay on this iPhone and keep syncing with the web companion.")
        }
        .confirmationDialog("Delete your Shelfback account?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete account and its libraries on the server", role: .destructive) { delete(libraries: true) }
            Button("Delete account only", role: .destructive) { delete(libraries: false) }
        } message: {
            Text("Deleting the account signs out every browser and removes your Apple ID link. You can also delete the libraries and photos stored on the server; the libraries on this iPhone are kept either way.")
        }
    }

    private func restore(_ remote: AccountManager.RemoteLibrary) {
        Task {
            working = remote.id; defer { working = nil }
            do {
                let info = try await account.restore(remote)
                message = "\(remote.name) is on this iPhone. Its books and photos download when you open it."
                if libraryManager.switchBlockedReason == nil { libraryManager.open(info.id) }
            } catch { message = error.localizedDescription }
        }
    }

    private func addCurrent() {
        Task {
            working = "add"; defer { working = nil }
            let id = libraryManager.currentID
            do {
                if SyncManager.isConnected(libraryID: id) {
                    guard SyncManager.normalize(SyncManager.serverURL(libraryID: id)) == account.server else {
                        message = "This library syncs with a different server. Disconnect it under Web companion, then add it here."
                        return
                    }
                    try await account.claim(libraryID: id)
                } else if let container = libraryManager.container {
                    try await SyncManager.shared.connect(server: account.server, signupCode: "", name: libraryManager.current.name,
                                                         context: container.mainContext)
                }
                await account.refresh()
                message = "\(libraryManager.current.name) is on your account."
            } catch { message = error.localizedDescription }
        }
    }

    private func delete(libraries: Bool) {
        Task {
            do { try await account.deleteAccount(deleteLibraries: libraries); signIn = nil; message = "Your account has been deleted." }
            catch { message = error.localizedDescription }
        }
    }
}

/// Pairs this iPhone with a Shelfback server so the catalog can be searched and edited on the web.
struct WebCompanionSection: View {
    @Environment(\.modelContext) private var context
    @Environment(LibraryManager.self) private var libraries
    @State private var sync = SyncManager.shared
    @State private var server = SyncManager.shared.serverURL
    @State private var signupCode = ""
    @State private var name = SyncManager.shared.libraryName
    @State private var working = false
    @State private var message: String?
    @State private var signIn: (code: String, url: URL?, expires: Date)?
    @State private var confirmDisconnect = false

    var body: some View {
        Section {
            if sync.isConnected {
                LabeledContent("Server", value: sync.serverURL.replacingOccurrences(of: "https://", with: ""))
                LabeledContent("Status") {
                    if sync.isSyncing { ProgressView() }
                    else if let e = sync.lastError { Text(e).foregroundStyle(.red).font(.caption) }
                    else if let t = sync.lastSync { Text("Synced \(t.formatted(date: .omitted, time: .shortened))") }
                    else { Text("Not yet synced") }
                }
                Button("Sync now") { Task { await sync.sync(context: context) } }.disabled(sync.isSyncing)
                Button {
                    Task {
                        working = true
                        defer { working = false }
                        do { signIn = try await sync.browserSignIn() } catch { message = error.localizedDescription }
                    }
                } label: {
                    Label(working ? "Getting a code…" : "Sign in a browser", systemImage: "laptopcomputer")
                }
                if let signIn {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("On your computer, open the web companion and enter:").font(.caption).foregroundStyle(Theme.inkMuted)
                        Text(signIn.code).font(Theme.mono(34, weight: .black)).foregroundStyle(Theme.signal)
                        Text("Expires at \(signIn.expires.formatted(date: .omitted, time: .shortened))").font(.caption2).foregroundStyle(Theme.inkMuted)
                        if let url = signIn.url {
                            ShareLink(item: url) { Label("Send the sign-in link to your computer", systemImage: "square.and.arrow.up") }
                                .font(.footnote)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Button("Disconnect this iPhone", role: .destructive) { confirmDisconnect = true }
            } else {
                TextField("Server, e.g. http://Your-Mac.local:8787", text: $server)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                TextField("Library name", text: $name)
                TextField("Signup code (if the server requires one)", text: $signupCode)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button {
                    Task {
                        working = true
                        defer { working = false }
                        do {
                            try await sync.connect(server: server, signupCode: signupCode, name: name, context: context)
                            message = "Connected. Your catalog is uploading; it stays in sync from now on."
                        } catch { message = error.localizedDescription }
                    }
                } label: {
                    Label(working ? "Connecting…" : "Connect", systemImage: "link")
                }
                .disabled(server.trimmingCharacters(in: .whitespaces).isEmpty || working)
            }
            if let message { Text(message).font(.caption).foregroundStyle(Theme.inkMuted) }
        } header: {
            Text("Web companion")
        } footer: {
            Text(sync.isConnected
                 ? "Your catalog syncs with the server automatically: when the app opens, after every change, and every minute while it's in use. Confirmations and corrections made on the web appear here on the next sync."
                 : "Connect to a Shelfback server to search, confirm and correct your catalog in a web browser. See the server's README for how to run one.")
        }
        .onAppear {
            // A library not yet connected is offered the server another library uses, and its own name.
            if server.isEmpty {
                server = SyncManager.suggestedServer(for: libraries.currentID, among: libraries.libraries.map(\.id))
            }
            if name.isEmpty { name = libraries.current.name }
        }
        .confirmationDialog("Disconnect from the web companion?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { sync.disconnect(); signIn = nil }
        } message: {
            Text("Your catalog stays on this iPhone. The copy on the server is kept until you delete it there.")
        }
    }
}

/// Tokens and approximate cost of Claude requests made from this iPhone, by month and feature.
struct UsageView: View {
    private enum Period: String, CaseIterable, Identifiable {
        case thisMonth = "This month", lastMonth = "Last month", allTime = "All time"
        var id: String { rawValue }
    }

    @State private var period: Period = .thisMonth
    @State private var store = UsageMeter.shared.snapshot()
    @State private var confirmReset = false

    private var months: [String] {
        let now = Date()
        switch period {
        case .thisMonth: return [UsageMeter.monthKey(now)]
        case .lastMonth:
            let last = Calendar(identifier: .gregorian).date(byAdding: .month, value: -1, to: now) ?? now
            return [UsageMeter.monthKey(last)]
        case .allTime: return Array(store.months.keys)
        }
    }

    private var byFeature: [(ClaudeFeature, UsageCounts)] {
        ClaudeFeature.allCases.compactMap { f in
            var c = UsageCounts()
            for m in months { if let x = store.months[m]?[f.rawValue] { c.add(x) } }
            return c.calls > 0 ? (f, c) : nil
        }
    }

    private var total: UsageCounts { byFeature.reduce(into: UsageCounts()) { $0.add($1.1) } }

    private var scans: Int {
        period == .allTime ? store.scans.values.reduce(0, +) : months.reduce(0) { $0 + (store.scans[$1] ?? 0) }
    }

    var body: some View {
        Form {
            Picker("Period", selection: $period) {
                ForEach(Period.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)

            Section {
                LabeledContent("Approximate cost", value: dollars(total.cost))
                LabeledContent("Requests", value: "\(total.calls)")
                LabeledContent("Tokens", value: tokens(total.tokens))
                if total.searches > 0 { LabeledContent("Web searches", value: "\(total.searches)") }
                if scans > 0, let scan = byFeature.first(where: { $0.0 == .scan })?.1 {
                    LabeledContent("Per shelf scan", value: dollars(scan.cost / Double(scans)))
                }
                if let research = byFeature.first(where: { $0.0 == .research })?.1, research.calls > 0 {
                    LabeledContent("Per catalog research", value: dollars(research.cost / Double(research.calls)))
                }
            } footer: {
                Text("Estimated from published per-token prices; your Anthropic Console shows what is actually billed. Counts requests made from this iPhone only.")
            }

            if !byFeature.isEmpty {
                Section("By feature") {
                    ForEach(byFeature, id: \.0) { item in
                        let (f, c) = item
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(f.label)
                                Spacer()
                                Text(dollars(c.cost)).font(Theme.mono(14))
                            }
                            Text("\(c.calls) request\(c.calls == 1 ? "" : "s") · \(tokens(c.input + c.cacheRead + c.cacheWrite)) in · \(tokens(c.output)) out\(c.searches > 0 ? " · \(c.searches) searches" : "")")
                                .font(.caption)
                                .foregroundStyle(Theme.inkMuted)
                        }
                    }
                }
            }

            Section {
                Button("Reset counts", role: .destructive) { confirmReset = true }
            }
        }
        .navigationTitle("Claude usage")
        .onAppear { store = UsageMeter.shared.snapshot() }
        .confirmationDialog("Reset the usage counts on this iPhone?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset", role: .destructive) { UsageMeter.shared.reset(); store = UsageMeter.shared.snapshot() }
        }
    }

    private func dollars(_ v: Double) -> String {
        v < 0.01 && v > 0 ? "< $0.01" : String(format: "$%.2f", v)
    }

    private func tokens(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1_000_000)
            : n >= 1_000 ? String(format: "%.1fk", Double(n) / 1_000) : "\(n)"
    }
}


// MARK: - About

/// Authorship, copyright and credits.
struct AboutView: View {
    static var version: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "–"
        let b = info?["CFBundleVersion"] as? String ?? ""
        return b.isEmpty || b == v ? v : "\(v) (\(b))"
    }

    private static let year = Calendar.current.component(.year, from: .now)

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Shelfback").font(Theme.display(34))
                    Text("A finding aid for a home library").font(.callout).foregroundStyle(Theme.inkMuted)
                    Text("Version \(Self.version)").font(Theme.mono(12)).foregroundStyle(Theme.inkMuted)
                }
                .padding(.vertical, 6)
            }
            Section("Author") {
                Text("Designed and created by Andrei Harwell.")
            }
            Section("Copyright") {
                Text("© 2026\(Self.year > 2026 ? "–\(Self.year)" : "") Andrei Harwell. All rights reserved.")
                Text("Shelfback, its iPhone app, web companion and server software are the work of Andrei Harwell and may not be copied, modified or distributed without permission. Your catalog, photographs and notes belong to you.")
                    .font(.footnote).foregroundStyle(Theme.inkMuted)
            }
            Section("Credits") {
                Text("Catalog records come from the Library of Congress, Open Library, Google Books, HathiTrust and other library catalogs, under their own terms. Spine reading, catalog research and Ask use Claude, by Anthropic. Call numbers follow the Library of Congress Classification; descriptions follow RDA and MARC 21.")
                    .font(.footnote)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.ground)
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
}
