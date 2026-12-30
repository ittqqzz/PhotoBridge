import CryptoKit
import Foundation
import Network

// Shared authenticated stream. USB binds loopback, Wi-Fi uses the separate
// opt-in local listener, a distinct session label and explicit user verification for pairing.
final class PayloadMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64 = 0
    func add(_ amount: Int) {
        lock.lock()
        bytes += Int64(amount)
        lock.unlock()
    }
    func snapshot() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return bytes
    }
}

final class USBChannel {
    private static let exportID = "PhotoBridge/export/1----------------------------"
    let meter = PayloadMeter()
    private var sharesCapacity = false
    private var lastCapacityCheck = -Double.infinity
    static let port: UInt16 = 29843
    private static let queue = DispatchQueue(label: "local.photobridge.usb")
    private let connection: NWConnection
    private(set) var link = LinkKind.usb
    private var authenticated = false
    private var sessionKey: SymmetricKey
    private(set) var ended = false
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    private init(connection: NWConnection, secret: Data) {
        self.connection = connection
        self.sessionKey = SymmetricKey(data: secret)
    }

    deinit { connection.cancel() }

    @MainActor
    static func receive(_ inbox: LinkInbox, secret: Data, share: Bool,
                        export: ((USBChannel) -> Void)? = nil) async throws -> Transfer {
        let (incoming, kind) = try await inbox.next()
        try Task.checkCancellation()
        incoming.start(queue: queue)
        let channel = USBChannel(connection: incoming, secret: secret)
        channel.link = kind
        channel.sharesCapacity = share
        let job: String
        do { job = try await channel.authenticate() }
        catch let e as EnrollmentResult { throw e }
        catch { throw LinkSignal.rejected }
        if job == "PhotoBridge/status/1----------------------------" {
            let request = try JSONDecoder().decode(ProbeRequest.self, from: try await channel.open())
            guard request.required >= 0 else { throw Failure.network }
            let response = ProbeResponse.make(kind, required: request.required, share: share)
            try await channel.seal(JSONEncoder().encode(response))
            throw LinkSignal.heartbeat(kind, response.capacity)
        }
        if job == exportID {
            if kind == .usb, let export { export(channel) }
            else { incoming.cancel() }
            throw LinkSignal.exportFinished
        }
        guard job.count == 48 else { throw Failure.network }
        return Transfer(usb: channel, job: job)
    }

    static func accept(secret: Data, port: UInt16 = port, link: LinkKind = .usb) async throws -> Transfer {
        guard secret.count == 16, let endpointPort = NWEndpoint.Port(rawValue: port), port != 0
        else { throw Failure.unresolved }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: endpointPort)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        let stream = AsyncThrowingStream<NWConnection, Error> { continuation in
            listener.stateUpdateHandler = { state in
                if case .failed(let error) = state { continuation.finish(throwing: error) }
            }
            listener.newConnectionHandler = { incoming in
                continuation.yield(incoming)
                continuation.finish()
            }
            continuation.onTermination = { [weak listener] _ in listener?.cancel() }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }
        for try await incoming in stream {
            try Task.checkCancellation()
            incoming.start(queue: queue)
            let channel = USBChannel(connection: incoming, secret: secret)
            channel.link = link
            let job = try await channel.authenticate()
            return Transfer(usb: channel, job: job)
        }
        throw Failure.network
    }

    private func timed<T>(timeout: Int? = nil, _ operation: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let timer = DispatchWorkItem { [connection] in connection.cancel() }
        Self.queue.asyncAfter(deadline: .now() + .seconds(timeout ?? (authenticated ? 30 : 5)), execute: timer)
        defer { timer.cancel() }
        return try await withTaskCancellationHandler(operation: operation) { [connection] in
            connection.cancel()
        }
    }

    private func write(_ data: Data) async throws {
        try await timed {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if error != nil { continuation.resume(throwing: Failure.network) }
                    else { continuation.resume() }
                })
            }
        }
    }

    private func read(_ length: Int, timeout: Int? = nil) async throws -> Data {
        var data = Data(capacity: length)
        while data.count < length {
            let remaining = min(length - data.count, 64 * 1024)
            let part: Data = try await timed(timeout: timeout) {
                try await withCheckedThrowingContinuation { continuation in
                    connection.receive(minimumIncompleteLength: remaining, maximumLength: remaining) { bytes, _, _, error in
                        if let bytes, !bytes.isEmpty, error == nil { continuation.resume(returning: bytes) }
                        else { continuation.resume(throwing: Failure.network) }
                    }
                }
            }
            data.append(part)
        }
        return data
    }

    private func authenticate() async throws -> String {
        let mac = try await read(32)
        let tag = link == .usb ? "PBPair/1" : "PBPair/2"
        if mac.starts(with: Data(tag.utf8)) {
            try await enroll(header: mac)
            throw EnrollmentResult.paired
        }
        let phone = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        try await write(phone)
        let domain = link == .usb ? "PhotoBridge/USB/1" : "PhotoBridge/WiFi/1"
        let seed = Data(domain.utf8) + mac + phone
        sessionKey = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: seed, using: sessionKey))
        try await seal(Data("PhotoBridge/1".utf8))
        let job = try await open()
        guard let value = String(data: job, encoding: .utf8), job.count == 48 else { throw Failure.network }
        authenticated = true
        return value
    }

    private func enroll(header: Data) async throws {
        let (code, id) = try await PairingWindow.shared.request()
        let permanent = sessionKey.withUnsafeBytes { Data($0) }
        do {
            let peer = try await read(32)
            let phone = Curve25519.KeyAgreement.PrivateKey()
            let pub = phone.publicKey.rawRepresentation
            let shared = try phone.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer))
            let derived = HMAC<SHA256>.authenticationCode(
                for: header + peer + pub + Data(code.utf8), using: SymmetricKey(data: shared))
            sessionKey = SymmetricKey(data: derived)
            try await write(pub)
            guard try await open() == header.prefix(8) else { throw EnrollmentResult.rejected }
            if link == .wifi {
                let check = HMAC<SHA256>.authenticationCode(for: Data("PhotoBridge/Confirm/2".utf8), using: sessionKey)
                    .prefix(3).map { String(format: "%02X", $0) }.joined()
                try await PairingWindow.shared.confirm(check, generation: id)
            }
        } catch {
            try await PairingWindow.shared.finish(id, success: false)
            throw EnrollmentResult.rejected
        }
        try await PairingWindow.shared.finish(id, success: true)
        try await seal(permanent)
    }

    private func nonce(_ prefix: String, _ sequence: UInt64) throws -> AES.GCM.Nonce {
        let bytes = withUnsafeBytes(of: sequence.bigEndian) { Data($0) }
        return try AES.GCM.Nonce(data: Data(prefix.utf8) + bytes)
    }

    func seal(_ data: Data, limit: Int = 20 * 1024) async throws {
        guard data.count <= limit else { throw Failure.network }
        let box = try AES.GCM.seal(data, using: sessionKey, nonce: nonce("ios1", sent))
        sent += 1
        let length = UInt32(box.ciphertext.count + box.tag.count).bigEndian
        let header = withUnsafeBytes(of: length) { Data($0) }
        try await write(header + box.ciphertext + box.tag)
    }

    func open(timeout: Int? = nil) async throws -> Data {
        let header = try await read(4, timeout: timeout)
        let count = header.reduce(0) { $0 * 256 + Int($1) }
        guard (16...(256 * 1024 + 16)).contains(count) else { throw Failure.network }
        let data = try await read(count)
        let box = try AES.GCM.SealedBox(nonce: nonce("mac1", received),
                                        ciphertext: data.dropLast(16), tag: data.suffix(16))
        let plain = try AES.GCM.open(box, using: sessionKey)
        received += 1
        return plain
    }

    private struct Request: Encodable {
        let albumPolicy = "append-v1"
        let path: String
        let method: String
        let body: Data?
        let match: String?
        let receiver: String?
        let command: String?
        let offset: Int64?
        let formats: [String]?
        let available: Int64?
    }
    private struct Response: Decodable {
        let status: Int
        let etag: String
        let length: String
        let close: Bool?
    }

    // The importer issues exactly one request at a time. An interrupted frame
    // invalidates this session. A partial download is never a staging file.
    func exchange(_ request: URLRequest, file: URL? = nil, size: Int64? = nil) async throws -> Data {
        guard let path = request.url?.path, let method = request.httpMethod else { throw Failure.network }
        var offset: Int64 = 0
        if let file, let size {
            let partial = file.appendingPathExtension("partial")
            if let attrs = try? FileManager.default.attributesOfItem(atPath: partial.path),
               let length = (attrs[.size] as? NSNumber)?.int64Value, length > 0 && length < size {
                offset = length
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        var available: Int64?
        if sharesCapacity && (now - lastCapacityCheck >= 2 || path == "/v1/complete") {
            available = DeviceStorage.available()
            lastCapacityCheck = now
        }
        let query = Request(path: path, method: method, body: request.httpBody,
                            match: request.value(forHTTPHeaderField: "If-Match"),
                            receiver: request.value(forHTTPHeaderField: "X-Receiver"),
                            command: request.value(forHTTPHeaderField: "X-Command"), offset: offset > 0 ? offset : nil,
                            formats: path == "/v1/manifest" ? ImageFormats.advertised : nil, available: available)
        do {
            try await seal(JSONEncoder().encode(query))
            let head = try JSONDecoder().decode(Response.self, from: try await open())
            if head.status == 409 || head.status == 412 {
                guard try await open().isEmpty else { throw Failure.network }
                throw file == nil ? Failure.unresolved : Failure.source_changed
            }
            guard (200..<300).contains(head.status) else { throw Failure.network }
            if let file, let size {
                // A v1 sender without range support may return the whole object.
                if head.status == 200 { offset = 0 }
                guard (head.status == 200 || (head.status == 206 && offset > 0)),
                      head.etag == query.match, Int64(head.length) == size - offset, size >= 0
                else { throw Failure.network }
                let partial = file.appendingPathExtension("partial")
                if offset == 0 { try Data().write(to: partial, options: .atomic) }
                let output = try FileHandle(forWritingTo: partial)
                defer { try? output.close() }
                guard try output.seekToEnd() == UInt64(offset) else { throw Failure.storage }
                if offset > 0 {
                    Events(directory: file.deletingLastPathComponent()).record("resume_bytes",
                        item: file.deletingPathExtension().lastPathComponent, bytes: offset)
                }
                var total = offset
                while true {
                    let chunk = try await open()
                    if chunk.isEmpty { break }
                    total += Int64(chunk.count)
                    guard total <= size else { throw Failure.network }
                    try output.write(contentsOf: chunk)
                    meter.add(chunk.count)
                }
                guard total == size else { throw Failure.network }
                try output.close()
                try FileManager.default.moveItem(at: partial, to: file)
                return Data()
            }
            var data = Data()
            while true {
                let chunk = try await open()
                if chunk.isEmpty {
                    if head.close == true && path == "/v1/complete" && head.status == 204 {
                        ended = true
                        connection.cancel()
                    }
                    return data
                }
                guard data.count + chunk.count <= 64 * 1024 * 1024 else { throw Failure.network }
                data.append(chunk)
            }
        } catch let failure as Failure where failure == .source_changed || failure == .unresolved {
            throw failure
        } catch {
            connection.cancel()
            if error is CocoaError { throw Failure.storage }
            throw Failure.network
        }
    }
}
