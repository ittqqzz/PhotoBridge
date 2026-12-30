import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

enum Failure: String, Error {
    case photo_rejected, unsupported_format, name_conflict, album_conflict, history_changed, network, source_changed, stage_mismatch, bad_image, no_space, library_error
    case readback_mismatch, membership, filename, unresolved, storage
}

struct Digest: Codable, Equatable {
    let sha256: String
    let size: Int64

    static func file(_ url: URL) throws -> Digest {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let hash = DigestStream()
        while let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty {
            hash.append(chunk)
        }
        return hash.finish()
    }
}

// One instance per resource. PhotoKit delivers its chunks on a serial queue.
final class DigestStream {
    private var hash = SHA256()
    private var length: Int64 = 0

    func append(_ data: Data) {
        hash.update(data: data)
        length += Int64(data.count)
    }

    func finish() -> Digest {
        Digest(sha256: hash.finalize().map { String(format: "%02x", $0) }.joined(), size: length)
    }
}

enum ImageFormats {
    // ImageIO advertises installed codecs, including camera-specific RAW
    // types. The Photos transaction and exact readback remain authoritative.
    static let supported = Set((CGImageSourceCopyTypeIdentifiers() as? [String] ?? [])
        .filter { !$0.isEmpty && $0 != "com.adobe.pdf" })
    static let advertised = supported.sorted()
    static func source(_ url: URL) throws -> CGImageSource {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let image = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(image) as String? else { throw Failure.bad_image }
        guard supported.contains(type) else { throw Failure.unsupported_format }
        return image
    }
}

struct Metadata: Codable {
    let date: Bool
    let gps: Bool
    let orientation: Bool

    static func inspect(_ url: URL) throws -> Metadata {
        let image = try ImageFormats.source(url)
        guard CGImageSourceGetCount(image) > 0,
              let info = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              CGImageSourceGetStatus(image) == .statusComplete else { throw Failure.bad_image }
        let exif = info[kCGImagePropertyExifDictionary] as? [CFString: Any]
        return Metadata(date: exif?[kCGImagePropertyExifDateTimeOriginal] != nil,
                        gps: info[kCGImagePropertyGPSDictionary] != nil,
                        orientation: info[kCGImagePropertyOrientation] != nil)
    }
}

struct Node: Decodable, Equatable {
    let id: String
    let title: String
}
struct Item: Decodable {
    var stagingName: String {
        let ext = (name as NSString).pathExtension.lowercased()
        // Keep the legacy staging names so an old verified download can
        // be retried without sending it twice. Never derive paths from raw input.
        return id + "." + (["jpg","jpeg","png"].contains(ext) ? ext : "image")
    }
    let id: String
    let name: String
    let route: [Node]
    let source: Digest?
    let issue: String?
}
struct Manifest: Decodable {
    let version: Int
    let album: Node
    let mode: String
    let job: String
    let items: [Item]
}
struct Receipt: Codable {
    var status: String
    var reason: String?
    var attempt: Int
    var stage: Digest?
    var library: Digest?
    var album: String?
    var collectionIDs: [String]?
    var member = false
    var originalName = false
    var asset: String?
    var metadata: Metadata?
    var reused: Bool?
}
struct Command: Decodable {
    let only: Set<String>?
    func includes(_ id: String) -> Bool { action != "retry-selected" || only?.contains(id) == true }
    let id: String
    let action: String
}
struct Pairing: Decodable {
    let port: UInt16
    let job: String
    let token: String
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class Transfer {
    private let pair: Pairing
    private let session: URLSession?
    private let usb: USBChannel?
    var link: LinkKind? { usb?.link }
    var meter: PayloadMeter? { usb?.meter }
    var ended: Bool { usb?.ended == true }

    init(usb: USBChannel, job: String) {
        self.usb = usb
        self.pair = Pairing(port: 0, job: job, token: "")
        self.session = nil
    }

    init(pair: Pairing) {
        self.pair = pair
        self.usb = nil
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        config.urlCache = nil
        config.httpShouldSetCookies = false
        session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }

    deinit { session?.invalidateAndCancel() }

    private func request(_ path: String, post: Bool = false) -> URLRequest {
        let base = URL(string: "http://127.0.0.1:\(pair.port)/v1/")!
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = post ? "POST" : "GET"
        req.setValue("Bearer " + pair.token, forHTTPHeaderField: "Authorization")
        return req
    }

    private func send(_ req: URLRequest) async throws -> Data {
        if let usb { return try await usb.exchange(req) }
        guard let session else { throw Failure.network }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw Failure.network }
        if http.statusCode == 409 { throw Failure.unresolved }
        guard (200..<300).contains(http.statusCode) else { throw Failure.network }
        return data
    }

    func manifest(mode: String) async throws -> Manifest {
        let data = try await send(request("manifest"))
        let value = try JSONDecoder().decode(Manifest.self, from: data)
        func safe(_ key: String) -> Bool {
            key.utf8.count == 48 && key.allSatisfy { $0.isASCII && $0.isHexDigit }
        }
        guard value.version == 2, value.mode == mode, value.job == pair.job, safe(value.job),
              safe(value.album.id), !value.album.title.isEmpty, !value.album.title.contains("/"),
              Set(value.items.map(\.id)).count == value.items.count,
              value.items.allSatisfy({ item in
                  safe(item.id) && item.route == [value.album]
                    && !item.name.contains("/") && !item.name.isEmpty
                    && item.source != nil && item.issue == nil
                    && item.name != "." && item.name != ".." && !item.name.contains("\0")
              }) else { throw Failure.unresolved }
        return value
    }

    func bind(_ receiver: String) async throws {
        var req = request("bind", post: true)
        req.setValue(receiver, forHTTPHeaderField: "X-Receiver")
        _ = try await send(req)
    }

    func command() async throws -> Command {
        let data = try await send(request("command"))
        return try JSONDecoder().decode(Command.self, from: data)
    }

    func resolveCollision(_ item: Item) async throws -> String {
        guard let source = item.source else { throw Failure.unresolved }
        var req = request("name-conflict/" + item.id, post: true)
        req.setValue("\"" + source.sha256 + "\"", forHTTPHeaderField: "If-Match")
        let name = try JSONDecoder().decode(String.self, from: try await send(req))
        guard !name.isEmpty, !name.contains("/"),
              (name as NSString).pathExtension == (item.name as NSString).pathExtension
        else { throw Failure.unresolved }
        return name
    }

    func rejectPermission() async {
        guard usb != nil else { return }
        _ = try? await send(request("permission-blocked", post: true))
    }

    func rejectStorage() async {
        guard usb != nil else { return }
        _ = try? await send(request("storage-blocked", post: true))
    }

    func rejectAlbum(changed: Bool = false) async {
        guard usb != nil else { return }
        var req = request("album-conflict", post: true)
        if changed { req.setValue("history_changed", forHTTPHeaderField: "X-Command") }
        _ = try? await send(req)
    }

    func complete(_ command: Command) async throws {
        var req = request("complete", post: true)
        req.setValue(command.id, forHTTPHeaderField: "X-Command")
        _ = try await send(req)
    }

    func download(_ item: Item, to target: URL) async throws {
        guard let source = item.source else { throw Failure.unresolved }
        var req = request("files/" + item.id)
        let etag = "\"" + source.sha256 + "\""
        req.setValue(etag, forHTTPHeaderField: "If-Match")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let usb {
            _ = try await usb.exchange(req, file: target, size: source.size)
            return
        }
        guard let session else { throw Failure.network }
        let (file, response) = try await session.download(for: req)
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse else { throw Failure.network }
        if [409, 412].contains(http.statusCode) { throw Failure.source_changed }
        guard http.statusCode == 200, http.value(forHTTPHeaderField: "ETag") == etag
        else { throw Failure.network }
        try FileManager.default.moveItem(at: file, to: target)
    }

    func post(_ receipt: Receipt, id: String) async throws {
        var req = request("receipts/" + id, post: true)
        req.httpBody = try JSONEncoder().encode(receipt)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        _ = try await send(req)
    }
}
