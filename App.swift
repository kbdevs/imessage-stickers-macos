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
                Button("Paste Image") { model.pasteImageFromClipboard() }
                    .keyboardShortcut("v", modifiers: .command)
            }
            CommandMenu("View") {
                Button("Import") { model.selectTab(.create) }
                    .keyboardShortcut("1", modifiers: .command)
                Button("Library") { model.selectTab(.library) }
                    .keyboardShortcut("2", modifiers: .command)
                Divider()
                Button("Refresh Library") { model.loadLibrary() }
                    .keyboardShortcut("r", modifiers: .command)
            }
        }
    }
}

private enum Tab: Hashable { case create, library }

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

private struct StatusNotice: Equatable {
    enum Tone { case success, warning, error }
    let tone: Tone
    let text: String
    let backupURL: URL?
    let showLibraryLink: Bool
}

private enum FullDiskAccessSettings {
    static let privacyURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    @MainActor
    static func open() {
        NSWorkspace.shared.open(privacyURL)
    }

    @MainActor
    static func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }
}

// MARK: - App State

@MainActor
private final class AppModel: ObservableObject {
    let store = StickerStore.live()

    @Published var tab: Tab = .create
    @Published var selection: SelectedImage?
    @Published var busyLabel: String?
    @Published var notice: StatusNotice?
    @Published var errorAlert: String?
    @Published var records: [StickerRecord] = []
    @Published var hasLoadedLibrary = false
    @Published var removal: StickerRecord?
    @Published var lastBackup: URL?
    @Published var accessStatus: StickerAccessStatus = .granted

    var isBusy: Bool { busyLabel != nil }

    private let accessPanel = FullDiskAccessPanelController()
    private var hasPromptedOnLaunch = false
    private var pendingLibraryReload = false
    private var activeObserver: NSObjectProtocol?

    init() {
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

    deinit {
        if let observer = activeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func handleLaunch() {
        Task { @MainActor in
            self.refreshAccess(autoReloadIfGranted: false)
            if self.accessStatus == .needsFullDiskAccess && !self.hasPromptedOnLaunch {
                self.hasPromptedOnLaunch = true
                self.requestFullDiskAccess()
            }
        }
    }

    func selectTab(_ newTab: Tab) {
        tab = newTab
        if newTab == .library && !hasLoadedLibrary && !isBusy {
            loadLibrary()
        }
    }

    func refreshAccess(autoReloadIfGranted: Bool = false) {
        let previous = accessStatus
        let current = store.checkAccess()
        accessStatus = current
        if current == .granted {
            if previous != .granted || pendingLibraryReload {
                let shouldReload = pendingLibraryReload || tab == .library
                pendingLibraryReload = false
                if autoReloadIfGranted && shouldReload && !isBusy {
                    loadLibrary()
                }
            }
        }
    }

    func requestFullDiskAccess(reloadLibraryWhenGranted: Bool = false) {
        if reloadLibraryWhenGranted {
            pendingLibraryReload = true
        }
        FullDiskAccessSettings.open()
        accessPanel.present(store: store) { [weak self] in
            guard let self else { return }
            self.accessStatus = .granted
            NSApp.activate(ignoringOtherApps: true)
            if self.pendingLibraryReload || self.tab == .library {
                self.pendingLibraryReload = false
                self.loadLibrary()
            }
        }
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
            notice = StatusNotice(tone: .error, text: "Couldn't read \(url.lastPathComponent).", backupURL: nil, showLibraryLink: false)
            return
        }
        let size = StickerStore.imagePixelSize(at: url)
        selection = SelectedImage(label: url.lastPathComponent, image: image, pixelSize: size, sourceURL: url, rawData: nil)
        notice = nil
        tab = .create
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
            selection = SelectedImage(label: "Pasted image", image: image,
                                      pixelSize: StickerStore.imagePixelSize(data: png),
                                      sourceURL: nil, rawData: png)
            notice = nil
            tab = .create
            return
        }
        if let tiff = pb.data(forType: .tiff), let image = NSImage(data: tiff) {
            selection = SelectedImage(label: "Pasted image", image: image,
                                      pixelSize: StickerStore.imagePixelSize(data: tiff),
                                      sourceURL: nil, rawData: tiff)
            notice = nil
            tab = .create
        }
    }

    func clearSelection() {
        selection = nil
    }

    func importSelection() {
        guard let selected = selection else { return }
        refreshAccess()
        if accessStatus == .needsFullDiskAccess {
            requestFullDiskAccess()
            return
        }

        notice = nil
        busyLabel = "Encoding image…"
        let store = self.store
        Task.detached {
            do {
                let representations: [Representation]
                if let url = selected.sourceURL {
                    representations = try store.prepare(url)
                } else if let data = selected.rawData {
                    representations = try store.prepare(imageData: data)
                } else {
                    throw StickerError("No image selected.")
                }

                await MainActor.run { self.busyLabel = "Closing Messages & stickersd…" }
                let session = store.prepareForLiveWrite()

                await MainActor.run { self.busyLabel = "Backing up & saving…" }
                let backup = try store.makeBackup()
                let id = try store.add(representations)

                await MainActor.run { self.busyLabel = "Restarting Messages for sync…" }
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
                    id: id,
                    created: Date().timeIntervalSinceReferenceDate,
                    image: stillData.flatMap { NSImage(data: $0) } ?? selected.image,
                    byteCount: representations.reduce(0) { $0 + $1.data.count }
                )

                let result = StickerImportResult(
                    identifier: id,
                    backup: backup,
                    record: record,
                    restartedMessages: restartedMessages,
                    syncError: syncError
                )

                await MainActor.run {
                    self.busyLabel = nil
                    self.lastBackup = result.backup
                    self.selection = nil
                    if let newRecord = result.record, self.hasLoadedLibrary {
                        self.records.insert(newRecord, at: 0)
                    }
                    if let syncErr = result.syncError {
                        self.notice = StatusNotice(tone: .warning, text: syncErr, backupURL: result.backup, showLibraryLink: true)
                    } else {
                        let syncText = result.restartedMessages
                            ? "Added · Messages & stickersd restarted for sync"
                            : "Added · stickersd restarted for sync"
                        self.notice = StatusNotice(tone: .success, text: syncText, backupURL: result.backup, showLibraryLink: true)
                    }
                }
            } catch {
                await self.handleError(error)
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
        busyLabel = "Reading library…"
        let store = self.store
        Task.detached {
            do {
                let loaded = try store.library()
                await MainActor.run {
                    self.busyLabel = nil
                    self.records = loaded
                    self.hasLoadedLibrary = true
                }
            } catch {
                await self.handleError(error)
            }
        }
    }

    func remove(_ record: StickerRecord) {
        refreshAccess()
        if accessStatus == .needsFullDiskAccess {
            requestFullDiskAccess()
            return
        }
        notice = nil
        busyLabel = "Closing Messages & stickersd…"
        let store = self.store
        Task.detached {
            do {
                _ = try store.remove(record.id, apply: false)
                let session = store.prepareForLiveWrite()

                await MainActor.run { self.busyLabel = "Backing up & removing…" }
                let backup = try store.makeBackup()
                _ = try store.remove(record.id, apply: true)

                await MainActor.run { self.busyLabel = "Restarting Messages for sync…" }
                var restartedMessages = false
                var syncError: String?
                do {
                    let outcome = try store.requestSync(relaunchMessages: session.messagesWasRunning)
                    restartedMessages = outcome.restartedMessages
                } catch {
                    syncError = error.localizedDescription
                }

                let finalSyncError = syncError
                let finalRestartedMessages = restartedMessages
                await MainActor.run {
                    self.busyLabel = nil
                    self.lastBackup = backup
                    self.records.removeAll { $0.id == record.id }
                    if let syncErr = finalSyncError {
                        self.notice = StatusNotice(tone: .warning, text: syncErr, backupURL: backup, showLibraryLink: false)
                    } else {
                        let syncText = finalRestartedMessages
                            ? "Removed · Messages & stickersd restarted for sync"
                            : "Removed · stickersd restarted for sync"
                        self.notice = StatusNotice(tone: .success, text: syncText, backupURL: backup, showLibraryLink: false)
                    }
                }
            } catch {
                await self.handleError(error)
            }
        }
    }

    private func handleError(_ error: Error) {
        busyLabel = nil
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

// MARK: - Floating Full Disk Access Overlay

private final class FloatingAccessPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class FullDiskAccessOverlayState: ObservableObject {
    @Published var granted = false
    @Published var isDragging = false
    @Published var isHoveringDragWell = false
    @Published var dragDirectionHint = "Drag into Full Disk Access"
}

@MainActor
private final class FullDiskAccessPanelController: NSObject, NSWindowDelegate {
    private var panel: FloatingAccessPanel?
    private let state = FullDiskAccessOverlayState()
    private var pollTimer: Timer?
    private var repositionTasks: [DispatchWorkItem] = []
    private var userMovedPanel = false
    private var isAutoPositioning = false
    private var store: StickerStore?
    private var onGranted: (() -> Void)?

    private let panelSize = NSSize(width: 324, height: 374)

    func present(store: StickerStore, onGranted: @escaping () -> Void) {
        self.store = store
        self.onGranted = onGranted
        self.state.granted = false
        self.state.isDragging = false
        self.userMovedPanel = false

        let panel = ensurePanel()
        positionInitial(panel)
        panel.orderFrontRegardless()

        schedulePositionNearSystemSettings()
        startPolling()
    }

    func dismiss() {
        stopPolling()
        cancelRepositions()
        panel?.orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
        stopPolling()
        cancelRepositions()
    }

    func windowDidMove(_ notification: Notification) {
        if !isAutoPositioning {
            userMovedPanel = true
        }
    }

    private func ensurePanel() -> FloatingAccessPanel {
        if let existing = panel {
            return existing
        }
        let panel = FloatingAccessPanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.delegate = self
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = Theme.windowNSColor
        panel.animationBehavior = .utilityWindow

        let rootView = FullDiskAccessOverlayView(
            state: state,
            onOpenSettings: { [weak self] in
                FullDiskAccessSettings.open()
                self?.userMovedPanel = false
                self?.schedulePositionNearSystemSettings()
            },
            onRevealInFinder: {
                FullDiskAccessSettings.revealAppInFinder()
            },
            onDragFinished: { [weak self] in
                self?.checkNow()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self?.checkNow()
                }
            }
        )
        .preferredColorScheme(.dark)

        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = NSRect(origin: .zero, size: panelSize)
        panel.contentView = hosting
        panel.setContentSize(panelSize)

        self.panel = panel
        return panel
    }

    private func startPolling() {
        stopPolling()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkNow()
            }
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func checkNow() {
        guard let store, !state.granted else { return }
        if store.checkAccess() == .granted {
            state.granted = true
            stopPolling()
            let callback = onGranted
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                self?.dismiss()
                callback?()
            }
        }
    }

    private func cancelRepositions() {
        repositionTasks.forEach { $0.cancel() }
        repositionTasks.removeAll()
    }

    private func positionInitial(_ panel: NSPanel) {
        if let settingsFrame = Self.systemSettingsAppKitFrame() {
            place(panel, relativeTo: settingsFrame, animated: false)
            return
        }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visible = screen.visibleFrame
        let origin = NSPoint(
            x: visible.maxX - panel.frame.width - 36,
            y: visible.maxY - panel.frame.height - 64
        )
        setOrigin(panel, origin, animated: false)
    }

    private func schedulePositionNearSystemSettings() {
        cancelRepositions()
        for delay in [0.35, 0.9, 1.6] {
            let item = DispatchWorkItem { [weak self] in
                guard let self, let panel = self.panel, panel.isVisible, !self.userMovedPanel else { return }
                if let settingsFrame = Self.systemSettingsAppKitFrame() {
                    self.place(panel, relativeTo: settingsFrame, animated: true)
                }
            }
            repositionTasks.append(item)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func place(_ panel: NSPanel, relativeTo settingsFrame: NSRect, animated: Bool) {
        let screen = NSScreen.screens.first(where: { $0.frame.intersects(settingsFrame) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let visible = screen?.visibleFrame else { return }

        let size = panel.frame.size
        let gap: CGFloat = 14
        let topAlignedY = max(visible.minY + 16, min(settingsFrame.maxY - size.height - 18, visible.maxY - size.height - 16))

        let originX: CGFloat
        let hint: String
        if settingsFrame.maxX + gap + size.width <= visible.maxX - 8 {
            originX = settingsFrame.maxX + gap
            hint = "← Drag into Full Disk Access"
        } else if settingsFrame.minX - gap - size.width >= visible.minX + 8 {
            originX = settingsFrame.minX - gap - size.width
            hint = "Drag into Full Disk Access →"
        } else {
            originX = max(visible.minX + 16, settingsFrame.minX + 18)
            hint = "Drag right into Full Disk Access →"
        }

        DispatchQueue.main.async { [weak self] in
            self?.state.dragDirectionHint = hint
        }
        setOrigin(panel, NSPoint(x: originX, y: topAlignedY), animated: animated)
    }

    private func setOrigin(_ panel: NSPanel, _ origin: NSPoint, animated: Bool) {
        isAutoPositioning = true
        let targetFrame = NSRect(origin: origin, size: panel.frame.size)
        panel.setFrame(targetFrame, display: true, animate: animated)
        isAutoPositioning = false
    }

    private static func systemSettingsAppKitFrame() -> NSRect? {
        guard let primaryHeight = NSScreen.screens.first?.frame.height,
              let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }

        for info in infoList {
            guard let owner = info[kCGWindowOwnerName as String] as? String,
                  owner == "System Settings" || owner == "System Preferences",
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  cgRect.width >= 380, cgRect.height >= 300
            else { continue }

            return NSRect(
                x: cgRect.origin.x,
                y: primaryHeight - cgRect.origin.y - cgRect.height,
                width: cgRect.width,
                height: cgRect.height
            )
        }
        return nil
    }
}

private enum AppIconHelper {
    static func iconImage(size: CGFloat) -> NSImage {
        if let icnsURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icns = NSImage(contentsOf: icnsURL) {
            icns.isTemplate = false
            icns.size = NSSize(width: size, height: size)
            return icns
        }
        if let appIcon = NSApp.applicationIconImage, appIcon.isValid {
            let copy = appIcon.copy() as? NSImage ?? appIcon
            copy.size = NSSize(width: size, height: size)
            return copy
        }
        return NSImage(size: NSSize(width: size, height: size))
    }
}

private struct DraggableAppBundleSurface: NSViewRepresentable {
    @ObservedObject var state: FullDiskAccessOverlayState
    let onDragFinished: () -> Void

    func makeNSView(context: Context) -> DraggableAppNSView {
        let view = DraggableAppNSView()
        view.onHoverChange = { [weak state] hovering in
            Task { @MainActor in state?.isHoveringDragWell = hovering }
        }
        view.onDragStateChange = { [weak state] dragging in
            Task { @MainActor in state?.isDragging = dragging }
        }
        view.onDragFinished = onDragFinished
        return view
    }

    func updateNSView(_ nsView: DraggableAppNSView, context: Context) {
        nsView.onDragFinished = onDragFinished
    }
}

private final class DraggableAppNSView: NSView, NSDraggingSource {
    var onHoverChange: ((Bool) -> Void)?
    var onDragStateChange: ((Bool) -> Void)?
    var onDragFinished: (() -> Void)?

    private var mouseDownPoint: NSPoint?
    private var didStartDrag = false
    private var trackingArea: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChange?(true)
        NSCursor.openHand.set()
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChange?(false)
        NSCursor.arrow.set()
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.openHand.set()
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        didStartDrag = false
        NSCursor.closedHand.set()
    }

    override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
        didStartDrag = false
        NSCursor.openHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard !didStartDrag, let start = mouseDownPoint else { return }
        let current = convert(event.locationInWindow, from: nil)
        if hypot(current.x - start.x, current.y - start.y) < 3 { return }

        didStartDrag = true
        let appURL = Bundle.main.bundleURL as NSURL
        let item = NSDraggingItem(pasteboardWriter: appURL)
        let iconSize: CGFloat = 72
        let dragIcon = AppIconHelper.iconImage(size: iconSize)
        let frame = NSRect(x: current.x - iconSize / 2,
                           y: current.y - iconSize / 2,
                           width: iconSize,
                           height: iconSize)
        item.setDraggingFrame(frame, contents: dragIcon)
        onDragStateChange?(true)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        [.copy, .link, .generic]
    }

    func draggingSession(_ session: NSDraggingSession,
                         endedAt screenPoint: NSPoint,
                         operation: NSDragOperation) {
        didStartDrag = false
        mouseDownPoint = nil
        onDragStateChange?(false)
        NSCursor.arrow.set()
        Task { @MainActor [weak self] in
            self?.onDragFinished?()
        }
    }
}

private struct FullDiskAccessOverlayView: View {
    @ObservedObject var state: FullDiskAccessOverlayState
    let onOpenSettings: () -> Void
    let onRevealInFinder: () -> Void
    let onDragFinished: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(state.granted ? "Full Disk Access granted" : "Full Disk Access")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(state.granted ? Theme.accent : Theme.textPrimary)
                Text("Required to read and update Apple's Personal Stickers store.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 20)

            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(state.isHoveringDragWell || state.isDragging ? Theme.bgElevated : Theme.bgSurface)
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                    .foregroundStyle(state.isHoveringDragWell || state.isDragging
                                     ? Theme.borderStrong
                                     : Theme.borderHover)

                VStack(spacing: 8) {
                    Image(nsImage: AppIconHelper.iconImage(size: 64))
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 64, height: 64)
                        .scaleEffect(state.isHoveringDragWell && !state.isDragging ? 1.04 : 1.0)
                        .opacity(state.isDragging ? 0.32 : 1.0)
                        .animation(.easeOut(duration: 0.14), value: state.isHoveringDragWell)
                        .animation(.easeOut(duration: 0.12), value: state.isDragging)

                    Text("Sticker Import.app")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)

                    Text(state.isDragging ? "Drop onto Full Disk Access list" : state.dragDirectionHint)
                        .font(.system(size: 12))
                        .foregroundStyle(state.isDragging ? Theme.accent : Theme.textSecondary)
                }
                .padding(.vertical, 14)
                .allowsHitTesting(false)

                DraggableAppBundleSurface(state: state, onDragFinished: onDragFinished)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .frame(height: 146)

            VStack(alignment: .leading, spacing: 8) {
                stepRow("1", "Drag **Sticker Import** into the Full Disk Access list.")
                stepRow("2", "Enable the toggle and choose **Quit & Reopen** if prompted.")
            }

            Spacer(minLength: 0)

            Rectangle()
                .fill(Theme.borderSubtle)
                .frame(height: 1)

            HStack(spacing: 8) {
                Text(state.granted ? "Ready" : "Waiting for access…")
                    .font(.system(size: 12))
                    .foregroundStyle(state.granted ? Theme.accent : Theme.textTertiary)
                Spacer()
                QuietButton("Finder", style: .secondary, compact: true, action: onRevealInFinder)
                QuietButton("Open Settings", style: .primary, compact: true, action: onOpenSettings)
            }
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 16)
        .frame(width: 324, height: 374)
        .background(Theme.bgBase)
    }

    private func stepRow(_ number: String, _ text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Text(number)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 18, height: 18)
                .background(Theme.bgElevated, in: Circle())
                .overlay(Circle().stroke(Theme.borderSubtle, lineWidth: 1))
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Main Window

private struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var isDropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            topBar
            if model.accessStatus == .needsFullDiskAccess {
                permissionStrip
            }
            Rectangle().fill(Theme.borderSubtle).frame(height: 1)

            Group {
                switch model.tab {
                case .create: importWorkspace
                case .library: libraryWorkspace
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if model.isBusy || model.notice != nil {
                Rectangle().fill(Theme.borderSubtle).frame(height: 1)
                statusFooter
            }
        }
        .background(Theme.bgBase)
        .background(WindowChromeConfigurator())
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 640, minHeight: 480)
        .onAppear { model.handleLaunch() }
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
        .disabled(model.isBusy)
    }

    // MARK: Top Bar

    private var topBar: some View {
        ZStack {
            // Mathematically centered tab switcher
            HStack(spacing: 2) {
                tabButton("Import", count: nil, isSelected: model.tab == .create) {
                    model.selectTab(.create)
                }
                tabButton(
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

            HStack(spacing: 0) {
                Text("Sticker Import")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.leading, 94)

                Spacer()

                HStack(spacing: 6) {
                    if model.tab == .library {
                        IconToolbarButton(systemName: "arrow.clockwise", help: "Refresh library (⌘R)") {
                            model.loadLibrary()
                        }
                    }
                    if let backup = model.lastBackup {
                        IconToolbarButton(systemName: "folder", help: "Show last backup in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([backup])
                        }
                    }
                }
                .padding(.trailing, 16)
            }
        }
        .frame(height: 52)
        .background(Theme.bgBase)
    }

    private func tabButton(_ title: String, count: Int?, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? Theme.textPrimary : Theme.textSecondary)
                if let count {
                    Text("\(count)")
                        .font(.system(size: 11.5, weight: .regular).monospacedDigit())
                        .foregroundStyle(isSelected ? Theme.textSecondary : Theme.textTertiary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? Theme.bgElevated : Color.clear)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: Permission Strip

    private var permissionStrip: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Theme.borderSubtle).frame(height: 1)
            HStack(spacing: 10) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.warning)
                Text("Full Disk Access is required to read and update Personal Stickers.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                QuietButton("Grant Access", style: .primary, compact: true) {
                    model.requestFullDiskAccess(reloadLibraryWhenGranted: model.tab == .library)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 9)
            .background(Theme.bgSurface)
        }
    }

    // MARK: Import Workspace

    private var importWorkspace: some View {
        VStack(spacing: 16) {
            dropCanvas
            actionBar
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var dropCanvas: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(isDropTargeted ? Theme.bgElevated : Theme.bgSurface)

            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    style: StrokeStyle(
                        lineWidth: 1,
                        dash: model.selection == nil ? [6, 5] : []
                    )
                )
                .foregroundStyle(
                    isDropTargeted
                        ? Theme.accent.opacity(0.85)
                        : (model.selection == nil ? Theme.borderHover : Theme.borderSubtle)
                )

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
                VStack(spacing: 8) {
                    Image(systemName: "plus")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(isDropTargeted ? Theme.accent : Theme.textTertiary)
                        .frame(width: 40, height: 40)
                        .background(Theme.bgElevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(isDropTargeted ? Theme.accent.opacity(0.6) : Theme.borderSubtle, lineWidth: 1)
                        )
                        .padding(.bottom, 4)

                    Text(isDropTargeted ? "Release to load image" : "Drop an image")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)

                    Text("Paste with ⌘V or click to browse")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onTapGesture {
            if model.selection == nil { model.pickImage() }
        }
        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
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
                    Text(selected.outputSummary)
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                QuietButton("Replace", style: .secondary) {
                    model.pickImage()
                }
                QuietButton("Add Sticker", style: .primary) {
                    model.importSelection()
                }
                .keyboardShortcut(.return, modifiers: [])
            } else {
                Text("Full image · Automatic backup · Restarts Messages to sync")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.textTertiary)
                Spacer()
                QuietButton("Choose Image…", style: .secondary) {
                    model.pickImage()
                }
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
                let size = StickerStore.imagePixelSize(data: data)
                Task { @MainActor in
                    model.selection = SelectedImage(label: "Dropped image", image: image,
                                                    pixelSize: size, sourceURL: nil, rawData: data)
                    model.notice = nil
                }
            }
            return true
        }
        return false
    }

    // MARK: Library Workspace

    private var libraryWorkspace: some View {
        Group {
            if model.records.isEmpty {
                VStack(spacing: 10) {
                    Text(model.hasLoadedLibrary ? "No Personal Stickers" : "Personal Stickers")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                    Text(model.hasLoadedLibrary
                         ? "Images you add in Import appear here."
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
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 132, maximum: 168), spacing: 12)],
                        spacing: 12
                    ) {
                        ForEach(model.records) { record in
                            StickerTile(record: record) {
                                model.removal = record
                            }
                        }
                    }
                    .padding(20)
                }
            }
        }
    }

    // MARK: Status Footer

    private var statusFooter: some View {
        HStack(spacing: 10) {
            if let busy = model.busyLabel {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.8)
                Text(busy)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
            } else if let notice = model.notice {
                let iconName: String = switch notice.tone {
                case .success: "checkmark.circle.fill"
                case .warning: "exclamationmark.triangle.fill"
                case .error: "xmark.circle.fill"
                }
                let iconColor: Color = switch notice.tone {
                case .success: Theme.accent
                case .warning: Theme.warning
                case .error: Theme.destructive
                }
                Image(systemName: iconName)
                    .font(.system(size: 13))
                    .foregroundStyle(iconColor)
                Text(notice.text)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                if notice.showLibraryLink && model.tab != .library {
                    FooterLink("View Library") { model.selectTab(.library) }
                }
                if let backup = notice.backupURL {
                    FooterLink("Show Backup") {
                        NSWorkspace.shared.activateFileViewerSelecting([backup])
                    }
                }
                Button {
                    model.notice = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 40)
        .background(Theme.bgSurface)
    }
}

// MARK: - Reusable Quiet Controls

private struct StickerTile: View {
    let record: StickerRecord
    let onRemove: () -> Void

    @State private var isHovered = false
    @State private var isDeleteHovered = false

    private var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(record.byteCount), countStyle: .file)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isHovered ? Theme.bgElevated : Theme.bgSurface)
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isHovered ? Theme.borderHover : Theme.borderSubtle, lineWidth: 1)

            if let image = record.image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding(14)
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(Theme.textTertiary)
            }

            if isHovered {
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

private struct QuietButton: View {
    enum Style { case primary, secondary }

    let title: String
    let style: Style
    let compact: Bool
    let action: () -> Void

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
                        .stroke(style == .primary ? Color.clear : (hovered ? Theme.borderHover : Theme.borderSubtle), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }

    private var backgroundColor: Color {
        switch style {
        case .primary:
            return hovered ? Color.white : Theme.textPrimary
        case .secondary:
            return hovered ? Theme.bgHover : Theme.bgElevated
        }
    }
}

private struct IconToolbarButton: View {
    let systemName: String
    let help: String
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(hovered ? Theme.textPrimary : Theme.textSecondary)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hovered ? Theme.bgHover : Theme.bgElevated.opacity(0.001))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(hovered ? Theme.borderSubtle : Color.clear, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct FooterLink: View {
    let title: String
    let action: () -> Void

    @State private var hovered = false

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hovered ? Theme.textPrimary : Theme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovered ? Theme.bgHover : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}
