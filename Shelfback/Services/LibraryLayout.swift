import Foundation
import SwiftData

/// Rooms, clusters and the order of bookcases within them.
@MainActor
enum LibraryLayout {
    /// Makes sure every bookcase belongs to a cluster in a room.
    ///
    /// A new library gets a single room with a single cluster. A library from before rooms existed
    /// gets one room per room name already typed on its bookcases (each with one cluster), so
    /// nothing entered earlier is lost; bookcases without a room name go to the first room.
    static func ensureDefault(_ context: ModelContext) {
        // A library being restored from an account gets its rooms from the server.
        if SyncManager.awaitingFirstPull(libraryID: LibraryManager.shared.currentID) { return }
        let rooms = (try? context.fetch(FetchDescriptor<Room>(sortBy: [SortDescriptor(\.sortOrder)]))) ?? []
        let cases = (try? context.fetch(FetchDescriptor<Bookcase>(sortBy: [SortDescriptor(\.sortOrder)]))) ?? []
        let homeless = cases.filter { $0.cluster == nil }
        var changed = false

        var byName: [String: Cluster] = [:]
        for r in rooms { if let c = r.orderedClusters.first { byName[r.name.lowercased()] = c } }

        if rooms.isEmpty {
            var names: [String] = []
            for bc in homeless {
                let n = bc.room.trimmingCharacters(in: .whitespaces)
                if !n.isEmpty && !names.contains(where: { $0.caseInsensitiveCompare(n) == .orderedSame }) { names.append(n) }
            }
            for (i, name) in (names.isEmpty ? ["Library"] : names).enumerated() {
                let (_, cluster) = addRoom(name: name, sortOrder: i, context: context)
                byName[name.lowercased()] = cluster
            }
            changed = true
        }
        // Every room needs at least one cluster.
        for r in (try? context.fetch(FetchDescriptor<Room>())) ?? [] where r.clusters.isEmpty {
            let c = Cluster(sortOrder: 0); c.room = r; context.insert(c); changed = true
            byName[r.name.lowercased()] = c
        }
        let fallback = firstCluster(context)
        for bc in homeless {
            let target = byName[bc.room.lowercased()] ?? fallback
            if let target { assign(bc, to: target); changed = true }
        }
        if recode(context) { changed = true }
        if changed { try? context.save() }
    }

    // MARK: Location codes

    /// Three capital letters from a room's name: "Living room" → "LIV". Accents are dropped and only
    /// letters and digits count, so "Den" stays "DEN" and an unnamed room is "RM".
    static func roomCode(_ name: String) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current).uppercased()
        let kept = folded.unicodeScalars.filter { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
        let code = String(String(kept).prefix(3))
        return code.isEmpty ? "RM" : code
    }

    /// The cluster's letter within its room: A, B, … Z. A room with more than 26 clusters gives
    /// every cluster two letters (AA, AB, … AZ, BA, …), so the codes stay the same length.
    static func clusterLetter(_ index: Int, of count: Int) -> String {
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        if count <= 26 { return String(letters[min(index, 25)]) }
        return String(letters[min(index / 26, 25)]) + String(letters[index % 26])
    }

    /// The bookcase's number within its cluster: 1 … 9. A cluster with more than nine bookcases
    /// gives every case two digits (01, 02, … 10, 11, …).
    static func caseNumber(_ index: Int, of count: Int) -> String {
        count <= 9 ? "\(index + 1)" : String(format: "%02d", index + 1)
    }

    /// Room codes for every room, in walking order. When two rooms share their first three letters
    /// ("Bedroom", "Bedroom 2"), the later one takes a number: BED, BED2.
    static func roomCodes(_ rooms: [Room]) -> [PersistentIdentifier: String] {
        var seen: [String: Int] = [:]
        var out: [PersistentIdentifier: String] = [:]
        for r in rooms.sorted(by: { $0.sortOrder < $1.sortOrder }) {
            let base = roomCode(r.name)
            let n = (seen[base] ?? 0) + 1
            seen[base] = n
            out[r.persistentModelID] = n == 1 ? base : "\(base)\(n)"
        }
        return out
    }

    /// The code a bookcase takes at a given place: room, cluster letter, case number ("LIV-A-1").
    static func code(room: String, clusterIndex: Int, clusterCount: Int, caseIndex: Int, caseCount: Int) -> String {
        "\(room)-\(clusterLetter(clusterIndex, of: clusterCount))-\(caseNumber(caseIndex, of: caseCount))"
    }

    /// The code the next bookcase added to `cluster` will take.
    static func nextCode(in cluster: Cluster, context: ModelContext) -> String {
        let rooms = ((try? context.fetch(FetchDescriptor<Room>())) ?? []).filter { !$0.isDeleted }
        guard let room = cluster.room else { return "?" }
        let roomCode = roomCodes(rooms)[room.persistentModelID] ?? roomCode(room.name)
        let clusters = room.orderedClusters.filter { !$0.isDeleted }
        let k = clusters.firstIndex { $0 === cluster } ?? 0
        let n = cluster.bookcases.filter { !$0.isDeleted }.count
        return code(room: roomCode, clusterIndex: k, clusterCount: clusters.count, caseIndex: n, caseCount: n + 1)
    }

    /// Gives every bookcase the code of where it stands: its room, its cluster's letter in the room,
    /// and its number in the cluster. Call after anything that adds, removes, renames or reorders
    /// rooms, clusters or bookcases. Returns whether any code changed (the caller saves).
    @discardableResult
    static func recode(_ context: ModelContext) -> Bool {
        // A room or cluster deleted but not yet saved can still turn up; it takes no letter or number.
        let rooms = ((try? context.fetch(FetchDescriptor<Room>())) ?? []).filter { !$0.isDeleted }
        let codes = roomCodes(rooms)
        var changed = false
        for room in rooms {
            let rc = codes[room.persistentModelID] ?? roomCode(room.name)
            let clusters = room.orderedClusters.filter { !$0.isDeleted }
            for (k, cluster) in clusters.enumerated() {
                let cases = cluster.orderedBookcases.filter { !$0.isDeleted }
                for (i, bc) in cases.enumerated() {
                    let c = code(room: rc, clusterIndex: k, clusterCount: clusters.count, caseIndex: i, caseCount: cases.count)
                    if bc.code != c { bc.code = c; changed = true }
                }
            }
        }
        return changed
    }

    @discardableResult
    static func addRoom(name: String, sortOrder: Int, context: ModelContext) -> (Room, Cluster) {
        let room = Room(name: name, sortOrder: sortOrder)
        context.insert(room)
        let cluster = Cluster(sortOrder: 0)
        cluster.room = room
        context.insert(cluster)
        return (room, cluster)
    }

    static func addCluster(to room: Room, name: String = "", context: ModelContext) -> Cluster {
        let c = Cluster(name: name, sortOrder: (room.clusters.map(\.sortOrder).max() ?? -1) + 1)
        c.room = room
        context.insert(c)
        return c
    }

    /// Moves a bookcase to the end of a cluster and keeps the legacy room name in step.
    static func assign(_ bookcase: Bookcase, to cluster: Cluster) {
        if bookcase.cluster !== cluster {
            bookcase.sortOrder = (cluster.bookcases.filter { $0 !== bookcase }.map(\.sortOrder).max() ?? -1) + 1
        }
        bookcase.cluster = cluster
        bookcase.room = cluster.room?.name ?? bookcase.room
    }

    static func firstCluster(_ context: ModelContext) -> Cluster? {
        let rooms = (try? context.fetch(FetchDescriptor<Room>(sortBy: [SortDescriptor(\.sortOrder)]))) ?? []
        return rooms.first?.orderedClusters.first
    }

    /// Every bookcase in walking order: room by room, cluster by cluster.
    static func orderedBookcases(_ rooms: [Room], all: [Bookcase]) -> [Bookcase] {
        let placed = rooms.sorted { $0.sortOrder < $1.sortOrder }.flatMap(\.bookcases)
        let rest = all.filter { bc in !placed.contains { $0 === bc } }.sorted { $0.sortOrder < $1.sortOrder }
        return placed + rest
    }

    /// Renames a room and updates the room name stored on its bookcases.
    static func rename(_ room: Room, to name: String) {
        room.name = name
        for bc in room.bookcases { bc.room = name }
    }

    /// Deletes a cluster, moving its bookcases to `destination` first.
    static func delete(_ cluster: Cluster, movingTo destination: Cluster, context: ModelContext) {
        for bc in cluster.orderedBookcases { assign(bc, to: destination) }
        context.delete(cluster)
    }

    /// Deletes a room, moving all its bookcases to `destination` first.
    static func delete(_ room: Room, movingTo destination: Cluster, context: ModelContext) {
        for bc in room.bookcases { assign(bc, to: destination) }
        context.delete(room)
    }
}
