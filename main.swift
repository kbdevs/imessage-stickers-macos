// Executable entry point used only for isolated tests and the command-line fallback.
import Foundation
func runCLI() throws {
    let args = Array(CommandLine.arguments.dropFirst())
    let apply = args.contains("--apply")
    let allowed: Set<String> = ["--apply", "--test", "--test-remove", "--remove"]
    guard let command = args.first(where: { !$0.hasPrefix("--") }) else {
        throw StickerError("Usage: sticker-import IMAGE [--apply] | --remove UUID [--apply]")
    }
    guard allowed.contains(command) || !command.hasPrefix("--") else {
        throw StickerError("Unknown option: \(command)")
    }
    var store = StickerStore.live()
    var testing = false
    var testBackup: URL?
    if args.first == "--test" || args.first == "--test-remove" {
        guard args.count == 4 else { throw StickerError("Test usage: --test IMAGE COPIED_DB BACKUP_DB") }
        let copiedDatabase = URL(fileURLWithPath: args[2]).resolvingSymlinksInPath()
        guard copiedDatabase != store.database.resolvingSymlinksInPath() else {
            throw StickerError("--test requires a copied database, never the live store.")
        }
        store = StickerStore(database: copiedDatabase,
                             backupDirectory: URL(fileURLWithPath: args[3]).deletingLastPathComponent())
        testBackup = URL(fileURLWithPath: args[3])
        testing = true
    }
    guard !testing || !apply else { throw StickerError("Test mode is already an isolated write; omit --apply.") }
    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    let backupURL = testBackup ?? store.backupDirectory.appendingPathComponent("\(stamp)-\(UUID().uuidString).stickerdb")
    let shouldApply = apply || testing
    var syncSession: SyncSession?
    if apply && !testing {
        syncSession = store.prepareForLiveWrite()
    }
    if args.first == "--test-remove" || (args.first == "--remove" && !testing) {
        let uuidIndex = testing ? 1 : 2
        guard args.count > uuidIndex, let identifier = UUID(uuidString: args[uuidIndex]) else {
            throw StickerError("A valid personal-sticker UUID is required.")
        }
        _ = try store.remove(identifier, apply: false)
        guard shouldApply else {
            print("Dry run: personal sticker \(identifier.uuidString). Add --apply to remove it.")
            return
        }
        try store.backup(to: backupURL)
        let count = try store.remove(identifier, apply: true)
        print("Backup: \(backupURL.path)")
        print("Removed personal sticker \(identifier.uuidString) and \(count) representations.")
    } else {
        guard let imageArg = args.first(where: { !$0.hasPrefix("--") }) else {
            throw StickerError("Usage: sticker-import IMAGE [--apply] | --remove UUID [--apply]")
        }
        let representations = try store.prepare(URL(fileURLWithPath: imageArg))
        for item in representations {
            print("\(item.role): \(item.width)x\(item.height), \(item.data.count) bytes, \(item.uti)")
        }
        guard shouldApply else {
            print("Dry run only. Add --apply to back up and write the personal sticker library.")
            return
        }
        try store.backup(to: backupURL)
        let (identifier, _) = try store.add(representations)
        if testing {
            let records = try store.library()
            guard records.contains(where: { $0.id == identifier && $0.image != nil }) else {
                throw StickerError("Inserted sticker \(identifier.uuidString) missing from library() readback.")
            }
        }
        print("Backup: \(backupURL.path)")
        print("Sticker UUID: \(identifier.uuidString)")
    }
    if testing { return }
    guard apply else { return }
    print("Restarting stickersd and Messages to request Apple's CloudKit sync…")
    _ = try store.requestSync(relaunchMessages: syncSession?.messagesWasRunning ?? false)
    print("Local write complete. stickersd restarted to trigger normal iCloud export.")
    print("Keep the printed backup and UUID; remove with: sticker-import --remove UUID --apply")
}

do { try runCLI() } catch {
    FileHandle.standardError.write(Data("sticker-import: \(error.localizedDescription)\n".utf8))
    exit(1)
}
