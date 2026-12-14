import SwiftUI

/// The libraries on this iPhone: switch between them, add, rename and delete. Never opens a
/// library other than the current one; deleting another library only needs its files and, for
/// the web companion, its stored server and token.
struct LibrariesView: View {
    @Environment(LibraryManager.self) private var libraries
    @State private var creating = false
    @State private var renaming: LibraryInfo?
    @State private var showRename = false
    @State private var newName = ""
    @State private var deleting: LibraryInfo?
    @State private var showDelete = false
    @State private var working = false

    var body: some View {
        List {
            if libraries.container == nil {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("“\(libraries.current.name)” couldn't be opened", systemImage: "exclamationmark.triangle")
                            .font(.headline)
                        Text(libraries.openError ?? "")
                            .font(.caption).foregroundStyle(Theme.inkMuted)
                    }
                    Button("Try again") { libraries.reopen() }
                } footer: {
                    Text("Its data has been left as it is. You can open another library meanwhile.")
                }
            }

            Section {
                ForEach(libraries.libraries) { library in
                    Button {
                        libraries.open(library.id)
                    } label: {
                        row(library)
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button {
                            deleting = library
                            showDelete = true
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        .tint(.red)
                        Button {
                            renaming = library
                            newName = library.name
                            showRename = true
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        .tint(.gray)
                    }
                }
            } footer: {
                Text("Each library has its own rooms, bookcases, books, backups and web companion. Your Claude settings are shared by all of them. Swipe a library to rename or delete it.")
            }

            Section {
                Button {
                    if let reason = libraries.switchBlockedReason { libraries.notice = reason } else { creating = true }
                } label: {
                    Label("New Library", systemImage: "plus")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.ground)
        .navigationTitle("Libraries")
        .disabled(working)
        .newLibraryPrompt(isPresented: $creating)
        .alert("Rename Library", isPresented: $showRename, presenting: renaming) { library in
            TextField("Name", text: $newName)
            Button("Rename") { rename(library) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete “\(deleting?.name ?? "")” from this iPhone?",
                            isPresented: $showDelete, titleVisibility: .visible, presenting: deleting) { library in
            Button("Delete", role: .destructive) { delete(library, fromServer: false) }
            if SyncManager.isConnected(libraryID: library.id) {
                Button("Delete here and from the web companion", role: .destructive) { delete(library, fromServer: true) }
            }
        } message: { _ in
            Text("Its bookcases, books and photos will be removed. This can't be undone.")
        }
    }

    @MainActor
    private func row(_ library: LibraryInfo) -> some View {
        let server = SyncManager.isConnected(libraryID: library.id) ? SyncManager.serverURL(libraryID: library.id) : ""
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(library.name).foregroundStyle(Theme.ink)
                if !server.isEmpty {
                    Text("Web companion · " + server.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: ""))
                        .font(.caption).foregroundStyle(Theme.inkMuted)
                        .lineLimit(1)
                }
            }
            Spacer()
            if library.id == libraries.currentID {
                Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Theme.signal)
            }
        }
        .contentShape(Rectangle())
    }

    @MainActor
    private func rename(_ library: LibraryInfo) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != library.name else { return }
        let manager = libraries
        Task { @MainActor in
            if let note = await manager.rename(library.id, to: name) { manager.notice = note }
        }
    }

    @MainActor
    private func delete(_ library: LibraryInfo, fromServer: Bool) {
        let manager = libraries
        if let reason = manager.deletionBlockedReason(library.id) { manager.notice = reason; return }
        guard fromServer else {
            do { try manager.delete(library.id) } catch { manager.notice = error.localizedDescription }
            return
        }
        working = true
        Task { @MainActor in
            var note: String?
            do {
                try await SyncManager.shared.deleteFromServer(libraryID: library.id)
            } catch {
                note = "“\(library.name)” was deleted from this iPhone, but the copy on the web companion remains (\(error.localizedDescription))."
            }
            working = false
            do { try manager.delete(library.id) } catch { note = error.localizedDescription }
            if let note { manager.notice = note }
        }
    }
}

/// The library switcher's menu: every library (a checkmark on the open one), then New Library and
/// Manage Libraries. Shared by the Catalog's title menu and the Library tab's selector. Switching
/// goes through `LibraryManager.open`, so it is refused while scans are in progress.
struct LibraryMenuItems: View {
    let libraries: LibraryManager
    @Binding var creating: Bool
    @Binding var managing: Bool

    var body: some View {
        ForEach(libraries.libraries) { library in
            Button {
                libraries.open(library.id)
            } label: {
                if library.id == libraries.currentID {
                    Label(library.name, systemImage: "checkmark")
                } else {
                    Text(library.name)
                }
            }
        }
        Divider()
        Button {
            if let reason = libraries.switchBlockedReason { libraries.notice = reason } else { creating = true }
        } label: {
            Label("New Library…", systemImage: "plus")
        }
        Button { managing = true } label: {
            Label("Manage Libraries…", systemImage: "books.vertical")
        }
    }
}

/// Asks for a name, then creates a library and opens it.
struct NewLibraryPrompt: ViewModifier {
    @Binding var isPresented: Bool
    @Environment(LibraryManager.self) private var libraries
    @State private var name = ""

    func body(content: Content) -> some View {
        content.alert("New Library", isPresented: $isPresented) {
            TextField("Name", text: $name)
            Button("Create") {
                let manager = libraries
                let chosen = name
                name = ""
                // Opened once the alert has gone; the whole interface is rebuilt on the new library.
                Task { @MainActor in manager.createAndSwitch(name: chosen) }
            }
            Button("Cancel", role: .cancel) { name = "" }
        } message: {
            Text("A separate catalog with its own rooms, bookcases and books.")
        }
    }
}

extension View {
    func newLibraryPrompt(isPresented: Binding<Bool>) -> some View {
        modifier(NewLibraryPrompt(isPresented: isPresented))
    }
}
