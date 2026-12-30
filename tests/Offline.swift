import Foundation

// This executable links no Photos code. Every test asset is just a newly copied file.
private final class DiskLibrary: Library {
    let mode = "offline"
    let root: URL
    let fault: String

    init(root: URL, fault: String) throws {
        self.root = root
        self.fault = fault
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func existingAlbum(_ node: Node) throws -> String? {
        let entries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let found = try entries.filter {
            guard $0.pathExtension == "album" else { return false }
            return try $0.load(String.self) == node.title
        }
        guard found.count <= 1 else { throw Failure.album_conflict }
        return found.first?.deletingPathExtension().lastPathComponent
    }

    func existingPhotos(in id: String, names: Set<String>) throws -> [String: [String]] {
        var result: [String: [String]] = [:]
        for path in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            where path.pathExtension == "asset" {
            let base = path.deletingPathExtension()
            if let data = try base.appendingPathExtension("json").load([String].self),
               data.first == id, let name = data.last, names.contains(name) {
                result[name, default: []].append(base.lastPathComponent)
            }
        }
        return result
    }

    func createAlbum(_ node: Node, record: @escaping (String) -> Void) throws {
        let id = UUID().uuidString
        record(id)
        try root.appendingPathComponent(id + ".album").save(node.title)
    }

    func checkAlbum(_ node: Node, id: String) throws {
        let title = try root.appendingPathComponent(id + ".album").load(String.self)
        guard title == node.title else { throw Failure.history_changed }
    }

    func createAsset(_ item: Item, file: URL, album: String, record: @escaping (String) -> Void) throws {
        if fault == "name-conflict" && item.name == "海边.jpg" { throw Failure.name_conflict }
        let id = UUID().uuidString
        if fault != "unknown_id" { record(id) }
        try FileManager.default.copyItem(at: file, to: root.appendingPathComponent(id + ".asset"))
        try root.appendingPathComponent(id + ".json").save([album, item.name])
        if fault == "interrupt" || fault == "unknown_id" { _exit(86) }
    }

    func readback(_ item: Item, asset: String, album: String) async throws -> Readback {
        let value = try root.appendingPathComponent(asset + ".json").load([String].self)
        let actual = try Digest.file(root.appendingPathComponent(asset + ".asset"))
        let digest = fault == "readback" && item.name == "海边.jpg" ?
            Digest(sha256: String(repeating: "0", count: 64), size: actual.size) : actual
        let member = value?.first == album && !(fault == "membership" && item.name == "海边.jpg")
        return Readback(digest: digest, member: member, originalName: item.name == value?.last)
    }
}

@main
struct Offline {
    static func main() async {
        do {
            let args = CommandLine.arguments
            let base = URL(fileURLWithPath: args[1])
            let stub = try DiskLibrary(root: base.appendingPathComponent("files"), fault: args[3])
            let transfer: Transfer
            if args.count == 5, let port = UInt16(args[4]) {
                let key = try Data(contentsOf: URL(fileURLWithPath: args[2]))
                if args[3].hasSuffix("enroll") {
                    let window = PairingWindow.shared
                    window.issue("K7M2Q8", now: Date().addingTimeInterval(-181))
                    precondition((try? window.request()) == nil)
                    window.issue("K7M2Q8")
                    for _ in 0..<5 {
                        let (_, generation) = try window.request()
                        try? window.finish(generation, success: false)
                    }
                    precondition(window.code == nil)
                    window.issue("K7M2Q8")
                    let radio = args[3] != "enroll"
                    let monitor = Task { @MainActor in
                        while !Task.isCancelled {
                            if let value = window.comparison {
                                try value.write(to: base.appendingPathComponent("comparison"), atomically: true, encoding: .utf8)
                                window.approve(args[3] == "wireless-enroll")
                                return
                            }
                            try await Task.sleep(for: .milliseconds(20))
                        }
                    }
                    defer { monitor.cancel() }
                    do { _ = try await USBChannel.accept(secret: key, port: port, link: radio ? .wifi : .usb) }
                    catch EnrollmentResult.paired {
                        precondition(window.code == nil)
                        return
                    }
                    throw Failure.unresolved
                }
                transfer = try await USBChannel.accept(secret: key, port: port)
            } else {
                guard let pair = try URL(fileURLWithPath: args[2]).load(Pairing.self) else { throw Failure.network }
                transfer = Transfer(pair: pair)
            }
            let worker = try await Importer(transfer: transfer, library: stub, base: base)
            let command = try await transfer.command()
            try await worker.run(command) { _,_ in }
        } catch {
            print("offline error", (error as? Failure)?.rawValue ?? String(describing: type(of: error)))
            exit(1)
        }
    }
}
