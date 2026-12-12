import AppKit
import CoreData
import Foundation
import ImageIO
import SQLite3
import UniformTypeIdentifiers

struct StickerError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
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
    let syncError: String?
    init(identifier: UUID, backup: URL, syncError: String? = nil) {
        self.identifier = identifier
        self.backup = backup
        self.syncError = syncError
    }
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

    func open(readOnly: Bool) throws -> NSPersistentStoreCoordinator {
        guard let model = NSManagedObjectModel(contentsOf: Self.modelURL),
              model.entitiesByName["ManagedSticker"]?.attributesByName["creationDate"]?.attributeType == .doubleAttributeType,
              model.entitiesByName["ManagedRepresentation"] != nil else {
            throw StickerError("Unsupported Stickers.momd; refusing to migrate the database.")
        }
        let store = NSPersistentStoreCoordinator(managedObjectModel: model)
        let options: [String: Any] = [NSMigratePersistentStoresAutomaticallyOption: false,
                                      NSInferMappingModelAutomaticallyOption: false,
                                      NSPersistentHistoryTrackingKey: true,
                                      NSReadOnlyPersistentStoreOption: readOnly]
        do {
            try store.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil,
                                         at: database, options: options)
        } catch {
            throw StickerError("Cannot open this sticker store safely: \(error.localizedDescription)")
        }
        return store
    }

    func backup(to destination: URL) throws {
        guard FileManager.default.fileExists(atPath: database.path) else {
            throw StickerError("Sticker database not found: \(database.path)")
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
            request.propertiesToFetch = ["identifier", "creationDate", "byteCount", "representations"]
            request.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            return try context.fetch(request).compactMap { sticker in
                guard let id = sticker.value(forKey: "identifier") as? UUID,
                      let representations = sticker.value(forKey: "representations") as? Set<NSManagedObject>,
                      let still = representations.first(where: {
                          $0.value(forKey: "role") as? String == "com.apple.stickers.role.still"
                      }),
                      let data = still.value(forKey: "data") as? Data else { return nil }
                return StickerRecord(id: id,
                                     created: sticker.value(forKey: "creationDate") as? Double ?? 0,
                                     image: NSImage(data: data),
                                     byteCount: sticker.value(forKey: "byteCount") as? Int ?? 0)
            }
        }
    }

    func requestSync() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["kickstart", "-k", "gui/\(getuid())/com.apple.stickersd"]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw StickerError("Saved locally, but stickersd restart failed. Reopen Messages to request sync.")
        }
    }
}
