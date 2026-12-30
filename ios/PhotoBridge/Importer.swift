import Foundation

struct Readback {
    let digest: Digest
    let member: Bool
    let originalName: Bool
}

protocol Library {
    var mode: String { get }
    func existingAlbum(_ node: Node) throws -> String?
    func existingPhotos(in id: String, names: Set<String>) throws -> [String: [String]]
    func createAlbum(_ node: Node, record: @escaping (String) -> Void) throws
    func createAsset(_ item: Item, file: URL, album: String, record: @escaping (String) -> Void) throws
    func checkAlbum(_ node: Node, id: String) throws
    func readback(_ item: Item, asset: String, album: String) async throws -> Readback
}

extension URL {
    func load<T: Decodable>(_ type: T.Type) throws -> T? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return try JSONDecoder().decode(type, from: Data(contentsOf: self))
    }

    func save<T: Encodable>(_ value: T) throws {
        try JSONEncoder().encode(value).write(to: self, options: .atomic)
    }
}

// One journal per task and a separate reservation per PhotoKit change.
// If a crash leaves a reservation without an identifier, never create again.
private struct Reservation: Codable {
    var id: String?

    static func resolve(at url: URL, create: (@escaping (String) -> Void) throws -> Void) throws -> String {
        if let prior = try url.load(Self.self) {
            guard let id = prior.id else { throw Failure.unresolved }
            return id
        }
        try url.save(Reservation())
        try create { id in
            // Can't throw out of a PhotoKit change block. Re-read durable state after it returns.
            try? url.save(Reservation(id: id))
        }
        guard let id = try url.load(Self.self)?.id else { throw Failure.unresolved }
        return id
    }
}

private struct Journal: Codable {
    var receipt: Receipt
    var acknowledged = false
    var readyToPost = false
    var collision: Bool?
    var alternateName: String?

    var done: Bool { receipt.status == "verified" || receipt.status == "simulated" }
}

final class Importer {
    private let transfer: Transfer
    private let library: Library
    private let directory: URL
    private var events: Events { Events(directory: directory) }
    let manifest: Manifest

    init(transfer: Transfer, library: Library, base: URL) async throws {
        self.transfer = transfer
        self.library = library
        let manifest = try await transfer.manifest(mode: library.mode)
        self.manifest = manifest
        self.directory = base.appendingPathComponent(manifest.job, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let identity = directory.appendingPathComponent("receiver.json")
        if try identity.load(String.self) == nil { try identity.save(UUID().uuidString) }
        guard let receiver = try identity.load(String.self) else { throw Failure.storage }
        try await transfer.bind(receiver)
    }

    // Only one run at a time, including when an external retry arrives during the pass.
    @discardableResult
    func run(_ command: Command, progress: @MainActor (Int, Int) -> Void) async throws -> ReceiveReport {
        try Task.checkCancellation()
        let selective = command.action == "retry-selected"
        let work = manifest.items.filter { command.includes($0.id) }
        if selective && (work.isEmpty || work.count != command.only?.count) { throw Failure.unresolved }
        events.record(command.action == "resume" ? "resume" : "retry")
        // Check the remaining plan on the phone before reserving even an
        // empty album. An old receipt saves bytes only for this same job.
        if transfer.link != nil {
            var remaining: Int64 = 0, largest: Int64 = 0
            do {
                for item in work {
                    let log = directory.appendingPathComponent(item.id + ".json")
                    if let old = try log.load(Journal.self), old.done { continue }
                    guard let size = item.source?.size, size >= 0, size <= Int64.max - remaining else { throw Failure.no_space }
                    remaining += size
                    largest = max(largest, size)
                }
                let required = try DeviceStorage.required(bytes: remaining, largest: largest)
                guard DeviceStorage.check(required, free: DeviceStorage.available()) == "ok" else { throw Failure.no_space }
            } catch Failure.no_space {
                events.record("storage_blocked")
                await transfer.rejectStorage()
                throw Failure.no_space
            }
        }
        let node = manifest.album
        let path = directory.appendingPathComponent("node-" + node.id)
        let album: String
        let existingByName: [String: [String]]
        do {
            if !FileManager.default.fileExists(atPath: path.path), let found = try library.existingAlbum(node) {
                try path.save(Reservation(id: found))
                events.record("album_reused")
            }
            album = try Reservation.resolve(at: path) { record in
                try library.createAlbum(node, record: record)
            }
            try library.checkAlbum(node, id: album)
            events.record("album_checked")
            // A prior receipt proves a past import, not present membership.
            // Validate the whole selection before writing the first new image.
            let names = Set(manifest.items.map(\.name))
            existingByName = try library.existingPhotos(in: album, names: names)
            for item in manifest.items {
                try Task.checkCancellation()
                let log = directory.appendingPathComponent(item.id + ".json")
                guard let old = try log.load(Journal.self), old.acknowledged, old.done else { continue }
                guard let asset = old.receipt.asset, old.receipt.collectionIDs == [album],
                      existingByName[item.name]?.contains(asset) == true else { throw Failure.history_changed }
            }
        } catch Failure.history_changed {
            events.record("history_changed")
            await transfer.rejectAlbum(changed: true)
            throw Failure.history_changed
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            events.record("album_conflict")
            await transfer.rejectAlbum()
            throw Failure.album_conflict
        }
        var summary = ReceiveReport(id: manifest.job, title: node.title, total: manifest.items.count)
        summary.collection = album
        summary.persist(in: directory)
        // Rebuild the full historical summary without processing other
        // items. Progress and space reservations cover only this selection.
        if selective {
            for item in manifest.items where !command.includes(item.id) {
                if let old = try directory.appendingPathComponent(item.id + ".json").load(Journal.self) {
                    summary.add(old.receipt, item: item)
                }
            }
        }
        for (index, item) in work.enumerated() {
            try Task.checkCancellation()
            let receipt = try await process(item, album: album, candidates: existingByName[item.name] ?? [], retry: selective || command.action == "retry")
            summary.add(receipt, item: item)
            if index % 50 == 49 { summary.persist(in: directory) }
            await progress(index + 1, work.count)
        }
        try await transfer.complete(command)
        events.record("pass_complete")
        summary.finished = true
        summary.date = Date()
        summary.persist(in: directory)
        return summary
    }

    private func process(_ item: Item, album: String, candidates: [String], retry: Bool) async throws -> Receipt {
        guard let source = item.source else { throw Failure.unresolved }
        let log = directory.appendingPathComponent(item.id + ".json")
        let stage = directory.appendingPathComponent(item.stagingName)
        var asset = directory.appendingPathComponent("asset-" + item.id)
        var journal = try log.load(Journal.self) ??
            Journal(receipt: Receipt(status: "pending", attempt: 0))

        if journal.collision == true { asset = asset.appendingPathExtension("alternate") }
        if journal.acknowledged && journal.done {
            try? FileManager.default.removeItem(at: stage)
            return journal.receipt
        }
        if journal.acknowledged && journal.receipt.status == "failed" && !retry { return journal.receipt }

        if !journal.readyToPost || journal.acknowledged {
            journal.acknowledged = false
            journal.readyToPost = false
            journal.receipt.attempt += 1
            events.record("item_start", item: item.id, receipt: journal.receipt)
            journal.receipt.status = "pending"
            journal.receipt.reason = nil
            journal.receipt.member = false
            journal.receipt.library = nil
            journal.receipt.originalName = false
            try log.save(journal)
            do {
                let reserved = try asset.load(Reservation.self)
                if let reserved {
                    guard let id = reserved.id, journal.receipt.stage == source else { throw Failure.unresolved }
                    journal.receipt.asset = id
                } else {
                    guard journal.receipt.asset == nil else { throw Failure.unresolved }
                    try checkSpace(source.size)
                    if FileManager.default.fileExists(atPath: stage.path), try Digest.file(stage) != source {
                        try FileManager.default.removeItem(at: stage)
                    }
                    if !FileManager.default.fileExists(atPath: stage.path) {
                        try await transfer.download(item, to: stage)
                    }
                    journal.receipt.stage = try Digest.file(stage)
                    guard journal.receipt.stage == source else { throw Failure.stage_mismatch }
                    journal.receipt.metadata = try Metadata.inspect(stage)
                    try log.save(journal)
                }

                try library.checkAlbum(manifest.album, id: album)
                journal.receipt.album = manifest.album.id
                journal.receipt.collectionIDs = [album]
                // Stage first, then match an existing original by filename,
                // complete digest, size and membership. Never edit the original.
                if reserved == nil && journal.collision != true {
                    for candidate in candidates {
                        let existing = try await library.readback(item, asset: candidate, album: album)
                        if existing.member && existing.originalName && existing.digest == source {
                            journal.receipt.reused = true
                            try log.save(journal)
                            try asset.save(Reservation(id: candidate))
                            events.record("asset_reused", item: item.id)
                            break
                        }
                    }
                }
                func commit(_ target: Item, at path: URL) throws -> String {
                    try Reservation.resolve(at: path) { record in
                        try library.createAsset(target, file: stage, album: album, record: record)
                        #if DEBUG && targetEnvironment(simulator)
                        if ProcessInfo.processInfo.arguments.contains("--interrupt-after-write") {
                            try directory.appendingPathComponent("interrupt.json").save(true)
                            _exit(86)
                        }
                        #endif
                    }
                }
                var output = item
                var committed: String?
                if journal.collision != true {
                    do {
                        committed = try commit(item, at: asset)
                    } catch Failure.name_conflict where !candidates.isEmpty && reserved == nil {
                        journal.collision = true
                        try log.save(journal)
                        asset = asset.appendingPathExtension("alternate")
                        events.record("name_conflict", item: item.id)
                    }
                }
                if journal.collision == true {
                    if journal.alternateName == nil {
                        journal.alternateName = try await transfer.resolveCollision(item)
                        try log.save(journal)
                    }
                    guard let name = journal.alternateName else { throw Failure.unresolved }
                    output = Item(id: item.id, name: name, route: item.route, source: item.source, issue: nil)
                    try library.checkAlbum(manifest.album, id: album)
                    committed = try commit(output, at: asset)
                }
                guard let id = committed else { throw Failure.unresolved }
                journal.receipt.asset = id
                try log.save(journal)
                let result = try await library.readback(output, asset: id, album: album)
                journal.receipt.library = result.digest
                journal.receipt.member = result.member
                journal.receipt.originalName = result.originalName
                try library.checkAlbum(manifest.album, id: album)
                guard result.member else { throw Failure.membership }
                guard result.originalName else { throw Failure.filename }
                guard source == result.digest else { throw Failure.readback_mismatch }
                journal.receipt.status = library.mode == "offline" ? "simulated" : "verified"
            } catch {
                // Resume this item from its journal on reconnect. A broken
                // connection cannot deliver a pending receipt to the sender.
                if error is CancellationError || error is URLError || error as? Failure == .network {
                    events.record("interrupted", item: item.id)
                    throw Failure.network
                }
                if error as? Failure == .no_space && transfer.link != nil {
                    events.record("storage_blocked", item: item.id)
                    await transfer.rejectStorage()
                    throw Failure.no_space
                }
                if error as? Failure == .album_conflict {
                    await transfer.rejectAlbum()
                    throw Failure.album_conflict
                }
                let reason = (error as? Failure) ?? .storage
                // Only a definite PhotoKit rejection rolls back this placeholder.
                // An ambiguous transaction must keep its original reservation.
                if reason == .photo_rejected {
                    try FileManager.default.removeItem(at: asset)
                    journal.receipt.asset = nil
                }
                let reservation = try asset.load(Reservation.self)
                if let id = reservation?.id { journal.receipt.asset = id }
                // Once submission is possible, a retry may only look up the same object.
                let pending = reservation != nil || [.membership, .unresolved, .library_error, .network].contains(reason)
                journal.receipt.status = pending ? "pending" : "failed"
                journal.receipt.reason = reason.rawValue
            }
            journal.readyToPost = true
            try log.save(journal)
        }
        // A lost HTTP response replays only the exact same receipt.
        events.record("posting", item: item.id, receipt: journal.receipt)
        try await transfer.post(journal.receipt, id: item.id)
        events.record("acknowledged", item: item.id, receipt: journal.receipt)
        journal.acknowledged = true
        try log.save(journal)
        if journal.done { try? FileManager.default.removeItem(at: stage) }
        return journal.receipt
    }

    private func checkSpace(_ size: Int64) throws {
        let info = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = info.volumeAvailableCapacityForImportantUsage,
              size >= 0, size <= (available - 64 * 1024 * 1024) / 2 else { throw Failure.no_space }
    }
}
