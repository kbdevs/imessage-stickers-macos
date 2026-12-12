import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Design System

private enum Theme {
    static let bgBase = Color(nsColor: NSColor(calibratedRed: 0.059, green: 0.059, blue: 0.055, alpha: 1.0))       // #0F0F0E
    static let bgSurface = Color(nsColor: NSColor(calibratedRed: 0.086, green: 0.086, blue: 0.082, alpha: 1.0))    // #161615
    static let bgElevated = Color(nsColor: NSColor(calibratedRed: 0.114, green: 0.114, blue: 0.106, alpha: 1.0))   // #1D1D1B
    static let bgHover = Color(nsColor: NSColor(calibratedRed: 0.141, green: 0.141, blue: 0.133, alpha: 1.0))      // #242422

    static let borderSubtle = Color.white.opacity(0.08)
    static let borderHover = Color.white.opacity(0.16)
    static let borderStrong = Color.white.opacity(0.26)

    static let textPrimary = Color(nsColor: NSColor(calibratedRed: 0.949, green: 0.945, blue: 0.933, alpha: 1.0))  // #F2F1EE
    static let textSecondary = Color(nsColor: NSColor(calibratedRed: 0.604, green: 0.600, blue: 0.580, alpha: 1.0)) // #9A9994
    static let textTertiary = Color(nsColor: NSColor(calibratedRed: 0.404, green: 0.400, blue: 0.384, alpha: 1.0))  // #676662

    static let accent = Color(nsColor: NSColor(calibratedRed: 0.204, green: 0.780, blue: 0.349, alpha: 1.0))        // #34C759
    static let warning = Color(nsColor: NSColor(calibratedRed: 0.898, green: 0.627, blue: 0.051, alpha: 1.0))       // #E5A00D
    static let destructive = Color(nsColor: NSColor(calibratedRed: 0.898, green: 0.282, blue: 0.302, alpha: 1.0))   // #E5484D

    static let windowNSColor = NSColor(calibratedRed: 0.059, green: 0.059, blue: 0.055, alpha: 1.0)
}

@main
struct StickerImportApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("Sticker Import") {
            ContentView(model: model)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 780, height: 580)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Image…") { model.pickImage() }
                    .keyboardShortcut("o", modifiers: .command)
            }
            CommandGroup(after: .pasteboard) {
                Button("Paste") { model.handlePasteCommand() }
                    .keyboardShortcut("v", modifiers: .command)
            }
            CommandMenu("View") {
                Button("Import") { model.selectTab(.importImage) }
                    .keyboardShortcut("1", modifiers: .command)
                Button("Create") { model.selectTab(.create) }
                    .keyboardShortcut("2", modifiers: .command)
                Button("Library") { model.selectTab(.library) }
                    .keyboardShortcut("3", modifiers: .command)
                Divider()
                Button("Refresh Library") { model.loadLibrary() }
                    .keyboardShortcut("r", modifiers: .command)
            }
        }
    }
}

private enum Tab: Hashable { case importImage, create, library }

private struct SelectedImage: Equatable {
    let label: String
    let image: NSImage
    let pixelSize: CGSize?
    let sourceURL: URL?
    let rawData: Data?

    var outputSummary: String {
        guard let size = pixelSize, size.width > 0, size.height > 0 else {
            return "900px HEIC · 100px PNG"
        }
        let maxSide = max(size.width, size.height)
        let scale = min(1.0, 900.0 / maxSide)
        let outW = Int((size.width * scale).rounded())
        let outH = Int((size.height * scale).rounded())
        return "\(Int(size.width)) × \(Int(size.height)) → \(outW) × \(outH) HEIC"
    }

    static func == (lhs: SelectedImage, rhs: SelectedImage) -> Bool {
        lhs.label == rhs.label && lhs.sourceURL == rhs.sourceURL && lhs.rawData == rhs.rawData
    }
}

private enum SaveButtonState: Equatable {
    case idle
    case loading(String)
    case added

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }
}

private enum SaveTarget { case importImage, create }

// MARK: - App State

@MainActor
private final class AppModel: ObservableObject {
    let store = StickerStore.live()

    @Published var tab: Tab = .importImage
    @Published var selection: SelectedImage?
    @Published var textDraft = TextStickerSpec(
        text: "",
        fontStyle: .sans,
        textColor: RGBAColor(hex: 0xFFFFFF),
        outlineColor: RGBAColor(hex: 0x0A0A0A),
        outlineScale: 0.08
    ) {
        didSet {
            if oldValue != textDraft {
                refreshTextPreview()
                if createButtonState == .added {
                    createButtonState = .idle
                    createResetTask?.cancel()
                }
                inlineWarning = nil
            }
        }
    }
    @Published var lastOutlineColor = RGBAColor(hex: 0x0A0A0A)
    @Published var renderedTextPreview: RenderedTextSticker?
    @Published var renderedGhostPreview: RenderedTextSticker?
    @Published var importButtonState: SaveButtonState = .idle
    @Published var createButtonState: SaveButtonState = .idle
    @Published var reorderButtonState: SaveButtonState = .idle
    @Published var isLoadingLibrary = false
    @Published var removingStickerID: UUID?
    @Published var inlineWarning: String?
    @Published var errorAlert: String?
    @Published var records: [StickerRecord] = []
    @Published var savedOrderIDs: [UUID] = []
    @Published var hasLoadedLibrary = false
    @Published var removal: StickerRecord?
    @Published var lastBackup: URL?
    @Published var accessStatus: StickerAccessStatus = .granted

    var isMutatingStore: Bool {
        importButtonState.isLoading
            || createButtonState.isLoading
            || reorderButtonState.isLoading
            || removingStickerID != nil
    }
    var hasUnsavedOrder: Bool {
        hasLoadedLibrary && records.map(\.id) != savedOrderIDs
    }
    var hasCreateText: Bool {
        !textDraft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasPromptedOnLaunch = false
    private var pendingLibraryReload = false
    private var activeObserver: NSObjectProtocol?
    private var importResetTask: Task<Void, Never>?
    private var createResetTask: Task<Void, Never>?
    private var reorderResetTask: Task<Void, Never>?

    init() {
        refreshTextPreview()
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshAccess(autoReloadIfGranted: true)
            }
        }
    }

    func refreshTextPreview() {
        if hasCreateText {
            renderedTextPreview = TextStickerRenderer.render(textDraft)
            renderedGhostPreview = nil
        } else {
            renderedTextPreview = nil
            var specimen = textDraft
            specimen.text = "Bearish"
            renderedGhostPreview = TextStickerRenderer.render(specimen, maxPixelDimension: 720)
        }
    }

    deinit {
        if let observer = activeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func handleLaunch() {
        Task { @MainActor in
            self.refreshAccess(autoReloadIfGranted: false)
            if self.accessStatus == .granted {
                self.preloadLibrary()
            } else if self.accessStatus == .needsFullDiskAccess && !self.hasPromptedOnLaunch {
                self.hasPromptedOnLaunch = true
                self.requestFullDiskAccess()
            }
        }
    }

    func selectTab(_ newTab: Tab) {
        tab = newTab
        inlineWarning = nil
        if newTab == .library && !hasLoadedLibrary && !isLoadingLibrary && !isMutatingStore {
            loadLibrary()
        }
    }

    func refreshAccess(autoReloadIfGranted: Bool = false) {
        let previous = accessStatus
        let current = store.checkAccess()
        accessStatus = current
        if current == .granted {
            if previous != .granted || pendingLibraryReload || !hasLoadedLibrary {
                let shouldReload = pendingLibraryReload || tab == .library || !hasLoadedLibrary
                pendingLibraryReload = false
                if autoReloadIfGranted && shouldReload && !isLoadingLibrary && !isMutatingStore {
                    preloadLibrary()
                }
            }
        }
    }

    func requestFullDiskAccess(reloadLibraryWhenGranted: Bool = false) {
        if reloadLibraryWhenGranted {
            pendingLibraryReload = true
        }
        let store = self.store
        PermissionAssistant.shared.present(
            .fullDiskAccess,
            check: { store.checkAccess() == .granted },
            onGranted: { [weak self] in
                guard let self else { return }
                self.accessStatus = .granted
                self.pendingLibraryReload = false
                self.preloadLibrary()
            }
        )
    }

    func pickImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setSelectedURL(url)
    }

    func setSelectedURL(_ url: URL) {
        guard let image = NSImage(contentsOf: url) else {
            inlineWarning = "Couldn't read \(url.lastPathComponent)."
            return
        }
        let size = StickerStore.imagePixelSize(at: url)
        importResetTask?.cancel()
        importButtonState = .idle
        inlineWarning = nil
        selection = SelectedImage(label: url.lastPathComponent, image: image, pixelSize: size, sourceURL: url, rawData: nil)
        tab = .importImage
    }

    func setDroppedImage(data: Data, image: NSImage) {
        let size = StickerStore.imagePixelSize(data: data)
        importResetTask?.cancel()
        importButtonState = .idle
        inlineWarning = nil
        selection = SelectedImage(label: "Dropped image", image: image, pixelSize: size, sourceURL: nil, rawData: data)
        tab = .importImage
    }

    func handlePasteCommand() {
        if NSApp.keyWindow?.firstResponder is NSTextView {
            let pb = NSPasteboard.general
            if pb.string(forType: .string) != nil {
                NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
                return
            }
        }
        pasteImageFromClipboard()
    }

    func pasteImageFromClipboard() {
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let first = urls.first,
           NSImage(contentsOf: first) != nil {
            setSelectedURL(first)
            return
        }
        if let png = pb.data(forType: .png), let image = NSImage(data: png) {
            importResetTask?.cancel()
            importButtonState = .idle
            inlineWarning = nil
            selection = SelectedImage(label: "Pasted image", image: image,
                                      pixelSize: StickerStore.imagePixelSize(data: png),
                                      sourceURL: nil, rawData: png)
            tab = .importImage
            return
        }
        if let tiff = pb.data(forType: .tiff), let image = NSImage(data: tiff) {
            importResetTask?.cancel()
            importButtonState = .idle
            inlineWarning = nil
            selection = SelectedImage(label: "Pasted image", image: image,
                                      pixelSize: StickerStore.imagePixelSize(data: tiff),
                                      sourceURL: nil, rawData: tiff)
            tab = .importImage
        }
    }

    func clearSelection() {
        importResetTask?.cancel()
        importButtonState = .idle
        inlineWarning = nil
        selection = nil
    }

    func importSelection() {
        guard !isMutatingStore, let selected = selection else { return }
        let sourceURL = selected.sourceURL
        let rawData = selected.rawData
        let fallbackImage = selected.image
        performImport(
            target: .importImage,
            prepareRepresentations: { store in
                if let url = sourceURL {
                    return try store.prepare(url)
                } else if let data = rawData {
                    return try store.prepare(imageData: data)
                } else {
                    throw StickerError("No image selected.")
                }
            },
            fallbackImage: fallbackImage
        )
    }

    func importCreatedSticker() {
        guard !isMutatingStore, hasCreateText else { return }
        guard let rendered = renderedTextPreview ?? TextStickerRenderer.render(textDraft) else {
            inlineWarning = "Couldn't render sticker text."
            return
        }
        let pngData = rendered.pngData
        let fallbackImage = rendered.nsImage
        performImport(
            target: .create,
            prepareRepresentations: { store in
                try store.prepare(imageData: pngData)
            },
            fallbackImage: fallbackImage
        )
    }

    private func setButtonState(_ state: SaveButtonState, for target: SaveTarget) {
        switch target {
        case .importImage: importButtonState = state
        case .create: createButtonState = state
        }
    }

    private func performImport(
        target: SaveTarget,
        prepareRepresentations: @escaping @Sendable (StickerStore) throws -> [Representation],
        fallbackImage: NSImage
    ) {
        refreshAccess()
        if accessStatus == .needsFullDiskAccess {
            requestFullDiskAccess()
            return
        }

        inlineWarning = nil
        switch target {
        case .importImage: importResetTask?.cancel()
        case .create: createResetTask?.cancel()
        }
        setButtonState(.loading("Encoding…"), for: target)

        let store = self.store
        Task.detached {
            do {
                let representations = try prepareRepresentations(store)

                await MainActor.run { self.setButtonState(.loading("Saving…"), for: target) }
                let session = store.prepareForLiveWrite()
                let backup = try store.makeBackup()
                let added = try store.add(representations)

                await MainActor.run { self.setButtonState(.loading("Syncing…"), for: target) }
                var restartedMessages = false
                var syncError: String?
                do {
                    let outcome = try store.requestSync(relaunchMessages: session.messagesWasRunning)
                    restartedMessages = outcome.restartedMessages
                } catch {
                    syncError = error.localizedDescription
                }

                let stillData = representations.first(where: { $0.role == "com.apple.stickers.role.still" })?.data
                let record = StickerRecord(
                    id: added.id,
                    created: Date().timeIntervalSinceReferenceDate,
                    libraryIndex: added.libraryIndex,
                    image: stillData.flatMap { NSImage(data: $0) } ?? fallbackImage,
                    byteCount: representations.reduce(0) { $0 + $1.data.count }
                )

                let result = StickerImportResult(
                    identifier: added.id,
                    backup: backup,
                    record: record,
                    restartedMessages: restartedMessages,
                    syncError: syncError
                )

                await MainActor.run {
                    self.lastBackup = result.backup
                    if let newRecord = result.record, self.hasLoadedLibrary {
                        self.records.insert(newRecord, at: 0)
                        self.savedOrderIDs.insert(newRecord.id, at: 0)
                    }
                    if let syncErr = result.syncError {
                        if target == .create {
                            self.errorAlert = syncErr
                        } else {
                            self.inlineWarning = syncErr
                        }
                    } else {
                        self.inlineWarning = nil
                    }
                    self.setButtonState(.added, for: target)

                    switch target {
                    case .importImage:
                        self.importResetTask = Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.6))
                            guard !Task.isCancelled else { return }
                            if self.importButtonState == .added {
                                self.importButtonState = .idle
                                self.selection = nil
                            }
                        }
                    case .create:
                        self.createResetTask = Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2.0))
                            guard !Task.isCancelled else { return }
                            if self.createButtonState == .added {
                                self.createButtonState = .idle
                            }
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    self.setButtonState(.idle, for: target)
                    self.handleError(error)
                }
            }
        }
    }

    func preloadLibrary() {
        guard accessStatus == .granted, !isLoadingLibrary, !isMutatingStore else { return }
        isLoadingLibrary = true
        let store = self.store
        Task.detached {
            do {
                let loaded = try store.library()
                await MainActor.run {
                    self.isLoadingLibrary = false
                    self.records = loaded
                    self.savedOrderIDs = loaded.map(\.id)
                    self.hasLoadedLibrary = true
                }
            } catch {
                await MainActor.run {
                    self.isLoadingLibrary = false
                }
            }
        }
    }

    func loadLibrary() {
        tab = .library
        refreshAccess()
        if accessStatus == .needsFullDiskAccess {
            requestFullDiskAccess(reloadLibraryWhenGranted: true)
            return
        }
        guard !isLoadingLibrary else { return }
        isLoadingLibrary = true
        let store = self.store
        Task.detached {
            do {
                let loaded = try store.library()
                await MainActor.run {
                    self.isLoadingLibrary = false
                    self.records = loaded
                    self.savedOrderIDs = loaded.map(\.id)
                    self.reorderResetTask?.cancel()
                    self.reorderButtonState = .idle
                    self.hasLoadedLibrary = true
                }
            } catch {
                await MainActor.run {
                    self.isLoadingLibrary = false
                    self.handleError(error)
                }
            }
        }
    }

    func markOrderEdited() {
        if reorderButtonState == .added {
            reorderResetTask?.cancel()
            reorderButtonState = .idle
        }
    }

    func revertOrder() {
        let position = Dictionary(uniqueKeysWithValues: savedOrderIDs.enumerated().map { ($0.element, $0.offset) })
        withAnimation(.snappy(duration: 0.22)) {
            records.sort { (position[$0.id] ?? Int.max) < (position[$1.id] ?? Int.max) }
        }
        reorderResetTask?.cancel()
        reorderButtonState = .idle
    }

    func saveOrder() {
        guard !isMutatingStore, hasUnsavedOrder else { return }
        refreshAccess()
        if accessStatus == .needsFullDiskAccess {
            requestFullDiskAccess()
            return
        }

        let orderedIDs = records.map(\.id)
        reorderResetTask?.cancel()
        reorderButtonState = .loading("Saving…")
        let store = self.store
        Task.detached {
            do {
                let session = store.prepareForLiveWrite()
                let backup = try store.makeBackup()
                let updatedIndices = try store.reorder(orderedIDs: orderedIDs)

                await MainActor.run { self.reorderButtonState = .loading("Syncing…") }
                var syncError: String?
                do {
                    _ = try store.requestSync(relaunchMessages: session.messagesWasRunning)
                } catch {
                    syncError = error.localizedDescription
                }

                let finalSyncError = syncError
                await MainActor.run {
                    self.lastBackup = backup
                    self.records = self.records.map { record in
                        StickerRecord(
                            id: record.id,
                            created: record.created,
                            libraryIndex: updatedIndices[record.id] ?? record.libraryIndex,
                            image: record.image,
                            byteCount: record.byteCount
                        )
                    }
                    self.savedOrderIDs = self.records.map(\.id)
                    self.reorderButtonState = .added
                    if let syncErr = finalSyncError {
                        self.errorAlert = syncErr
                    }
                    self.reorderResetTask = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        guard !Task.isCancelled else { return }
                        if self.reorderButtonState == .added {
                            self.reorderButtonState = .idle
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    self.reorderButtonState = .idle
                    self.handleError(error)
                }
            }
        }
    }

    func remove(_ record: StickerRecord) {
        guard !isMutatingStore else { return }
        refreshAccess()
        if accessStatus == .needsFullDiskAccess {
            requestFullDiskAccess()
            return
        }
        inlineWarning = nil
        removingStickerID = record.id
        let store = self.store
        Task.detached {
            do {
                _ = try store.remove(record.id, apply: false)
                let session = store.prepareForLiveWrite()
                let backup = try store.makeBackup()
                _ = try store.remove(record.id, apply: true)

                var syncError: String?
                do {
                    _ = try store.requestSync(relaunchMessages: session.messagesWasRunning)
                } catch {
                    syncError = error.localizedDescription
                }

                let finalSyncError = syncError
                await MainActor.run {
                    self.removingStickerID = nil
                    self.lastBackup = backup
                    self.records.removeAll { $0.id == record.id }
                    self.savedOrderIDs.removeAll { $0 == record.id }
                    if let syncErr = finalSyncError {
                        self.errorAlert = syncErr
                    }
                }
            } catch {
                await MainActor.run {
                    self.removingStickerID = nil
                    self.handleError(error)
                }
            }
        }
    }

    private func handleError(_ error: Error) {
        if let stickerError = error as? StickerError, stickerError.needsFullDiskAccess {
            accessStatus = .needsFullDiskAccess
            requestFullDiskAccess(reloadLibraryWhenGranted: tab == .library)
        } else {
            errorAlert = error.localizedDescription
        }
    }
}

// MARK: - Window Styling Helper

private struct WindowChromeConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            guard let window = view?.window else { return }
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            if window.toolbar == nil {
                window.toolbar = NSToolbar(identifier: "StickerImportEmptyToolbar")
                window.toolbarStyle = .unified
            }
            window.isMovableByWindowBackground = true
            window.backgroundColor = Theme.windowNSColor
            window.minSize = NSSize(width: 640, height: 480)
        }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - Main Window

private struct ContentView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var permissions = PermissionAssistant.shared
    @State private var isDropTargeted = false
    @State private var isDropCanvasHovered = false
    @State private var previewLightBackdrop = false
    @State private var draggingStickerID: UUID?
    @FocusState private var isCreateTextFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            topBar
                .zIndex(1)
            if model.accessStatus == .needsFullDiskAccess {
                permissionStrip
            }
            Rectangle().fill(Theme.borderSubtle).frame(height: 1)

            Group {
                switch model.tab {
                case .importImage: importWorkspace
                case .create: createWorkspace
                case .library: libraryWorkspace
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.bgBase)
        .background(WindowChromeConfigurator())
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 640, minHeight: 480)
        .onAppear { model.handleLaunch() }
        .onChange(of: model.tab) { _, newTab in
            if newTab == .create {
                DispatchQueue.main.async {
                    isCreateTextFocused = true
                }
            }
        }
        .alert("Sticker Import", isPresented: Binding(
            get: { model.errorAlert != nil },
            set: { if !$0 { model.errorAlert = nil } }
        )) {
            Button("OK") { model.errorAlert = nil }
        } message: {
            Text(model.errorAlert ?? "")
        }
        .alert("Remove sticker?", isPresented: Binding(
            get: { model.removal != nil },
            set: { if !$0 { model.removal = nil } }
        )) {
            Button("Cancel", role: .cancel) { model.removal = nil }
            Button("Remove", role: .destructive) {
                if let record = model.removal { model.remove(record) }
                model.removal = nil
            }
        } message: {
            Text("A backup will be saved first, then Messages and stickersd will restart to sync.")
        }
    }

    // MARK: Top Bar

    private var topBar: some View {
        ZStack {
            HStack(spacing: 0) {
                Text("Sticker Import")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.leading, 94)

                Spacer()

                HStack(spacing: 6) {
                    if model.tab == .library {
                        if model.hasUnsavedOrder || model.reorderButtonState != .idle {
                            if model.hasUnsavedOrder && !model.reorderButtonState.isLoading {
                                IconToolbarButton(systemName: "arrow.uturn.backward", help: "Revert order") {
                                    model.revertOrder()
                                }
                            }
                            ActionSaveButton(
                                idleTitle: "Save Order",
                                addedTitle: "Saved",
                                state: model.reorderButtonState,
                                isEnabled: model.hasUnsavedOrder && !model.isMutatingStore,
                                compact: true
                            ) {
                                model.saveOrder()
                            }
                            .keyboardShortcut("s", modifiers: .command)
                        } else {
                            IconToolbarButton(
                                systemName: "arrow.clockwise",
                                help: "Refresh library (⌘R)",
                                isSpinning: model.isLoadingLibrary
                            ) {
                                model.loadLibrary()
                            }
                            .disabled(model.isLoadingLibrary)
                        }
                    }
                    if let backup = model.lastBackup {
                        IconToolbarButton(systemName: "folder", help: "Show last backup in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([backup])
                        }
                    }
                }
                .padding(.trailing, 24)
            }

            // Mathematically centered tab switcher (above the chrome row for full hit-testing)
            HStack(spacing: 2) {
                NavTabButton("Import", count: nil, isSelected: model.tab == .importImage) {
                    model.selectTab(.importImage)
                }
                NavTabButton("Create", count: nil, isSelected: model.tab == .create) {
                    model.selectTab(.create)
                }
                NavTabButton(
                    "Library",
                    count: model.hasLoadedLibrary ? model.records.count : nil,
                    isSelected: model.tab == .library
                ) {
                    model.selectTab(.library)
                }
            }
            .padding(3)
            .background(Theme.bgSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(Theme.borderSubtle, lineWidth: 1)
            )
        }
        .frame(height: 52)
        .background(Theme.bgBase, ignoresSafeAreaEdges: [])
    }

    // MARK: Permission Strip

    private var permissionStrip: some View {
        let awaitingSettings = permissions.activePane == .fullDiskAccess
        return VStack(spacing: 0) {
            Rectangle().fill(Theme.borderSubtle).frame(height: 1)
            HStack(spacing: 10) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.warning)
                Text(awaitingSettings
                     ? "Drag Sticker Import into Full Disk Access in System Settings."
                     : "Full Disk Access is required to read and update Personal Stickers.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                QuietButton(awaitingSettings ? "Open Settings" : "Grant Access", style: .primary, compact: true) {
                    model.requestFullDiskAccess(reloadLibraryWhenGranted: model.tab == .library)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 9)
            .background(Theme.bgSurface, ignoresSafeAreaEdges: [])
        }
    }

    // MARK: Import Workspace

    private var importWorkspace: some View {
        VStack(spacing: 16) {
            dropCanvas
            if model.selection != nil || model.inlineWarning != nil {
                actionBar
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var dropCanvas: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(dropCanvasBackground)

            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    style: StrokeStyle(
                        lineWidth: 1,
                        dash: model.selection == nil ? [6, 5] : []
                    )
                )
                .foregroundStyle(dropCanvasBorder)

            if let selected = model.selection {
                ZStack(alignment: .topTrailing) {
                    Image(nsImage: selected.image)
                        .resizable()
                        .scaledToFit()
                        .padding(28)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    IconToolbarButton(systemName: "xmark", help: "Clear image (Esc)") {
                        model.clearSelection()
                    }
                    .keyboardShortcut(.cancelAction)
                    .padding(12)
                }
            } else {
                Button {
                    model.pickImage()
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: "plus")
                            .font(.system(size: 20, weight: .light))
                            .foregroundStyle(isDropTargeted ? Theme.accent : (isDropCanvasHovered ? Theme.textPrimary : Theme.textTertiary))
                            .frame(width: 40, height: 40)
                            .background(Theme.bgElevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(isDropTargeted ? Theme.accent.opacity(0.6) : (isDropCanvasHovered ? Theme.borderHover : Theme.borderSubtle), lineWidth: 1)
                            )
                            .padding(.bottom, 4)

                        Text(isDropTargeted ? "Release to load image" : "Drop an image")
                            .font(.system(size: 14.5, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)

                        Text("Paste with ⌘V or click to browse")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(model.isMutatingStore)
                .onHover { hovering in
                    isDropCanvasHovered = hovering
                    if hovering {
                        NSCursor.pointingHand.set()
                    } else {
                        NSCursor.arrow.set()
                    }
                }
                .onDisappear {
                    if isDropCanvasHovered {
                        isDropCanvasHovered = false
                        NSCursor.arrow.set()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeOut(duration: 0.12), value: isDropCanvasHovered)
        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
    }

    private var dropCanvasBackground: Color {
        if isDropTargeted { return Theme.bgElevated }
        if model.selection == nil && isDropCanvasHovered { return Theme.bgElevated.opacity(0.75) }
        return Theme.bgSurface
    }

    private var dropCanvasBorder: Color {
        if isDropTargeted { return Theme.accent.opacity(0.85) }
        if model.selection == nil { return isDropCanvasHovered ? Theme.borderStrong : Theme.borderHover }
        return Theme.borderSubtle
    }

    private var actionBar: some View {
        HStack(spacing: 12) {
            if let selected = model.selection {
                VStack(alignment: .leading, spacing: 2) {
                    Text(selected.label)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let warning = model.inlineWarning {
                        Text(warning)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.warning)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        Text(selected.outputSummary)
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                Spacer()
                QuietButton("Replace", style: .secondary) {
                    model.pickImage()
                }
                .disabled(model.isMutatingStore)
                ActionSaveButton(
                    idleTitle: "Add Sticker",
                    addedTitle: "Added",
                    state: model.importButtonState,
                    isEnabled: !model.isMutatingStore
                ) {
                    model.importSelection()
                }
                .keyboardShortcut(.return, modifiers: [])
            } else if let warning = model.inlineWarning {
                Text(warning)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.warning)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
            }
        }
        .frame(minHeight: 36)
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                Task { @MainActor in model.setSelectedURL(url) }
            }
            return true
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                guard let data, let image = NSImage(data: data) else { return }
                Task { @MainActor in
                    model.setDroppedImage(data: data, image: image)
                }
            }
            return true
        }
        return false
    }

    // MARK: Create Workspace

    private static let textColorPresets: [(String, RGBAColor)] = [
        ("White", RGBAColor(hex: 0xFFFFFF)),
        ("Black", RGBAColor(hex: 0x0A0A0A)),
        ("Red", RGBAColor(hex: 0xEF4444)),
        ("Green", RGBAColor(hex: 0x22C55E)),
        ("Amber", RGBAColor(hex: 0xF59E0B)),
        ("Blue", RGBAColor(hex: 0x3B82F6)),
        ("Purple", RGBAColor(hex: 0xA855F7)),
        ("Pink", RGBAColor(hex: 0xEC4899)),
    ]

    private static let outlineColorPresets: [(String, RGBAColor)] = [
        ("Black", RGBAColor(hex: 0x0A0A0A)),
        ("White", RGBAColor(hex: 0xFFFFFF)),
        ("Red", RGBAColor(hex: 0xEF4444)),
        ("Green", RGBAColor(hex: 0x22C55E)),
        ("Amber", RGBAColor(hex: 0xF59E0B)),
        ("Blue", RGBAColor(hex: 0x3B82F6)),
        ("Purple", RGBAColor(hex: 0xA855F7)),
    ]

    private var textColorBinding: Binding<Color> {
        Binding(
            get: { Color(nsColor: model.textDraft.textColor.nsColor) },
            set: { newColor in
                model.textDraft.textColor = RGBAColor(nsColor: NSColor(newColor))
            }
        )
    }

    private var outlineColorBinding: Binding<Color> {
        Binding(
            get: {
                let rgba = model.textDraft.outlineColor ?? model.lastOutlineColor
                return Color(nsColor: rgba.nsColor)
            },
            set: { newColor in
                let rgba = RGBAColor(nsColor: NSColor(newColor))
                model.lastOutlineColor = rgba
                model.textDraft.outlineColor = rgba
                if model.textDraft.outlineScale <= 0.001 {
                    model.textDraft.outlineScale = 0.08
                }
            }
        )
    }

    private var createWorkspace: some View {
        VStack(spacing: 14) {
            createPreviewCanvas
            createControlPanel
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var createPreviewCanvas: some View {
        ZStack(alignment: .topTrailing) {
            TransparencyCheckerboard(lightMode: previewLightBackdrop)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

            if let rendered = model.renderedTextPreview {
                Image(nsImage: rendered.nsImage)
                    .resizable()
                    .scaledToFit()
                    .padding(32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let ghost = model.renderedGhostPreview {
                Image(nsImage: ghost.nsImage)
                    .resizable()
                    .scaledToFit()
                    .padding(32)
                    .opacity(0.28)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Button {
                previewLightBackdrop.toggle()
            } label: {
                Image(systemName: previewLightBackdrop ? "moon" : "sun.max")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(previewLightBackdrop ? Color(nsColor: NSColor(calibratedWhite: 0.14, alpha: 1)) : Theme.textSecondary)
                    .frame(width: 28, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(previewLightBackdrop ? Color.white.opacity(0.55) : Theme.bgBase.opacity(0.72))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(previewLightBackdrop ? Color.black.opacity(0.12) : Theme.borderSubtle, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .help(previewLightBackdrop ? "Preview on dark transparency grid" : "Preview on light transparency grid")
            .accessibilityLabel(previewLightBackdrop ? "Preview on dark transparency grid" : "Preview on light transparency grid")
            .padding(12)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Theme.borderSubtle, lineWidth: 1)
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture {
            isCreateTextFocused = true
        }
    }

    private var createControlPanel: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                HStack(spacing: 8) {
                    TextField("Bearish", text: $model.textDraft.text, axis: .vertical)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                        .textFieldStyle(.plain)
                        .lineLimit(1...3)
                        .focused($isCreateTextFocused)

                    if !model.textDraft.text.isEmpty {
                        Button {
                            model.textDraft.text = ""
                            isCreateTextFocused = true
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Theme.textTertiary)
                                .frame(width: 20, height: 20)
                                .background(Theme.bgElevated, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Clear text")
                        .accessibilityLabel("Clear text")
                    }
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 34)
                .padding(.vertical, 2)
                .background(Theme.bgBase, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(isCreateTextFocused ? Theme.borderHover : Theme.borderSubtle, lineWidth: 1)
                )

                ActionSaveButton(
                    idleTitle: "Add to Library",
                    addedTitle: "Added",
                    state: model.createButtonState,
                    isEnabled: model.hasCreateText && !model.isMutatingStore
                ) {
                    model.importCreatedSticker()
                }
                .keyboardShortcut(.return, modifiers: .command)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Rectangle().fill(Theme.borderSubtle).frame(height: 1)

            VStack(spacing: 9) {
                HStack(spacing: 10) {
                    Text("Text")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 48, alignment: .leading)

                    HStack(spacing: 6) {
                        ForEach(Self.textColorPresets, id: \.0) { name, swatch in
                            ColorSwatchButton(
                                color: swatch,
                                label: name,
                                isSelected: model.textDraft.textColor.isClose(to: swatch)
                            ) {
                                model.textDraft.textColor = swatch
                            }
                        }

                        Rectangle()
                            .fill(Theme.borderSubtle)
                            .frame(width: 1, height: 14)
                            .padding(.horizontal, 2)

                        ColorPicker("", selection: textColorBinding, supportsOpacity: false)
                            .labelsHidden()
                            .help("Custom text color")
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 2) {
                        ForEach(TextStickerFontStyle.allCases) { style in
                            let selected = model.textDraft.fontStyle == style
                            Button {
                                model.textDraft.fontStyle = style
                            } label: {
                                Text(style.rawValue)
                                    .font(.system(size: 11.5, weight: selected ? .medium : .regular))
                                    .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .fill(selected ? Theme.bgElevated : Color.clear)
                                    )
                                    .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(2)
                    .background(Theme.bgBase, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(Theme.borderSubtle, lineWidth: 1)
                    )
                }

                HStack(spacing: 10) {
                    Text("Outline")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 48, alignment: .leading)

                    HStack(spacing: 6) {
                        NoOutlineSwatchButton(isSelected: model.textDraft.outlineColor == nil) {
                            model.textDraft.outlineColor = nil
                        }

                        ForEach(Self.outlineColorPresets, id: \.0) { name, swatch in
                            ColorSwatchButton(
                                color: swatch,
                                label: "\(name) outline",
                                isSelected: model.textDraft.outlineColor?.isClose(to: swatch) == true
                            ) {
                                model.lastOutlineColor = swatch
                                model.textDraft.outlineColor = swatch
                                if model.textDraft.outlineScale <= 0.001 {
                                    model.textDraft.outlineScale = 0.08
                                }
                            }
                        }

                        Rectangle()
                            .fill(Theme.borderSubtle)
                            .frame(width: 1, height: 14)
                            .padding(.horizontal, 2)

                        ColorPicker("", selection: outlineColorBinding, supportsOpacity: false)
                            .labelsHidden()
                            .help("Custom outline color")
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 8) {
                        Text("Outline width")
                            .font(.system(size: 11.5))
                            .foregroundStyle(model.textDraft.outlineColor == nil ? Theme.textTertiary : Theme.textSecondary)

                        QuietSlider(
                            value: $model.textDraft.outlineScale,
                            range: 0.03...0.16,
                            enabled: model.textDraft.outlineColor != nil
                        )
                        .frame(width: 104)
                    }
                    .opacity(model.textDraft.outlineColor == nil ? 0.45 : 1.0)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .background(Theme.bgSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Theme.borderSubtle, lineWidth: 1)
        )
    }

    // MARK: Library Workspace

    private var libraryWorkspace: some View {
        Group {
            if model.records.isEmpty {
                VStack(spacing: 10) {
                    if model.isLoadingLibrary {
                        ButtonSpinner(color: Theme.textSecondary, size: 18)
                        Text("Loading library…")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.textSecondary)
                    } else {
                        Text(model.hasLoadedLibrary ? "No Personal Stickers" : "Personal Stickers")
                            .font(.system(size: 14.5, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                        Text(model.hasLoadedLibrary
                             ? "Images and text stickers you add appear here."
                             : "Load your local Personal Stickers library.")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.textSecondary)
                        if !model.hasLoadedLibrary {
                            QuietButton("Load Library", style: .secondary) {
                                model.loadLibrary()
                            }
                            .padding(.top, 4)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 132, maximum: 168), spacing: 12)],
                        spacing: 12
                    ) {
                        ForEach(model.records) { record in
                            StickerTile(
                                record: record,
                                isRemoving: model.removingStickerID == record.id,
                                isDragging: draggingStickerID == record.id,
                                actionsDisabled: model.isMutatingStore
                            ) {
                                model.removal = record
                            }
                            .onDrag {
                                guard !model.isMutatingStore else {
                                    return NSItemProvider()
                                }
                                draggingStickerID = record.id
                                return NSItemProvider(object: record.id.uuidString as NSString)
                            }
                            .onDrop(
                                of: [.text],
                                delegate: StickerReorderDropDelegate(
                                    targetID: record.id,
                                    records: $model.records,
                                    draggingID: $draggingStickerID,
                                    onReordered: { model.markOrderEdited() }
                                )
                            )
                        }
                    }
                    .padding(24)
                }
                .onDrop(
                    of: [.text],
                    delegate: StickerGridFallbackDropDelegate(draggingID: $draggingStickerID)
                )
            }
        }
    }
}

// MARK: - Reusable Quiet Controls

private struct StickerReorderDropDelegate: DropDelegate {
    let targetID: UUID
    @Binding var records: [StickerRecord]
    @Binding var draggingID: UUID?
    let onReordered: () -> Void

    func dropEntered(info: DropInfo) {
        guard let dragged = draggingID, dragged != targetID,
              let fromIndex = records.firstIndex(where: { $0.id == dragged }),
              let toIndex = records.firstIndex(where: { $0.id == targetID }) else {
            return
        }
        withAnimation(.snappy(duration: 0.22)) {
            records.move(
                fromOffsets: IndexSet(integer: fromIndex),
                toOffset: toIndex > fromIndex ? toIndex + 1 : toIndex
            )
        }
        onReordered()
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingID = nil
        return true
    }
}

private struct StickerGridFallbackDropDelegate: DropDelegate {
    @Binding var draggingID: UUID?

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingID = nil
        return true
    }

    func dropExited(info: DropInfo) {
        draggingID = nil
    }
}

private struct StickerTile: View {
    let record: StickerRecord
    let isRemoving: Bool
    var isDragging: Bool = false
    let actionsDisabled: Bool
    let onRemove: () -> Void

    @State private var isHovered = false
    @State private var isDeleteHovered = false

    private var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(record.byteCount), countStyle: .file)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isHovered && !isDragging ? Theme.bgElevated : Theme.bgSurface)
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isDragging ? Theme.borderStrong : (isHovered ? Theme.borderHover : Theme.borderSubtle), lineWidth: 1)

            if let image = record.image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding(14)
                    .opacity(isRemoving ? 0.3 : (isDragging ? 0.32 : 1.0))
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(Theme.textTertiary)
            }

            if isRemoving {
                ButtonSpinner(color: Theme.textPrimary, size: 18)
            } else if isHovered && !isDragging && !actionsDisabled {
                VStack {
                    HStack {
                        Spacer()
                        Button(action: onRemove) {
                            Image(systemName: "trash")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(isDeleteHovered ? Theme.destructive : Theme.textSecondary)
                                .frame(width: 26, height: 26)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(Theme.bgBase.opacity(0.88))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .stroke(isDeleteHovered ? Theme.destructive.opacity(0.5) : Theme.borderHover, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .onHover { isDeleteHovered = $0 }
                        .help("Remove sticker")
                        .accessibilityLabel("Remove sticker")
                    }
                    Spacer()
                    HStack {
                        Text(formattedSize)
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.bgBase.opacity(0.82), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        Spacer()
                    }
                }
                .padding(7)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

private struct TransparencyCheckerboard: View {
    let lightMode: Bool

    var body: some View {
        Canvas { context, size in
            let tile: CGFloat = 12
            let colorA: Color = lightMode
                ? Color(nsColor: NSColor(calibratedRed: 0.83, green: 0.825, blue: 0.81, alpha: 1))
                : Color(nsColor: NSColor(calibratedRed: 0.082, green: 0.082, blue: 0.078, alpha: 1))
            let colorB: Color = lightMode
                ? Color(nsColor: NSColor(calibratedRed: 0.76, green: 0.755, blue: 0.74, alpha: 1))
                : Color(nsColor: NSColor(calibratedRed: 0.106, green: 0.106, blue: 0.100, alpha: 1))

            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(colorA))

            var path = Path()
            let cols = Int(ceil(size.width / tile))
            let rows = Int(ceil(size.height / tile))
            for row in 0..<rows {
                for col in 0..<cols where (row + col) % 2 == 1 {
                    path.addRect(CGRect(x: CGFloat(col) * tile, y: CGFloat(row) * tile, width: tile, height: tile))
                }
            }
            context.fill(path, with: .color(colorB))
        }
    }
}

private struct ColorSwatchButton: View {
    let color: RGBAColor
    let label: String
    let isSelected: Bool
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(Color(nsColor: color.nsColor))
                    .frame(width: 18, height: 18)
                    .overlay(
                        Circle()
                            .stroke(Color.white.opacity(0.22), lineWidth: 1)
                    )

                if isSelected {
                    Circle()
                        .stroke(Theme.textPrimary, lineWidth: 1.5)
                        .frame(width: 24, height: 24)
                }
            }
            .frame(width: 24, height: 24)
            .scaleEffect(hovered && !isSelected ? 1.08 : 1.0)
            .animation(.easeOut(duration: 0.1), value: hovered)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

private struct NoOutlineSwatchButton: View {
    let isSelected: Bool
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(Theme.bgBase)
                    .frame(width: 18, height: 18)
                    .overlay(
                        Circle()
                            .stroke(Theme.borderHover, lineWidth: 1)
                    )
                    .overlay(
                        Rectangle()
                            .fill(Theme.destructive.opacity(0.85))
                            .frame(width: 14, height: 1.5)
                            .rotationEffect(.degrees(-45))
                    )

                if isSelected {
                    Circle()
                        .stroke(Theme.textPrimary, lineWidth: 1.5)
                        .frame(width: 24, height: 24)
                }
            }
            .frame(width: 24, height: 24)
            .scaleEffect(hovered && !isSelected ? 1.08 : 1.0)
            .animation(.easeOut(duration: 0.1), value: hovered)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("No outline")
        .accessibilityLabel("No outline")
    }
}

private struct QuietSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let enabled: Bool

    var body: some View {
        GeometryReader { geo in
            let knobSize: CGFloat = 12
            let trackWidth = max(1, geo.size.width - knobSize)
            let fraction = min(max((value - range.lowerBound) / (range.upperBound - range.lowerBound), 0), 1)
            let knobX = CGFloat(fraction) * trackWidth

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Theme.bgBase)
                    .frame(height: 4)
                    .overlay(Capsule().stroke(Theme.borderSubtle, lineWidth: 1))

                Capsule()
                    .fill(enabled ? Theme.textSecondary : Theme.textTertiary)
                    .frame(width: max(4, knobX + knobSize / 2), height: 4)

                Circle()
                    .fill(Theme.textPrimary)
                    .frame(width: knobSize, height: knobSize)
                    .overlay(Circle().stroke(Theme.bgBase.opacity(0.5), lineWidth: 1))
                    .offset(x: knobX)
            }
            .frame(height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        guard enabled else { return }
                        let clamped = min(max(drag.location.x - knobSize / 2, 0), trackWidth)
                        let pct = Double(clamped / trackWidth)
                        value = range.lowerBound + pct * (range.upperBound - range.lowerBound)
                    }
            )
        }
        .frame(height: 20)
    }
}

private struct QuietButton: View {
    enum Style { case primary, secondary }

    let title: String
    let style: Style
    let compact: Bool
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    init(_ title: String, style: Style = .secondary, compact: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.style = style
        self.compact = compact
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: compact ? 12 : 13, weight: .medium))
                .foregroundStyle(style == .primary ? Theme.bgBase : Theme.textPrimary)
                .padding(.horizontal, compact ? 11 : 14)
                .frame(height: compact ? 28 : 34)
                .background(backgroundColor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(style == .primary ? Color.clear : (hovered && isEnabled ? Theme.borderHover : Theme.borderSubtle), lineWidth: 1)
                )
                .opacity(isEnabled ? 1.0 : 0.38)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }

    private var backgroundColor: Color {
        switch style {
        case .primary:
            return (hovered && isEnabled) ? Color.white : Theme.textPrimary
        case .secondary:
            return (hovered && isEnabled) ? Theme.bgHover : Theme.bgElevated
        }
    }
}

private struct ButtonSpinner: View {
    let color: Color
    var size: CGFloat = 12.5

    @State private var rotating = false

    var body: some View {
        Circle()
            .trim(from: 0.08, to: 0.78)
            .stroke(color, style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
            .frame(width: size, height: size)
            .rotationEffect(.degrees(rotating ? 360 : 0))
            .onAppear {
                withAnimation(.linear(duration: 0.72).repeatForever(autoreverses: false)) {
                    rotating = true
                }
            }
    }
}

private struct ActionSaveButton: View {
    let idleTitle: String
    let addedTitle: String
    let state: SaveButtonState
    let isEnabled: Bool
    var compact: Bool = false
    let action: () -> Void

    @State private var hovered = false

    private var canClick: Bool {
        isEnabled && !state.isLoading
    }

    var body: some View {
        Button {
            if canClick { action() }
        } label: {
            HStack(spacing: compact ? 6 : 7) {
                switch state {
                case .idle:
                    Text(idleTitle)
                case .loading(let label):
                    ButtonSpinner(color: Theme.bgBase, size: compact ? 11 : 12)
                    Text(label)
                case .added:
                    Image(systemName: "checkmark")
                        .font(.system(size: compact ? 10.5 : 11.5, weight: .bold))
                        .foregroundStyle(Theme.accent)
                    Text(addedTitle)
                }
            }
            .font(.system(size: compact ? 12 : 13, weight: .medium))
            .foregroundStyle(Theme.bgBase)
            .padding(.horizontal, compact ? 11 : 14)
            .frame(height: compact ? 28 : 34)
            .background(backgroundColor, in: RoundedRectangle(cornerRadius: compact ? 7 : 8, style: .continuous))
            .opacity(buttonOpacity)
            .animation(.easeOut(duration: 0.15), value: state)
        }
        .buttonStyle(.plain)
        .disabled(!canClick)
        .onHover { hovered = $0 }
    }

    private var backgroundColor: Color {
        (hovered && canClick) ? Color.white : Theme.textPrimary
    }

    private var buttonOpacity: Double {
        if state.isLoading { return 0.92 }
        if state == .added { return 1.0 }
        return isEnabled ? 1.0 : 0.38
    }
}

private struct NavTabButton: View {
    let title: String
    let count: Int?
    let isSelected: Bool
    let action: () -> Void

    @State private var hovered = false

    init(_ title: String, count: Int?, isSelected: Bool, action: @escaping () -> Void) {
        self.title = title
        self.count = count
        self.isSelected = isSelected
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected || hovered ? Theme.textPrimary : Theme.textSecondary)
                if let count {
                    Text("\(count)")
                        .font(.system(size: 11.5, weight: .regular).monospacedDigit())
                        .foregroundStyle(isSelected ? Theme.textSecondary : Theme.textTertiary)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 28)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? Theme.bgElevated : (hovered ? Theme.bgElevated.opacity(0.5) : Color.clear))
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.1), value: hovered)
    }
}

private struct IconToolbarButton: View {
    let systemName: String
    let help: String
    var isSpinning: Bool = false
    let action: () -> Void

    @State private var hovered = false
    @State private var spinAngle: Double = 0

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(hovered ? Theme.textPrimary : Theme.textSecondary)
                .rotationEffect(.degrees(spinAngle))
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hovered ? Theme.bgHover : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(hovered ? Theme.borderSubtle : Color.clear, lineWidth: 1)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .onChange(of: isSpinning, initial: true) { _, spinning in
            if spinning {
                withAnimation(.linear(duration: 0.8).repeatForever(autoreverses: false)) {
                    spinAngle = 360
                }
            } else {
                withAnimation(.easeOut(duration: 0.15)) {
                    spinAngle = 0
                }
            }
        }
        .help(help)
        .accessibilityLabel(help)
    }
}
