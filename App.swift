import SwiftUI
import UniformTypeIdentifiers

@main
struct StickerImportApp: App {
    var body: some Scene {
        WindowGroup("Sticker Import") {
            ContentView()
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 940, height: 720)
    }
}

private enum Tab: Hashable { case create, library }

@MainActor
private final class AppModel: ObservableObject {
    let store = StickerStore.live()
    @Published var tab: Tab = .create
    @Published var imageURL: URL?
    @Published var busy = false
    @Published var alert: String?
    @Published var records: [StickerRecord] = []
    @Published var removal: StickerRecord?
    @Published var lastBackup: URL?
    @Published var lastIdentifier: UUID?

    func pickImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK else { return }
        imageURL = panel.url
    }

    func importImage() {
        guard let url = imageURL else { return }
        work("Adding full-image sticker…") {
            let representations = try self.store.prepare(url)
            let backup = try self.store.makeBackup()
            let id = try self.store.add(representations)
            do { try self.store.requestSync() }
            catch {
                return StickerImportResult(identifier: id, backup: backup,
                                           syncError: error.localizedDescription)
            }
            return StickerImportResult(identifier: id, backup: backup)
        } completion: { result in
            self.lastBackup = result.backup
            self.lastIdentifier = result.identifier
            self.imageURL = nil
            self.alert = "Added to this Mac's Personal Stickers library. Sticker UUID: \(result.identifier.uuidString). \(result.syncError ?? "Reopen Messages to request iCloud sync.") Delivery to another device is not verified."
        }
    }

    func loadLibrary() {
        tab = .library
        work("Reading Personal Stickers…", body: { try self.store.library() },
             completion: { self.records = $0 })
    }

    func remove(_ record: StickerRecord) {
        work("Removing sticker…") {
            _ = try self.store.remove(record.id, apply: false)
            let backup = try self.store.makeBackup()
            _ = try self.store.remove(record.id, apply: true)
            try self.store.requestSync()
            return backup
        } completion: { backup in
            self.lastBackup = backup
            self.records.removeAll { $0.id == record.id }
            self.alert = "Removed from this Mac's Personal Stickers library. A backup was kept. Reopen Messages to request iCloud sync."
        }
    }

    private func work<T>(_ label: String, body: @escaping () throws -> T, completion: @escaping (T) -> Void) {
        busy = true
        Task.detached {
            do {
                let result = try body()
                await MainActor.run { self.busy = false; completion(result) }
            } catch {
                await MainActor.run { self.busy = false; self.alert = error.localizedDescription }
            }
        }
    }
}

private struct ContentView: View {
    @StateObject private var model = AppModel()
    @State private var targeted = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Group {
                switch model.tab {
                case .create: create
                case .library: library
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.busy {
                Divider()
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Working on your sticker library…")
                    Spacer()
                }
                .padding(14)
                .background(.bar)
            }
        }
        .frame(width: 940, height: 720)
        .alert("Sticker Import", isPresented: Binding(
            get: { model.alert != nil }, set: { if !$0 { model.alert = nil } }
        )) {
            Button("OK") { model.alert = nil }
            if model.lastBackup != nil {
                Button("Show Backup in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([model.lastBackup!])
                }
            }
        } message: { Text(model.alert ?? "") }
        .alert("Remove this sticker?", isPresented: Binding(
            get: { model.removal != nil }, set: { if !$0 { model.removal = nil } }
        )) {
            Button("Cancel", role: .cancel) { model.removal = nil }
            Button("Remove Sticker", role: .destructive) {
                if let record = model.removal { model.remove(record) }
                model.removal = nil
            }
        } message: {
            if let record = model.removal {
                Text("A backup will be created before removing \(record.id.uuidString).")
            }
        }
        .disabled(model.busy)
    }

    private var header: some View {
        HStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 13).fill(.orange.gradient)
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 28, weight: .medium)).foregroundStyle(.white)
            }
            .frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 3) {
                Text("Sticker Import").font(.title2.bold())
                Text("Your images. Your Personal Stickers.")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Picker("Section", selection: $model.tab) {
                Label("Create", systemImage: "plus").tag(Tab.create)
                Label("Library", systemImage: "square.grid.2x2").tag(Tab.library)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 230)
        }
        .padding(24)
    }

    private var create: some View {
        ScrollView {
            VStack(spacing: 16) {
                ZStack {
                    RoundedRectangle(cornerRadius: 18)
                        .fill(targeted ? Color.orange.opacity(0.09) : Color.secondary.opacity(0.045))
                    RoundedRectangle(cornerRadius: 18)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [7]))
                        .foregroundStyle(targeted ? .orange : .secondary.opacity(0.35))
                    if let url = model.imageURL, let image = NSImage(contentsOf: url) {
                        VStack(spacing: 14) {
                            Image(nsImage: image).resizable().scaledToFit()
                                .frame(maxWidth: 300, maxHeight: 200)
                                .shadow(radius: 6)
                            Text(url.lastPathComponent).font(.headline)
                            HStack {
                                Button("Choose Another") { model.pickImage() }
                                Button(role: .destructive) { model.imageURL = nil } label: {
                                    Image(systemName: "xmark.circle")
                                }.buttonStyle(.borderless).help("Clear selection")
                            }
                        }.padding(22)
                    } else {
                        VStack(spacing: 13) {
                            Image(systemName: "photo.badge.plus")
                                .font(.system(size: 38, weight: .light)).foregroundStyle(.orange)
                            Text("Drop an image here").font(.title3.bold())
                            Text("Keep the whole image. No subject selection.")
                                .foregroundStyle(.secondary)
                            Button("Choose Image…") { model.pickImage() }
                                .buttonStyle(.borderedProminent).tint(.orange)
                        }.padding(34)
                    }
                }
                .frame(height: 205)
                .contentShape(Rectangle())
                .onTapGesture { if model.imageURL == nil { model.pickImage() } }
                .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
                    guard let provider = providers.first else { return false }
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in
                        guard let url else { return }
                        DispatchQueue.main.async { model.imageURL = url }
                    }
                    return true
                }

                Label("Your image stays intact", systemImage: "checkmark.circle")
                    .font(.headline).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("Sticker Import creates the same HEIC still and keyboard thumbnail used by Personal Stickers. It never crops your subject out, adds an outline, or replaces the image with a sticker pack.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Before importing", systemImage: "externaldrive.badge.checkmark")
                            .font(.headline)
                        Text("Close Messages. Importing creates a timestamped backup, then asks stickersd to perform its normal iCloud sync. This uses a private Apple store and is not an Apple-supported API. Delivery to other devices has not been verified.")
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(4)
                }

                HStack {
                    if model.lastBackup != nil {
                        Button("Show Last Backup") {
                            NSWorkspace.shared.activateFileViewerSelecting([model.lastBackup!])
                        }.buttonStyle(.link)
                    }
                    Spacer()
                    Button {
                        model.importImage()
                    } label: {
                        Label("Add to Personal Stickers", systemImage: "plus.circle.fill")
                    }
                    .buttonStyle(.borderedProminent).tint(.orange)
                    .disabled(model.imageURL == nil)
                    .keyboardShortcut(.return)
                }
            }
            .padding(20)
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
    }

    private var library: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Personal Stickers").font(.title2.bold())
                    Text("\(model.records.count) stickers on this Mac")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { model.loadLibrary() } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }.padding(24)
            if model.records.isEmpty {
                ContentUnavailableView("No stickers loaded", systemImage: "photo.on.rectangle",
                                       description: Text("Choose Refresh to read the Personal Stickers library."))
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 18)], spacing: 18) {
                        ForEach(model.records) { record in
                            VStack(spacing: 9) {
                                if let image = record.image {
                                    Image(nsImage: image).resizable().scaledToFit()
                                        .frame(width: 120, height: 110)
                                } else {
                                    Image(systemName: "photo").font(.largeTitle).frame(height: 110)
                                }
                                Text(record.id.uuidString.prefix(8)).font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Button(role: .destructive) { model.removal = record } label: {
                                    Label("Remove", systemImage: "trash").font(.caption)
                                }.buttonStyle(.borderless)
                            }
                            .padding(14)
                            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
                        }
                    }.padding(.horizontal, 24).padding(.bottom, 24)
                }
            }
        }
    }
}
