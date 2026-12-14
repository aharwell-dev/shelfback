import SwiftUI
import SwiftData

/// Organize bookcases into clusters, and clusters into named rooms.
/// A library starts with one room holding one cluster.
struct RoomsView: View {
    @Environment(\.modelContext) private var context
    @Environment(Router.self) private var router
    @Query(sort: \Room.sortOrder) private var rooms: [Room]
    @Query(sort: \Bookcase.sortOrder) private var allBookcases: [Bookcase]

    @State private var renaming: RenameTarget?
    @State private var renameText = ""
    @State private var moving: Bookcase?
    @State private var editing: Bookcase?
    @State private var addingTo: Cluster?
    @State private var deletingRoom: Room?
    @State private var deletingCluster: Cluster?
    @State private var deletingCase: Bookcase?

    enum RenameTarget: Identifiable {
        case room(Room), cluster(Cluster), newRoom
        var id: String {
            switch self {
            case .room(let r): return "r\(r.persistentModelID.hashValue)"
            case .cluster(let c): return "c\(c.persistentModelID.hashValue)"
            case .newRoom: return "new"
            }
        }
    }

    var body: some View {
        List {
            ForEach(rooms) { room in
                Section {
                    ForEach(room.orderedClusters) { cluster in
                        clusterHeader(cluster, in: room)
                        ForEach(cluster.orderedBookcases) { bc in bookcaseRow(bc) }
                            .onMove { from, to in reorder(cluster, from: from, to: to) }
                        Button { addingTo = cluster } label: {
                            Label("Add bookcase", systemImage: "plus").font(.subheadline)
                        }
                        .padding(.leading, 14)
                    }
                    Button { _ = LibraryLayout.addCluster(to: room, context: context); save() } label: {
                        Label("Add a cluster to \(room.name)", systemImage: "square.grid.2x2")
                    }
                } header: {
                    roomHeader(room)
                }
            }
            Section {
                Button { renameText = ""; renaming = .newRoom } label: { Label("Add a room", systemImage: "plus.rectangle.on.rectangle") }
            } footer: {
                Text("A cluster is a group of bookcases that stand together, such as one wall or an alcove. Clusters belong to rooms. The finding aid draws rooms and clusters the way they're arranged in your home. Drag bookcases to reorder them within a cluster, or use Move to put one in another cluster.")
            }
        }
        .navigationTitle("Rooms and bookcases")
        .toolbar { EditButton() }
        .onAppear { LibraryLayout.ensureDefault(context) }
        .alert(renameTitle, isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Save") { commitRename() }
            Button("Cancel", role: .cancel) { renaming = nil }
        } message: {
            if case .cluster = renaming { Text("For example North wall, Window bay, Hall alcove. Leave empty for “Cluster 1”, “Cluster 2”…") }
        }
        .sheet(item: $moving) { bc in MoveBookcaseSheet(bookcase: bc) }
        .sheet(item: $editing) { bc in BookcaseEditor(bookcase: bc, nextOrder: allBookcases.count) { _ in } }
        .sheet(item: $addingTo) { cluster in BookcaseEditor(bookcase: nil, nextOrder: allBookcases.count, preset: cluster) { _ in } }
        .confirmationDialog(deleteRoomTitle, isPresented: Binding(get: { deletingRoom != nil }, set: { if !$0 { deletingRoom = nil } }),
                            titleVisibility: .visible) {
            if let room = deletingRoom, let dest = rooms.first(where: { $0 !== room })?.orderedClusters.first {
                Button("Delete \(room.name)", role: .destructive) {
                    LibraryLayout.delete(room, movingTo: dest, context: context); save()
                }
            }
        } message: {
            if let room = deletingRoom, let dest = rooms.first(where: { $0 !== room }) {
                Text(room.bookcases.isEmpty ? "The room has no bookcases." : "Its \(room.bookcases.count) bookcases move to \(dest.name). No books are deleted.")
            }
        }
        .confirmationDialog("Delete this cluster?", isPresented: Binding(get: { deletingCluster != nil }, set: { if !$0 { deletingCluster = nil } }),
                            titleVisibility: .visible) {
            if let c = deletingCluster, let dest = destination(replacing: c) {
                Button("Delete \(c.displayName)", role: .destructive) {
                    LibraryLayout.delete(c, movingTo: dest, context: context); save()
                }
            }
        } message: {
            if let c = deletingCluster, let dest = destination(replacing: c) {
                Text(c.bookcases.isEmpty ? "The cluster is empty." : "Its bookcases move to \(dest.fullName). No books are deleted.")
            }
        }
        .confirmationDialog("Delete this bookcase?", isPresented: Binding(get: { deletingCase != nil }, set: { if !$0 { deletingCase = nil } }),
                            titleVisibility: .visible) {
            Button("Delete bookcase", role: .destructive) {
                if let bc = deletingCase {
                    if router.highlighted?.shelf?.bookcase == bc { router.highlighted = nil }
                    // Its books are kept, in "Not on shelf".
                    for shelf in bc.shelves { for book in shelf.books { book.takeOffShelf() } }
                    context.delete(bc); save()
                }
            }
        } message: {
            if let bc = deletingCase { Text("\(bc.code) · \(bc.name) holds \(bc.bookCount) cataloged books. They move to Not on shelf, with their records, until you scan them again or delete them.") }
        }
    }

    // MARK: Rows

    private func roomHeader(_ room: Room) -> some View {
        HStack {
            Text(room.name).font(Theme.display(22)).foregroundStyle(Theme.ink).textCase(nil)
            Spacer()
            Menu {
                Button { renameText = room.name; renaming = .room(room) } label: { Label("Rename room", systemImage: "pencil") }
                Button { moveRoom(room, by: -1) } label: { Label("Move up", systemImage: "arrow.up") }
                    .disabled(rooms.first === room)
                Button { moveRoom(room, by: 1) } label: { Label("Move down", systemImage: "arrow.down") }
                    .disabled(rooms.last === room)
                if rooms.count > 1 {
                    Button(role: .destructive) { deletingRoom = room } label: { Label("Delete room", systemImage: "trash") }
                }
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3)
            }
        }
    }

    private func clusterHeader(_ cluster: Cluster, in room: Room) -> some View {
        HStack {
            Image(systemName: "square.grid.2x2").foregroundStyle(Theme.signal).font(.caption)
            Text(cluster.displayName).font(.subheadline.weight(.bold))
            Text("\(cluster.bookcases.count) bookcase\(cluster.bookcases.count == 1 ? "" : "s")")
                .font(.caption).foregroundStyle(Theme.inkMuted)
            Spacer()
            Menu {
                Button { renameText = cluster.name; renaming = .cluster(cluster) } label: { Label("Name cluster", systemImage: "pencil") }
                Button { moveCluster(cluster, by: -1) } label: { Label("Move earlier", systemImage: "arrow.up") }
                    .disabled(room.orderedClusters.first === cluster)
                Button { moveCluster(cluster, by: 1) } label: { Label("Move later", systemImage: "arrow.down") }
                    .disabled(room.orderedClusters.last === cluster)
                if rooms.count > 1 {
                    Menu("Move cluster to room") {
                        ForEach(rooms.filter { $0 !== room }) { other in
                            Button(other.name) { moveCluster(cluster, to: other) }
                        }
                    }
                }
                if destination(replacing: cluster) != nil {
                    Button(role: .destructive) { deletingCluster = cluster } label: { Label("Delete cluster", systemImage: "trash") }
                }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(Theme.inkMuted).padding(.horizontal, 6)
            }
        }
        .listRowBackground(Theme.panelRaised)
    }

    private func bookcaseRow(_ bc: Bookcase) -> some View {
        HStack(spacing: 12) {
            Text(bc.code).font(Theme.mono(15, weight: .black)).foregroundStyle(Theme.signal).lineLimit(1).minimumScaleFactor(0.7).frame(width: 78, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(bc.name)
                Text("\(bc.shelfCount) shelves · \(bc.bookCount) books").font(.caption).foregroundStyle(Theme.inkMuted)
            }
            Spacer()
        }
        .padding(.leading, 14)
        .contentShape(Rectangle())
        .onTapGesture { editing = bc }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { deletingCase = bc } label: { Label("Delete", systemImage: "trash") }
            Button { moving = bc } label: { Label("Move", systemImage: "arrow.right.square") }.tint(Theme.signal)
        }
        .contextMenu {
            Button { editing = bc } label: { Label("Edit bookcase", systemImage: "pencil") }
            Button { moving = bc } label: { Label("Move to another cluster…", systemImage: "arrow.right.square") }
            Button { router.fullBookcase = bc } label: { Label("Show bookcase", systemImage: "books.vertical") }
            Button(role: .destructive) { deletingCase = bc } label: { Label("Delete", systemImage: "trash") }
        }
    }

    // MARK: Actions

    private func save() { LibraryLayout.recode(context); try? context.save() }

    private var renameTitle: String {
        switch renaming {
        case .room: return "Rename room"
        case .cluster: return "Name cluster"
        case .newRoom: return "New room"
        case nil: return ""
        }
    }

    private var deleteRoomTitle: String { "Delete \(deletingRoom?.name ?? "room")?" }

    private func commitRename() {
        let name = renameText.trimmingCharacters(in: .whitespaces)
        switch renaming {
        case .room(let r): if !name.isEmpty { LibraryLayout.rename(r, to: name) }
        case .cluster(let c): c.name = name
        case .newRoom:
            LibraryLayout.addRoom(name: name.isEmpty ? "Room \(rooms.count + 1)" : name,
                                  sortOrder: (rooms.map(\.sortOrder).max() ?? -1) + 1, context: context)
        case nil: break
        }
        renaming = nil
        save()
    }

    /// Where a deleted cluster's bookcases go: another cluster in the same room, else the first cluster elsewhere.
    private func destination(replacing c: Cluster) -> Cluster? {
        c.room?.orderedClusters.first { $0 !== c } ?? rooms.flatMap(\.orderedClusters).first { $0 !== c }
    }

    private func reorder(_ cluster: Cluster, from: IndexSet, to: Int) {
        var list = cluster.orderedBookcases
        list.move(fromOffsets: from, toOffset: to)
        for (i, bc) in list.enumerated() { bc.sortOrder = i }
        save()
    }

    private func moveRoom(_ room: Room, by delta: Int) {
        var list = rooms
        guard let i = list.firstIndex(where: { $0 === room }) else { return }
        let j = min(max(i + delta, 0), list.count - 1)
        list.swapAt(i, j)
        for (k, r) in list.enumerated() { r.sortOrder = k }
        save()
    }

    private func moveCluster(_ cluster: Cluster, by delta: Int) {
        guard let room = cluster.room else { return }
        var list = room.orderedClusters
        guard let i = list.firstIndex(where: { $0 === cluster }) else { return }
        let j = min(max(i + delta, 0), list.count - 1)
        list.swapAt(i, j)
        for (k, c) in list.enumerated() { c.sortOrder = k }
        save()
    }

    private func moveCluster(_ cluster: Cluster, to room: Room) {
        let old = cluster.room
        cluster.sortOrder = (room.clusters.map(\.sortOrder).max() ?? -1) + 1
        cluster.room = room
        for bc in cluster.bookcases { bc.room = room.name }
        // A room left without clusters gets an empty one, so it can still hold bookcases.
        if let old, old.clusters.filter({ $0 !== cluster }).isEmpty { _ = LibraryLayout.addCluster(to: old, context: context) }
        save()
    }
}

/// Choose a cluster (in any room) for a bookcase, or make a new one.
struct MoveBookcaseSheet: View {
    let bookcase: Bookcase
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \Room.sortOrder) private var rooms: [Room]

    var body: some View {
        NavigationStack {
            List {
                ForEach(rooms) { room in
                    Section(room.name) {
                        ForEach(room.orderedClusters) { c in
                            Button {
                                LibraryLayout.assign(bookcase, to: c); LibraryLayout.recode(context); try? context.save(); dismiss()
                            } label: {
                                HStack {
                                    Text(c.displayName)
                                    Text(c.orderedBookcases.map(\.code).joined(separator: " ")).font(Theme.mono(11)).foregroundStyle(Theme.inkMuted)
                                    Spacer()
                                    if bookcase.cluster === c { Image(systemName: "checkmark").foregroundStyle(Theme.signal) }
                                }
                            }
                            .foregroundStyle(Theme.ink)
                        }
                        Button {
                            let c = LibraryLayout.addCluster(to: room, context: context)
                            LibraryLayout.assign(bookcase, to: c); LibraryLayout.recode(context); try? context.save(); dismiss()
                        } label: {
                            Label("New cluster in \(room.name)", systemImage: "plus")
                        }
                    }
                }
            }
            .navigationTitle("Move \(bookcase.code)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}
