import Foundation
import Network
import CryptoKit
#if os(iOS)
import UIKit
#endif

enum LAN {
    static var address: String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var next: UnsafeMutablePointer<ifaddrs>? = first
        while let ptr = next {
            next = ptr.pointee.ifa_next
            guard let addr = ptr.pointee.ifa_addr, addr.pointee.sa_family == AF_INET,
                  String(cString: ptr.pointee.ifa_name) == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                return String(cString: host)
            }
        }
        return nil
    }
    static func serviceName(_ secret: Data) -> String {
        "PhotoBridge-" + SHA256.hash(data: Data("PhotoBridge/Bonjour/1".utf8) + secret)
            .prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

enum LinkKind: String, Codable {
    case usb, wifi
    var label: String { self == .usb ? "USB" : "无线局域网" }
    var symbol: String { self == .usb ? "cable.connector" : "wifi" }
}

enum LinkSignal: Error {
    case exportFinished
    case heartbeat(LinkKind, String)
    case rejected
}

enum DeviceStorage {
    static func available() -> Int64? {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    static func required(bytes: Int64, largest: Int64) throws -> Int64 {
        guard bytes >= largest, largest >= 0 else { throw Failure.no_space }
        if bytes == 0 { return 0 }
        let margin = max(Int64(64 * 1024 * 1024), bytes / 20)
        guard bytes <= Int64.max - largest, bytes + largest <= Int64.max - margin else { throw Failure.no_space }
        return bytes + largest + margin
    }

    static func check(_ required: Int64, free: Int64?) -> String {
        if required == 0 { return "ok" }
        guard let free, free >= 0 else { return "unknown" }
        return free >= required ? "ok" : "low"
    }
}

struct ProbeRequest: Decodable { let required: Int64 }
struct ProbeResponse: Encodable {
    let formats = ImageFormats.advertised
    let modelRevision = 1
    let model: String
    let system: String
    let transport: LinkKind
    let available: Int64?
    let capacity: String

    @MainActor static func make(_ link: LinkKind, required: Int64, share: Bool) -> Self {
        let free = DeviceStorage.available()
        #if os(iOS)
        let version = UIDevice.current.systemVersion
        var info = utsname()
        uname(&info)
        let id = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) }
        #if targetEnvironment(simulator)
        let model = "iPhone 模拟器"
        #else
        let model = models[id] ?? "iPhone (\(id))"
        #endif
        #else
        let model = "测试设备", version = "test"
        #endif
        return Self(model: model, system: version, transport: link, available: share ? free : nil,
                    capacity: DeviceStorage.check(required, free: free))
    }

    static let models = [
        "iPhone11,2":"iPhone XS", "iPhone11,4":"iPhone XS Max", "iPhone11,6":"iPhone XS Max", "iPhone11,8":"iPhone XR",
        "iPhone12,1":"iPhone 11", "iPhone12,3":"iPhone 11 Pro", "iPhone12,5":"iPhone 11 Pro Max", "iPhone12,8":"iPhone SE 2",
        "iPhone13,1":"iPhone 12 mini", "iPhone13,2":"iPhone 12", "iPhone13,3":"iPhone 12 Pro", "iPhone13,4":"iPhone 12 Pro Max",
        "iPhone14,2":"iPhone 13 Pro", "iPhone14,3":"iPhone 13 Pro Max", "iPhone14,4":"iPhone 13 mini", "iPhone14,5":"iPhone 13",
        "iPhone14,6":"iPhone SE 3", "iPhone14,7":"iPhone 14", "iPhone14,8":"iPhone 14 Plus", "iPhone15,2":"iPhone 14 Pro",
        "iPhone15,3":"iPhone 14 Pro Max", "iPhone15,4":"iPhone 15", "iPhone15,5":"iPhone 15 Plus",
        "iPhone16,1":"iPhone 15 Pro", "iPhone16,2":"iPhone 15 Pro Max", "iPhone17,1":"iPhone 16 Pro", "iPhone17,2":"iPhone 16 Pro Max",
        "iPhone17,3":"iPhone 16", "iPhone17,4":"iPhone 16 Plus", "iPhone17,5":"iPhone 16e",
        "iPhone18,1":"iPhone 17 Pro", "iPhone18,2":"iPhone 17 Pro Max", "iPhone18,3":"iPhone 17", "iPhone18,4":"iPhone Air",
        "iPhone18,5":"iPhone 17e", "iPhone19,2":"iPhone 18 Pro"
    ]
}

// Keep Bonjour advertised between authenticated heartbeats. The cable listener
// never leaves loopback. Only the separate Wi-Fi listener is advertised.
final class LinkInbox {
    private let listeners: [NWListener]
    private let queue = DispatchQueue(label: "local.photobridge.links")
    private let stream: AsyncThrowingStream<(NWConnection,LinkKind), Error>
    private let continuation: AsyncThrowingStream<(NWConnection,LinkKind), Error>.Continuation
    init(secret: Data, wireless: Bool, reportWifi: @escaping @MainActor (String?) -> Void) throws {
        let pair = AsyncThrowingStream<(NWConnection,LinkKind),Error>.makeStream(bufferingPolicy: .bufferingOldest(2))
        stream = pair.stream
        continuation = pair.continuation
        var all = [NWListener]()
        for kind in (wireless ? [LinkKind.usb, .wifi] : [.usb]) {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let p = NWParameters(tls: nil, tcp: tcp)
            p.allowLocalEndpointReuse = true
            var advertise = kind == .wifi
            if kind == .usb {
                p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 29843)
            } else {
                #if DEBUG && targetEnvironment(simulator)
                if ProcessInfo.processInfo.arguments.contains("--test-wifi") {
                    advertise = false
                    p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 29844)
                } else { p.requiredInterfaceType = .wifi }
                #else
                p.requiredInterfaceType = .wifi
                #endif
            }
            let listener: NWListener
            do {
                if advertise { listener = try NWListener(using: p, on: 29844) }
                else { listener = try NWListener(using: p) }
            }
            catch {
                if kind == .usb { throw error }
                Task { @MainActor in reportWifi("无线服务启动失败，USB 仍可用") }
                continue
            }
            if advertise {
                listener.service = NWListener.Service(name: LAN.serviceName(secret), type: "_photobridge._tcp")
                listener.serviceRegistrationUpdateHandler = { change in
                    switch change {
                    case .add: Task { @MainActor in reportWifi(nil) }
                    case .remove: Task { @MainActor in reportWifi("无线广播停止，请检查本地网络权限") }
                    @unknown default: break
                    }
                }
            }
            let broadcasts = advertise
            let sink = pair.continuation
            listener.stateUpdateHandler = { state in
                if kind == .usb {
                    if case .failed(let error) = state { sink.finish(throwing: error) }
                } else {
                    switch state {
                    case .failed, .waiting:
                        Task { @MainActor in reportWifi("无线不可用，请检查 Wi-Fi 与本地网络权限") }
                    case .ready: if !broadcasts { Task { @MainActor in reportWifi(nil) } }
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { conn in
                if case .enqueued = sink.yield((conn,kind)) {} else { conn.cancel() }
            }
            all.append(listener)
        }
        listeners = all
        for l in all { l.start(queue: queue) }
    }
    func next() async throws -> (NWConnection,LinkKind) {
        var it = stream.makeAsyncIterator()
        guard let result = try await it.next() else { throw Failure.network }
        return result
    }
    func close() { for l in listeners { l.cancel() }; continuation.finish() }
    deinit { close() }
}
