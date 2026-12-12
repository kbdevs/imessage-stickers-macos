import AppKit
import CoreData
import Darwin
import Foundation
import ImageIO
import SQLite3
import UniformTypeIdentifiers
import XPC

struct StickerError: LocalizedError {
    let message: String
    let needsFullDiskAccess: Bool
    init(_ message: String, needsFullDiskAccess: Bool = false) {
        self.message = message
        self.needsFullDiskAccess = needsFullDiskAccess
    }
    var errorDescription: String? { message }

    static let fullDiskAccessRequired = StickerError(
        "Full Disk Access is required to access your Personal Stickers library. Grant Full Disk Access in System Settings → Privacy & Security → Full Disk Access, then try again.",
        needsFullDiskAccess: true
    )
}

enum StickerAccessStatus: Equatable {
    case granted
    case needsFullDiskAccess
    case databaseMissing
}

struct Representation {
    let data: Data
    let width: Int
    let height: Int
    let index: Int
    let preferred: Bool
    let role: String
    let uti: String
}

struct StickerRecord: Identifiable {
    let id: UUID
    let created: Double
    let image: NSImage?
    let byteCount: Int
}

struct StickerImportResult {
    let identifier: UUID
    let backup: URL
    let record: StickerRecord?
    let restartedMessages: Bool
    let syncError: String?
    init(identifier: UUID, backup: URL, record: StickerRecord? = nil,
         restartedMessages: Bool = false, syncError: String? = nil) {
        self.identifier = identifier
        self.backup = backup
        self.record = record
        self.restartedMessages = restartedMessages
        self.syncError = syncError
    }
}

struct SyncSession {
    let messagesWasRunning: Bool
}

struct SyncOutcome {
    let restartedMessages: Bool
    let wokeStickersd: Bool
}

struct StickerStore {
    let database: URL
    let backupDirectory: URL
    static let modelURL = URL(fileURLWithPath: "/System/Library/PrivateFrameworks/Stickers.framework/Versions/A/Resources/Stickers.momd")

    static func live(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> StickerStore {
        StickerStore(
            database: home.appendingPathComponent("Library/Group Containers/com.apple.stickersd.group/Stickers/stickers.stickerdb"),
            backupDirectory: home.appendingPathComponent("Library/Application Support/StickerImport/Backups")
        )
    }

    func prepare(_ imageURL: URL) throws -> [Representation] {
        guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil) else {
            throw StickerError("Not a readable image: \(imageURL.path)")
        }
        return try encodeRepresentations(from: source)
    }

    func prepare(imageData: Data) throws -> [Representation] {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else {
            throw StickerError("Clipboard data is not a readable image.")
        }
        return try encodeRepresentations(from: source)
    }

    static func imagePixelSize(at url: URL) -> CGSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return imagePixelSize(source: source)
    }

    static func imagePixelSize(data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return imagePixelSize(source: source)
    }

    private static func imagePixelSize(source: CGImageSource) -> CGSize? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? CGFloat,
              let h = props[kCGImagePropertyPixelHeight] as? CGFloat else { return nil }
        let orientation = props[kCGImagePropertyOrientation] as? UInt32 ?? 1
        if orientation >= 5 && orientation <= 8 {
            return CGSize(width: h, height: w)
        }
        return CGSize(width: w, height: h)
    }

    private func encodeRepresentations(from source: CGImageSource) throws -> [Representation] {
        return try [(900, 0, true, "com.apple.stickers.role.still", UTType.heic),
                    (100, 1, false, "com.apple.stickers.role.keyboard", UTType.png)].map {
            limit, index, preferred, role, type in
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                           kCGImageSourceCreateThumbnailWithTransform: true,
                           kCGImageSourceThumbnailMaxPixelSize: limit] as CFDictionary
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
                throw StickerError("Could not decode the image's first frame.")
            }
            guard let output = CFDataCreateMutable(nil, 0),
                  let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil)
            else { throw StickerError("Could not create \(type.identifier) encoder.") }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else {
                throw StickerError("Could not encode \(type.identifier).")
            }
            return Representation(data: output as Data, width: image.width, height: image.height,
                                  index: index, preferred: preferred, role: role, uti: type.identifier)
        }
    }

    func checkAccess() -> StickerAccessStatus {
        let fd = Darwin.open(database.path, O_RDONLY)
        if fd >= 0 {
            Darwin.close(fd)
            return .granted
        }
        let dbError = errno
        if dbError == EPERM || dbError == EACCES {
            return .needsFullDiskAccess
        }
        if dbError == ENOENT {
            let stickersDir = database.deletingLastPathComponent()
            let containerDir = stickersDir.deletingLastPathComponent()
            for dir in [stickersDir, containerDir] {
                let dirFD = Darwin.open(dir.path, O_RDONLY)
                if dirFD >= 0 {
                    Darwin.close(dirFD)
                } else if errno == EPERM || errno == EACCES {
                    return .needsFullDiskAccess
                }
            }
            return .databaseMissing
        }
        return .needsFullDiskAccess
    }

    private func needsWALQueryOnlyFallback() -> Bool {
        let shmPath = database.path + "-shm"
        guard !FileManager.default.fileExists(atPath: shmPath) else { return false }
        let fd = Darwin.open(database.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var header = [UInt8](repeating: 0, count: 20)
        let count = Darwin.read(fd, &header, header.count)
        return count == 20 && header[18] == 2 && header[19] == 2
    }

    private static func isReadOnlyWALOpenError(_ error: NSError) -> Bool {
        if let code = error.userInfo[NSSQLiteErrorDomain] as? Int, code == Int(SQLITE_CANTOPEN) {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isReadOnlyWALOpenError(underlying)
        }
        return false
    }

    func open(readOnly: Bool) throws -> NSPersistentStoreCoordinator {
        switch checkAccess() {
        case .granted: break
        case .needsFullDiskAccess: throw StickerError.fullDiskAccessRequired
        case .databaseMissing: throw StickerError("Sticker database not found: \(database.path)")
        }
        guard let model = NSManagedObjectModel(contentsOf: Self.modelURL),
              model.entitiesByName["ManagedSticker"]?.attributesByName["creationDate"]?.attributeType == .doubleAttributeType,
              model.entitiesByName["ManagedRepresentation"] != nil else {
            throw StickerError("Unsupported Stickers.momd; refusing to migrate the database.")
        }
        let useQueryOnly = readOnly && needsWALQueryOnlyFallback()
        var options: [String: Any] = [NSMigratePersistentStoresAutomaticallyOption: false,
                                      NSInferMappingModelAutomaticallyOption: false,
                                      NSPersistentHistoryTrackingKey: true,
                                      NSReadOnlyPersistentStoreOption: readOnly && !useQueryOnly]
        if useQueryOnly {
            options[NSSQLitePragmasOption] = ["query_only": "1"]
        }
        let store = NSPersistentStoreCoordinator(managedObjectModel: model)
        do {
            try store.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil,
                                         at: database, options: options)
            return store
        } catch let error as NSError where readOnly && !useQueryOnly && Self.isReadOnlyWALOpenError(error) {
            var fallbackOptions = options
            fallbackOptions[NSReadOnlyPersistentStoreOption] = false
            fallbackOptions[NSSQLitePragmasOption] = ["query_only": "1"]
            let fallbackStore = NSPersistentStoreCoordinator(managedObjectModel: model)
            do {
                try fallbackStore.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil,
                                                     at: database, options: fallbackOptions)
                return fallbackStore
            } catch {
                throw StickerError("Cannot open this sticker store safely: \(error.localizedDescription)")
            }
        } catch {
            throw StickerError("Cannot open this sticker store safely: \(error.localizedDescription)")
        }
    }

    func backup(to destination: URL) throws {
        switch checkAccess() {
        case .granted: break
        case .needsFullDiskAccess: throw StickerError.fullDiskAccessRequired
        case .databaseMissing: throw StickerError("Sticker database not found: \(database.path)")
        }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw StickerError("Refusing to overwrite backup: \(destination.path)")
        }
        var db: OpaquePointer?
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            throw StickerError("Cannot open the database for a consistent backup.")
        }
        defer { sqlite3_close(db) }
        let escaped = destination.path.replacingOccurrences(of: "'", with: "''")
        guard sqlite3_exec(db, "VACUUM INTO '\(escaped)'", nil, nil, nil) == SQLITE_OK else {
            throw StickerError("Backup failed: \(String(cString: sqlite3_errmsg(db)))")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    func makeBackup() throws -> URL {
        try FileManager.default.createDirectory(at: backupDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let name = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let destination = backupDirectory.appendingPathComponent("\(name)-\(UUID().uuidString).stickerdb")
        try backup(to: destination)
        return destination
    }

    func add(_ representations: [Representation]) throws -> UUID {
        let store = try open(readOnly: false)
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = store
        context.transactionAuthor = "sticker-import"
        let identifier = UUID()
        try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "ManagedSticker")
            request.predicate = NSPredicate(format: "type == 1")
            request.fetchLimit = 1
            request.propertiesToFetch = ["libraryIndex"]
            request.sortDescriptors = [NSSortDescriptor(key: "libraryIndex", ascending: false)]
            let lastIndex = try context.fetch(request).first?.value(forKey: "libraryIndex") as? Double ?? 0
            let sticker = NSManagedObject(entity: store.managedObjectModel.entitiesByName["ManagedSticker"]!, insertInto: context)
            sticker.setValue(identifier, forKey: "identifier")
            sticker.setValue("sticker:///user/identifier/\(identifier.uuidString)", forKey: "externalURI")
            sticker.setValue(1, forKey: "type")       // personal library, not Recents
            sticker.setValue(0, forKey: "effect")     // full image, no outline
            sticker.setValue(1, forKey: "version")
            sticker.setValue("", forKey: "name")
            sticker.setValue(Date().timeIntervalSinceReferenceDate, forKey: "creationDate")
            sticker.setValue(lastIndex + 1024, forKey: "libraryIndex")
            sticker.setValue(representations.reduce(0) { $0 + $1.data.count }, forKey: "byteCount")
            for item in representations {
                let rep = NSManagedObject(entity: store.managedObjectModel.entitiesByName["ManagedRepresentation"]!, insertInto: context)
                rep.setValue(UUID(), forKey: "identifier")
                rep.setValue(item.data, forKey: "data")
                rep.setValue(item.index, forKey: "index")
                rep.setValue(item.preferred, forKey: "isPreferred")
                rep.setValue(1, forKey: "version")
                rep.setValue(item.role, forKey: "role")
                rep.setValue(item.uti, forKey: "uti")
                rep.setValue(item.data.count, forKey: "byteCount")
                rep.setValue(item.width, forKey: "size_w")
                rep.setValue(item.height, forKey: "size_h")
                rep.setValue(sticker, forKey: "sticker")
            }
            try context.save()
        }
        return identifier
    }

    func remove(_ identifier: UUID, apply: Bool) throws -> Int {
        let store = try open(readOnly: !apply)
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = store
        context.transactionAuthor = "sticker-import"
        return try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "ManagedSticker")
            request.predicate = NSPredicate(format: "type == 1 AND identifier == %@", identifier as CVarArg)
            request.returnsObjectsAsFaults = false
            guard let sticker = try context.fetch(request).first else {
                throw StickerError("No personal sticker with UUID \(identifier.uuidString).")
            }
            let count = (sticker.value(forKey: "representations") as? Set<NSManagedObject>)?.count ?? 0
            if apply {
                context.delete(sticker) // The model cascades to representations and records history.
                try context.save()
            }
            return count
        }
    }

    func library() throws -> [StickerRecord] {
        let store = try open(readOnly: true)
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = store
        return try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "ManagedSticker")
            request.predicate = NSPredicate(format: "type == 1")
            request.returnsObjectsAsFaults = false
            request.relationshipKeyPathsForPrefetching = ["representations"]
            request.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            return try context.fetch(request).compactMap { sticker in
                guard let id = sticker.value(forKey: "identifier") as? UUID,
                      let representations = sticker.value(forKey: "representations") as? Set<NSManagedObject>,
                      let still = representations.first(where: {
                          $0.value(forKey: "role") as? String == "com.apple.stickers.role.still"
                      }) ?? representations.first(where: { $0.value(forKey: "data") is Data }),
                      let data = still.value(forKey: "data") as? Data else { return nil }
                return StickerRecord(id: id,
                                     created: sticker.value(forKey: "creationDate") as? Double ?? 0,
                                     image: NSImage(data: data),
                                     byteCount: sticker.value(forKey: "byteCount") as? Int ?? 0)
            }
        }
    }

    func prepareForLiveWrite() -> SyncSession {
        let messagesBundleID = "com.apple.MobileSMS"
        let runningMessages = NSRunningApplication.runningApplications(withBundleIdentifier: messagesBundleID)
        let messagesWasRunning = !runningMessages.isEmpty

        if messagesWasRunning {
            for app in runningMessages {
                app.terminate()
            }
            let deadline = Date().addingTimeInterval(2.5)
            while Date() < deadline && runningMessages.contains(where: { !$0.isTerminated }) {
                Thread.sleep(forTimeInterval: 0.05)
            }
            for app in runningMessages where !app.isTerminated {
                app.forceTerminate()
            }
            let forceDeadline = Date().addingTimeInterval(1.0)
            while Date() < forceDeadline && runningMessages.contains(where: { !$0.isTerminated }) {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }

        Self.terminateProcess(named: "StickersUltraExtension", waitUpTo: 1.0)
        Self.terminateProcess(named: "stickersd", waitUpTo: 2.0)

        return SyncSession(messagesWasRunning: messagesWasRunning)
    }

    @discardableResult
    func requestSync(relaunchMessages: Bool = false) throws -> SyncOutcome {
        Self.terminateProcess(named: "StickersUltraExtension", waitUpTo: 1.0)
        Self.terminateProcess(named: "stickersd", waitUpTo: 1.5)

        // Trigger launchd to respawn com.apple.stickersd via its Mach service so
        // NSCloudKitMirroringDelegate picks up the new persistent history under SIP.
        Self.wakeStickersd()

        let woke = Self.waitForProcess(named: "stickersd", running: true, timeout: 2.5)

        var restartedMessages = false
        if relaunchMessages {
            restartedMessages = Self.launchMessagesInBackground()
        }

        guard woke || restartedMessages else {
            throw StickerError("Saved locally, but stickersd did not restart. Reopen Messages to request sync.")
        }
        return SyncOutcome(restartedMessages: restartedMessages, wokeStickersd: woke)
    }

    private static func isProcessRunning(named name: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-u", "\(getuid())", "-x", name]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    @discardableResult
    private static func waitForProcess(named name: String, running expected: Bool, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isProcessRunning(named: name) == expected {
                return true
            }
            Thread.sleep(forTimeInterval: 0.08)
        }
        return isProcessRunning(named: name) == expected
    }

    private static func terminateProcess(named name: String, waitUpTo timeout: TimeInterval) {
        guard isProcessRunning(named: name) else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        process.arguments = ["-TERM", "-u", "\(getuid())", "-x", name]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
        process.waitUntilExit()
        _ = waitForProcess(named: name, running: false, timeout: timeout)
    }

    private static func wakeStickersd() {
        let connection = xpc_connection_create_mach_service("com.apple.stickers.api", nil, 0)
        xpc_connection_set_event_handler(connection) { _ in }
        xpc_connection_resume(connection)
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_connection_send_message(connection, message)
        Thread.sleep(forTimeInterval: 0.25)
        xpc_connection_cancel(connection)
    }

    private static func launchMessagesInBackground() -> Bool {
        let messagesURL = URL(fileURLWithPath: "/System/Applications/Messages.app")
        guard FileManager.default.fileExists(atPath: messagesURL.path) else { return false }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.addsToRecentItems = false
        config.hides = false
        let semaphore = DispatchSemaphore(value: 0)
        var launched = false
        NSWorkspace.shared.openApplication(at: messagesURL, configuration: config) { app, _ in
            launched = (app != nil)
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 4.0)
        return launched
    }
}
