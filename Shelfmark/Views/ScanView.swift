import SwiftUI
import SwiftData
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation

/// Choose a bookcase and shelf, then capture it by photo or video.
struct ScanView: View {
    @Environment(\.modelContext) private var context
    @Environment(ScanQueue.self) private var queue
    @Environment(Router.self) private var router
    @Query(sort: \Bookcase.sortOrder) private var bookcases: [Bookcase]
    @Query(sort: \Room.sortOrder) private var rooms: [Room]

    /// The room whose bookcases are offered. Starts at the room open in Library.
    @State private var scanRoom: Room?
    @State private var scanCluster: Cluster?
    @State private var selectedCase: Bookcase?
    @State private var selectedShelf: Shelf?
    @State private var saveMode: SaveMode = .replace
    @State private var shelfKind: ScanKind = .books
    @State private var showNewCase = false
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var openJob: ScanJob?
    @State private var loadError: String?
    @State private var cameraDenied = false
    @State private var toast: String?
    @State private var framing: Framing?
    @State private var contentsShelf: Shelf?
    @State private var showCamera = false
    /// What the camera captured, handed to framing once the camera has closed.
    @State private var captured: UIImage?
    /// Photographing shelf after shelf: once one is framed, the camera comes back for the next.
    @State private var inSeries = false
    @State private var reopenCamera = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if !queue.jobs.isEmpty { queueSection }
                    step(1, "Select a room")
                    roomChips
                    if let room = activeRoom {
                        step(2, "Select a cluster")
                        clusterChips(room)
                    }
                    if activeCluster != nil {
                        step(3, "Select the bookcase, or add one")
                        caseChips
                    }
                    if let bookcase = selectedCase, activeCluster != nil {
                        step(4, "Tap the shelf you're scanning")
                        Text("A shelf marked not scanned opens the camera. After each photo is framed, the camera comes back for the next shelf down; tap Done to stop.")
                            .font(.footnote).foregroundStyle(Theme.inkMuted)
                        BookcasePicker(bookcase: bookcase, selected: $selectedShelf) { shelf in
                            // A shelf not yet scanned: straight to the camera.
                            if !isQueued(shelf) { startCamera() }
                        }

                        if let shelf = selectedShelf {
                            step(5, "Capture shelf \(shelf.label)")
                            captureControls(shelf)
                        }
                    }
                    tips
                }
                .padding()
            }
            .background(Theme.ground)
            .navigationTitle("Scan")
            .sheet(isPresented: $showNewCase) {
                BookcaseEditor(bookcase: nil, nextOrder: bookcases.count,
                               preset: newCasePreset) { created in
                    if let c = created.cluster { scanRoom = c.room; scanCluster = c }
                    selectedCase = created
                    selectedShelf = created.orderedShelves.first
                }
            }
            .sheet(item: $openJob) { job in
                ScanJobView(job: job)
            }
            .sheet(item: $contentsShelf) { ShelfContentsEditor(shelf: $0) }
            .fullScreenCover(isPresented: $showCamera, onDismiss: {
                if let img = captured {
                    framing = Framing(source: .photos([img]))
                    inSeries = true
                } else {
                    inSeries = false      // Done: the series ends here.
                }
                captured = nil
            }) {
                ShelfCameraScreen(title: "Shelf \(selectedShelf?.label ?? "")", kind: $shelfKind) { image in
                    captured = image
                    showCamera = false
                }
            }
            .fullScreenCover(item: $framing, onDismiss: {
                if reopenCamera { reopenCamera = false; startCamera() } else { inSeries = false }
            }) { f in
                ShelfBoundsView(image: f.currentImage, verticalOnly: f.isVideo,
                                title: "Frame shelf \(selectedShelf?.label ?? "")",
                                subtitle: f.count > 1 ? "Photo \(f.index + 1) of \(f.count)" : nil,
                                onDone: { advanceFraming($0) },
                                onCancel: { framing = nil },
                                onRotate: f.isVideo ? nil : { framing?.rotateCurrent() })
            }
            .alert("Camera access is off", isPresented: $cameraDenied) {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Shelfmark needs the camera to photograph shelves. Turn on Camera for Shelfmark in Settings, or use Library to pick existing photos.")
            }
            .overlay(alignment: .top) {
                if let toast {
                    Text(toast)
                        .font(.system(size: 14, weight: .bold))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(Theme.signal, in: Capsule())
                        .foregroundStyle(.black)
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .onChange(of: pickerItems) { _, items in
                guard !items.isEmpty else { return }
                Task { await loadPicked(items) }
            }
            .alert("Couldn't load media", isPresented: Binding(get: { loadError != nil }, set: { if !$0 { loadError = nil } })) {
                Button("OK") { loadError = nil }
            } message: { Text(loadError ?? "") }
            .onAppear {
                LibraryLayout.ensureDefault(context)
                if scanRoom == nil {
                    // Start in the room open in Library, else the current bookcase's room, else the first room.
                    let start = [router.currentRoom, selectedCase?.cluster?.room, rooms.first]
                        .compactMap { $0 }.first { $0.modelContext != nil && !$0.isDeleted }
                    if let start { choose(room: start) }
                }
                if selectedShelf == nil { selectedShelf = selectedCase?.orderedShelves.first }
                if router.tab == .scan { ShelfCameraEngine.shared.warmUp() }
                openRequestedShelf()
            }
            .onChange(of: router.scanShelf) { _, _ in openRequestedShelf() }
            // Keep the camera ready only while Scan is showing.
            .onChange(of: scenePhase) { _, phase in
                if phase == .active && router.tab == .scan { ShelfCameraEngine.shared.warmUp() }
                if phase == .background { ShelfCameraEngine.shared.coolDown() }
            }
            // Coming over from a room in Library: start in that room.
            .onChange(of: router.tab) { _, tab in
                if tab == .scan { ShelfCameraEngine.shared.warmUp() } else { ShelfCameraEngine.shared.coolDown() }
                if tab == .scan, let room = alive(router.currentRoom), room != activeRoom { choose(room: room) }
            }
        }
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(spacing: 10) {
            Text("\(n)")
                .font(Theme.mono(14, weight: .black))
                .frame(width: 26, height: 26)
                .background(Theme.signal, in: Circle())
                .foregroundStyle(.black)
            Text(text).font(Theme.display(22))
        }
    }

    private func alive<T: PersistentModel>(_ m: T?) -> T? {
        guard let m, m.modelContext != nil, !m.isDeleted else { return nil }
        return m
    }

    private var activeRoom: Room? { alive(scanRoom) }
    private var activeCluster: Cluster? {
        guard let c = alive(scanCluster), c.room == activeRoom else { return nil }
        return c
    }

    /// Bookcases in the chosen cluster.
    private var offeredCases: [Bookcase] { activeCluster?.orderedBookcases ?? [] }

    /// A bookcase added here goes into the chosen cluster.
    private var newCasePreset: Cluster? { activeCluster ?? activeRoom?.orderedClusters.first }

    /// "Check for changes" from a shelf's menu: open that shelf, set to check its books.
    private func openRequestedShelf() {
        guard let shelf = router.scanShelf else { return }
        router.scanShelf = nil
        guard shelf.modelContext != nil, !shelf.isDeleted, let bc = shelf.bookcase else { return }
        if let room = bc.cluster?.room { scanRoom = room }
        scanCluster = bc.cluster
        selectedCase = bc
        selectedShelf = shelf
        saveMode = .replace
        shelfKind = .books
    }

    /// Chooses a room, keeping the current cluster and bookcase when they are in it.
    private func choose(room: Room) {
        scanRoom = room
        let keep = selectedCase?.cluster.flatMap { $0.room == room ? $0 : nil }
        choose(cluster: keep ?? room.orderedClusters.first)
    }

    private func choose(cluster: Cluster?) {
        scanCluster = cluster
        if let current = selectedCase, offeredCases.contains(where: { $0 === current }) { return }
        selectedCase = offeredCases.first
        selectedShelf = selectedCase?.orderedShelves.first
    }

    private func chip(_ title: String, detail: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button { withAnimation(.snappy) { action() } } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline).lineLimit(1)
                Text(detail).font(Theme.mono(10)).lineLimit(1).opacity(0.7)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(on ? Theme.signal : Theme.panel, in: RoundedRectangle(cornerRadius: 12))
            .foregroundStyle(on ? Color.black : Theme.ink)
        }
        .buttonStyle(.plain)
    }

    private var roomChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(rooms) { room in
                    chip(room.name.isEmpty ? "Room" : room.name,
                         detail: "\(room.bookcases.count) case\(room.bookcases.count == 1 ? "" : "s")",
                         on: activeRoom == room) { choose(room: room) }
                }
            }
        }
    }

    private func clusterChips(_ room: Room) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(room.orderedClusters) { cluster in
                    let n = cluster.orderedBookcases.count
                    chip(cluster.displayName, detail: n == 0 ? "empty" : "\(n) case\(n == 1 ? "" : "s")",
                         on: activeCluster == cluster) { choose(cluster: cluster) }
                }
                if room.orderedClusters.isEmpty {
                    Text("No clusters in this room. Add one under Settings › Rooms and bookcases.")
                        .font(.footnote).foregroundStyle(Theme.inkMuted)
                }
            }
        }
    }

    private var caseChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(offeredCases) { bc in
                    Button {
                        withAnimation(.snappy) {
                            selectedCase = bc
                            selectedShelf = bc.orderedShelves.first
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(bc.code).font(Theme.display(20)).lineLimit(1).minimumScaleFactor(0.6)
                            Text(bc.name).font(.caption).lineLimit(1)
                        }
                        .frame(width: 96, alignment: .leading)
                        .padding(12)
                        .background(selectedCase == bc ? Theme.signal : Theme.panel, in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(selectedCase == bc ? Color.black : Theme.ink)
                    }
                    .buttonStyle(.plain)
                }
                Button { showNewCase = true } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "plus").font(.title2.weight(.bold))
                        Text("New case").font(.caption)
                    }
                    .frame(width: 96, height: 52)
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line, style: StrokeStyle(lineWidth: 1.5, dash: [5])))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func captureControls(_ shelf: Shelf) -> some View {
        VStack(spacing: 12) {
            if shelf.holdsNonBooks {
                HStack {
                    Label("This shelf holds: \(shelf.contentsNote)", systemImage: "square.dashed")
                        .font(.footnote)
                    Spacer()
                    Button("Change") { contentsShelf = shelf }.font(.footnote.bold())
                }
                .padding(10)
                .background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
            }
            Picker("Shelf holds", selection: $shelfKind) {
                Text("Books").tag(ScanKind.books)
                Text("Objects").tag(ScanKind.objects)
            }
            .pickerStyle(.segmented)
            if shelfKind == .objects {
                Text("No spines are read and nothing is cataloged: one quick, inexpensive look that draws the objects on the shelf.")
                    .font(.footnote).foregroundStyle(Theme.inkMuted)
            }
            if !shelf.books.isEmpty {
                Picker("When saving", selection: $saveMode) {
                    ForEach(SaveMode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(saveMode == .replace
                     ? "Shelf \(shelf.label) has \(shelf.books.count) books. A new photo is checked against them: books found again keep their records, books moved here from other shelves or back from Not on shelf are matched without cataloging, and books no longer there move to Not on shelf."
                     : "New books will be added after the \(shelf.books.count) already on shelf \(shelf.label). Use this to scan a long shelf in sections, left to right.")
                    .font(.footnote).foregroundStyle(Theme.inkMuted)
            }
            HStack(spacing: 12) {
                Button { startCamera() } label: {
                    Label("Camera", systemImage: "camera.fill")
                }
                .buttonStyle(SignalButtonStyle())
                PhotosPicker(selection: $pickerItems, maxSelectionCount: 6,
                             matching: .any(of: [.images, .videos])) {
                    Label("Library", systemImage: "photo.on.rectangle")
                        .font(.system(size: 16, weight: .bold))
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity)
                        .background(Theme.panelRaised, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            if !shelf.holdsNonBooks {
                Button { contentsShelf = shelf } label: {
                    Label("No books on this shelf…", systemImage: "square.dashed").font(.footnote.weight(.semibold))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var tips: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: "For best results")
            Label("Stand square to the shelf; fill the frame with one shelf.", systemImage: "rectangle.dashed")
            Label("For long shelves, photograph them in sections, left to right, and choose “Add to right end” for each section after the first.", systemImage: "rectangle.split.3x1")
            Label("Even, bright light. Avoid glare on glossy jackets.", systemImage: "sun.max")
        }
        .font(.footnote)
        .foregroundStyle(Theme.inkMuted)
        .padding(14)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 14))
    }

    // MARK: Queue

    @MainActor private var queueSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionLabel(text: queue.activeCount > 0 ? "Processing · \(queue.activeCount)" : "Scans")
                Spacer()
                if queue.readyCount > 1 {
                    Button("Save all \(queue.readyCount)") {
                        for job in queue.jobs where job.isReady { queue.save(job, context: context, router: router) }
                    }
                    .font(.system(size: 13, weight: .bold))
                }
            }
            ForEach(queue.jobs) { job in
                ScanJobCard(job: job, place: job.isWaiting ? queue.place(of: job) : nil,
                            open: { openJob = job },
                            save: { queue.save(job, context: context, router: router) },
                            retry: { queue.retry(job) },
                            remove: { queue.remove(job) })
            }
        }
    }

    @MainActor private func startCamera() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            presentCamera()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor in
                    if granted { presentCamera() } else { cameraDenied = true }
                }
            }
        default:
            cameraDenied = true
        }
    }

    /// Opens Shelfmark's own camera, which is already running while Scan is open, so the
    /// picture appears at once.
    @MainActor private func presentCamera() {
        ShelfCameraEngine.shared.warmUp()
        showCamera = true
    }

    /// Adds the capture to the background queue and moves on to the next shelf,
    /// so the user can keep photographing without waiting.
    @MainActor private func enqueue(_ input: ScanInput) {
        guard let shelf = selectedShelf else { return }
        queue.enqueue(shelf: shelf, mode: saveMode, input: input, kind: shelfKind)
        var message = "Shelf \(shelf.label) added to queue"
        if let bookcase = shelf.bookcase,
           let next = bookcase.orderedShelves.first(where: { $0.number == shelf.number + 1 }) {
            selectedShelf = next
            message += " · next: \(next.label)"
            // In a camera series, go straight on to the next shelf if it still needs scanning.
            if inSeries && Self.unscanned(next) && !isQueued(next) { reopenCamera = true }
        }
        withAnimation(.snappy) { toast = message }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { withAnimation { toast = nil } }
    }

    static func unscanned(_ shelf: Shelf) -> Bool { shelf.books.isEmpty && !shelf.holdsNonBooks }

    private func isQueued(_ shelf: Shelf) -> Bool { queue.jobs.contains { $0.shelfID == shelf.persistentModelID } }

    // MARK: Framing the shelf

    /// Records the frame for the current photo; when every photo is framed, crops and queues them.
    @MainActor private func advanceFraming(_ rect: CGRect) {
        guard var f = framing else { return }
        f.crops.append(rect)
        if f.index + 1 < f.count {
            f.index += 1
            framing = f
            return
        }
        framing = nil
        switch f.source {
        case .photos(let photos):
            enqueue(.photos(zip(photos, f.crops).map { Self.crop($0, to: $1) }))
        case .video(let url, _):
            enqueue(.video(url, band: rect.height < 0.999 ? rect : nil))
        }
    }

    @MainActor private func beginVideoFraming(_ url: URL) {
        Task { @MainActor in
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            if let first = try? await generator.image(at: CMTime(seconds: 0.2, preferredTimescale: 600)) {
                framing = Framing(source: .video(url, frame: UIImage(cgImage: first.image)))
            } else {
                enqueue(.video(url, band: nil))
            }
        }
    }

    /// Crops a photo to the framed shelf (normalized rect, top-left origin).
    private static func crop(_ image: UIImage, to rect: CGRect) -> UIImage {
        guard rect.width < 0.999 || rect.height < 0.999,
              let upright = ImageUtils.normalized(image),
              let cropped = ImageUtils.crop(upright, normalized: rect) else { return image }
        return UIImage(cgImage: cropped)
    }

    @MainActor private func loadPicked(_ items: [PhotosPickerItem]) async {
        defer { pickerItems = [] }
        // A single video becomes a panorama; otherwise photos are treated as left-to-right sections.
        if let videoItem = items.first(where: { $0.supportedContentTypes.contains { $0.conforms(to: .movie) } }) {
            do {
                if let movie = try await videoItem.loadTransferable(type: PickedMovie.self) {
                    beginVideoFraming(movie.url)
                }
            } catch { loadError = error.localizedDescription }
            return
        }
        var images: [UIImage] = []
        for item in items {
            if let data = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: data) {
                images.append(img)
            }
        }
        if images.isEmpty { loadError = "None of the selected items could be read as photos." }
        else { framing = Framing(source: .photos(images)) }
    }
}

/// A bookcase drawn as an elevation for choosing the shelf to scan: one enclosed case, every
/// shelf the same compact height and width. Scanned shelves show their books where they stand,
/// unscanned ones say so, and shelves holding something else are hatched and labelled.
struct BookcasePicker: View {
    let bookcase: Bookcase
    @Binding var selected: Shelf?
    /// Called when a shelf that hasn't been scanned is tapped.
    var onUnscanned: (Shelf) -> Void = { _ in }

    private let rowHeight: CGFloat = 38
    private let side: CGFloat = 7
    private let board: CGFloat = 5

    var body: some View {
        let layout = BookcaseLayout(bookcase: bookcase)
        let shelves = bookcase.orderedShelves
        HStack(alignment: .top, spacing: 8) {
            VStack(spacing: board) {
                ForEach(shelves) { shelf in
                    Text("\(shelf.number)")
                        .font(Theme.mono(12, weight: .bold))
                        .foregroundStyle(selected == shelf ? Theme.signal : Theme.inkMuted)
                        .frame(width: 18, height: rowHeight)
                }
            }
            .padding(.vertical, side)
            VStack(spacing: board) {
                ForEach(shelves) { shelf in
                    Button {
                        withAnimation(.snappy) { selected = shelf }
                        if ScanView.unscanned(shelf) { onUnscanned(shelf) }
                    } label: {
                        bay(shelf, spines: layout.spines(on: shelf))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Shelf \(shelf.number), \(status(shelf))")
                    .accessibilityAddTraits(selected == shelf ? .isSelected : [])
                }
            }
            .padding(side)
            .background(Theme.wood, in: RoundedRectangle(cornerRadius: 3))
        }
    }

    private func status(_ shelf: Shelf) -> String {
        if shelf.holdsNonBooks { return shelf.contentsNote }
        return shelf.books.isEmpty ? "not scanned" : "\(shelf.books.count) books"
    }

    private func bay(_ shelf: Shelf, spines: [PlacedSpine]) -> some View {
        let on = selected == shelf
        return ZStack(alignment: .bottomLeading) {
            Rectangle().fill(on ? Theme.signalSoft : Color.black.opacity(0.55))
            if shelf.holdsNonBooks && !shelf.drawnObjects.isEmpty {
                GeometryReader { geo in
                    ZStack(alignment: .bottomLeading) {
                        ForEach(shelf.drawnObjects) { o in
                            let frame = o.frame(shelfWidth: geo.size.width, shelfHeight: geo.size.height)
                            RoundedRectangle(cornerRadius: o.round ? min(frame.width, frame.height) * 0.4 : 0)
                                .fill(Color(UIColor(hex: o.colorHex) ?? .gray))
                                .frame(width: frame.width, height: frame.height)
                                .offset(x: frame.minX)
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .bottomLeading)
                }
            } else if shelf.holdsNonBooks {
                GreyHatch(note: shelf.contentsNote)
            } else if spines.isEmpty {
                Text("not scanned")
                    .font(Theme.mono(11))
                    .foregroundStyle(Theme.inkMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { geo in
                    ZStack(alignment: .bottomLeading) {
                        ForEach(spines) { placed in
                            let frame = placed.frame(shelfWidth: geo.size.width, shelfHeight: geo.size.height)
                            Rectangle()
                                .fill(Color(UIColor(hex: placed.book.colorHex) ?? .gray))
                                .frame(width: frame.width, height: frame.height)
                                .offset(x: frame.minX)
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .bottomLeading)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: rowHeight)
        .clipped()
        .overlay(Rectangle().stroke(on ? Theme.signal : .clear, lineWidth: 2))
        .contentShape(Rectangle())
    }
}

/// Light grey hatching with a label, for a shelf that holds something other than books.
struct GreyHatch: View {
    let note: String
    var body: some View {
        ZStack {
            Canvas { ctx, size in
                var p = Path()
                var x: CGFloat = -size.height
                while x < size.width {
                    p.move(to: CGPoint(x: x, y: size.height))
                    p.addLine(to: CGPoint(x: x + size.height, y: 0))
                    x += 7
                }
                ctx.stroke(p, with: .color(Color(white: 0.75).opacity(0.45)), lineWidth: 1)
            }
            Text(note.isEmpty ? "NOT BOOKS" : note.uppercased())
                .font(Theme.mono(10, weight: .bold))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Theme.ground.opacity(0.75), in: Capsule())
        }
    }
}

/// Photos (or a video's first frame) waiting for the user to frame the shelf.
struct Framing: Identifiable {
    enum Source {
        case photos([UIImage])
        case video(URL, frame: UIImage)
    }
    let id = UUID()
    private(set) var source: Source
    var index = 0
    var crops: [CGRect] = []

    init(source: Source) { self.source = source }

    /// Turns the photo being framed a quarter turn clockwise.
    mutating func rotateCurrent() {
        guard case .photos(var p) = source, p.indices.contains(index) else { return }
        p[index] = Self.rotatedClockwise(p[index])
        source = .photos(p)
    }

    static func rotatedClockwise(_ image: UIImage) -> UIImage {
        let size = CGSize(width: image.size.height, height: image.size.width)
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let c = ctx.cgContext
            c.translateBy(x: size.width / 2, y: size.height / 2)
            c.rotate(by: .pi / 2)
            image.draw(in: CGRect(x: -image.size.width / 2, y: -image.size.height / 2,
                                  width: image.size.width, height: image.size.height))
        }
    }

    var count: Int { if case .photos(let p) = source { return p.count } else { return 1 } }
    var isVideo: Bool { if case .video = source { return true } else { return false } }
    var currentImage: UIImage {
        switch source {
        case .photos(let p): return p[min(index, p.count - 1)]
        case .video(_, let frame): return frame
        }
    }
}
