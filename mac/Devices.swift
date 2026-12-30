import AppKit
import CryptoKit
import Foundation

struct Phone: Decodable, Hashable, Identifiable {
    let device: String
    var wifi: String? = nil
    var cable: String? = nil
    var id: String { device }
    var endpoint: String { cable ?? device }
    var transport: String { wifi == nil ? "usb" : "wifi" }
    var label: String { wifi == nil ? "USB" : "无线" }
    var route: [String] { wifi.map { ["--wifi", $0] } ?? [] }
    static func valid(_ id: String) -> Bool {
        id.utf8.count == 24 && id.allSatisfy { $0.isASCII && $0.isHexDigit }
    }
    static func merged(cables: [Phone], wireless: [Phone]) -> [Phone] {
        var seen = Set<String>()
        return (cables + wireless).filter { valid($0.device) && seen.insert($0.device).inserted }
    }
}

struct ReceiverInfo: Codable, Equatable {
    var model: String
    let system, transport, capacity: String
    var modelRevision: Int? = nil
    var available: Int64?
    var formats: [String]? = nil
    var storageText: String {
        guard let available else { return "可用空间未共享" }
        return "可用 " + ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
    }
}

struct StoragePlan {
    var bytes: Int64 = 0
    var largest: Int64 = 0
    mutating func add(_ row: Counts) throws {
        guard let size = row.pendingBytes, let peak = row.largestPending, size >= 0,
              peak >= 0, peak <= size, size <= Int64.max - bytes else { throw DeviceError.plan }
        bytes += size
        largest = max(peak, largest)
    }
    func required() throws -> Int64 {
        if bytes == 0 { return 0 }
        let extra = max(64 * 1024 * 1024, bytes / 20)
        guard bytes <= Int64.max - largest, bytes + largest <= Int64.max - extra else { throw DeviceError.plan }
        return bytes + largest + extra
    }
}

enum DeviceError: LocalizedError {
    case plan, offline, pairing, upgrade
    var errorDescription: String? {
        switch self {
        case .plan: return "无法计算待同步文件大小，请重新检查文件夹。"
        case .offline: return "请打开 iPhone 端 PhotoBridge，检查连接后再试。"
        case .pairing: return "原配对已失效，请重新配对。"
        case .upgrade: return "请先更新 iPhone 端 PhotoBridge 至 0.9 或以上版本。"
        }
    }
}

struct DeviceProfiles {
    let root: URL
    var legacy: URL { root.appendingPathComponent("iphone.key") }
    var directory: URL { root.appendingPathComponent("Devices", isDirectory: true) }
    func home(_ id: String) -> URL {
        precondition(Phone.valid(id))
        return directory.appendingPathComponent(id, isDirectory: true)
    }
    func key(_ id: String) -> URL { home(id).appendingPathComponent("iphone.key") }
    func prepare(_ id: String) throws {
        try FileManager.default.createDirectory(at: home(id), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }
    func known(_ id: String) -> Bool { Phone.valid(id) && FileManager.default.fileExists(atPath: key(id).path) }
    var devices: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter(known).sorted()
    }
    // Keep the original task directory when a previously wireless-only
    // pairing authenticates on USB, even if a stale USB profile still exists.
    private func link(_ id: String) -> URL { home(id).appendingPathComponent("usb-link.json") }
    func bind(_ physical: String, to logical: String) throws {
        guard Phone.valid(physical), known(logical), physical != logical,
              serviceName(logical) == "PhotoBridge-" + logical else { throw DeviceError.pairing }
        try JSONEncoder().encode(physical).write(to: link(logical), options: .atomic)
    }
    func cableID(for id: String) -> String? {
        guard let data = try? Data(contentsOf: link(id)),
              let physical = try? JSONDecoder().decode(String.self, from: data), Phone.valid(physical)
              else { return nil }
        return physical
    }

    // Pairing the same phone via USB after a wireless pairing on 0.8.1
    // could leave two directories containing the very same key. Keep both
    // histories on disk and present one device. Prefer its hardware binding.
    func preferred(_ id: String) -> String {
        guard serviceName(id) == "PhotoBridge-" + id, cableID(for: id) == nil else { return id }
        let matches = devices.filter { $0 != id && serviceName($0) == "PhotoBridge-" + id }
        return matches.count == 1 ? matches[0] : id
    }

    func migrate(_ id: String) throws {
        // Only after a successful cryptographic probe with the old singleton key.
        guard !known(id) else { return }
        try prepare(id)
        try FileManager.default.moveItem(at: legacy, to: key(id))
    }
    func jobRoot(_ id: String?, folderID: String) -> URL {
        guard let id, Phone.valid(id) else { return root }
        let binding = root.appendingPathComponent(folderID).appendingPathComponent("usb-device.json")
        if let b = try? Data(contentsOf: binding), (try? JSONDecoder().decode(String.self, from: b)) == id { return root }
        let primary = home(id)
        let fm = FileManager.default
        if !fm.fileExists(atPath: primary.appendingPathComponent(folderID).path),
           let name = serviceName(id) {
            let alias = String(name.suffix(24))
            if alias != id, known(alias), preferred(alias) == id,
               fm.fileExists(atPath: home(alias).appendingPathComponent(folderID).path) {
                return home(alias)
            }
        }
        return primary
    }
    // The USB hardware fingerprint stays on the Mac. Only an opaque lookup
    // token is advertised over Bonjour. A match still requires authentication.
    func serviceName(_ id: String) -> String? { Self.serviceName(file: key(id)) }
    static func serviceName(file url: URL) -> String? {
        guard let file = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let value = file.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count == 32, value.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        var data = Data("PhotoBridge/Bonjour/1".utf8)
        var i = value.startIndex
        while i != value.endIndex {
            let next = value.index(i, offsetBy: 2)
            guard let byte = UInt8(value[i..<next], radix: 16) else { return nil }
            data.append(byte)
            i = next
        }
        return "PhotoBridge-" + SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

// NetServiceBrowser runs on the main run loop. Normally resolve only previously paired
// advertisements and pass numeric, on-link addresses to the encrypted sender.
final class WirelessDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var services = [String: NetService]()
    private var ids = [String: String]()
    private var addresses = [String: String]()
    private var active = false
    private var lookingForNew = false
    func includeNew(_ value: Bool) {
        guard lookingForNew != value else { return }
        lookingForNew = value
        restart()
    }
    func restart() {
        retryAfter = .distantPast
        if active { browser.stop() }
        services.values.forEach { $0.stop() }
        services.removeAll()
        addresses.removeAll()
        active = false
        startIfNeeded()
    }
    var nearby: [Phone] {
        addresses.compactMap { token, ip in
            guard token.hasPrefix("PhotoBridge-") else { return nil }
            let id = String(token.dropFirst(12))
            guard Phone.valid(id) else { return nil }
            return Phone(device: id, wifi: ip)
        }.sorted { $0.device < $1.device }
    }
    private var retryAfter = Date.distantPast
    private(set) var unavailable = false
    func configure(_ profiles: DeviceProfiles) {
        let previous = ids
        ids = [:]
        for id in profiles.devices {
            if let name = profiles.serviceName(id) { ids[name] = profiles.preferred(id) }
        }
        guard !active || previous != ids else { return }
        if active { browser.stop() }
        services.values.forEach { $0.stop() }
        services.removeAll()
        addresses.removeAll()
        active = false
        startIfNeeded()
    }
    func startIfNeeded() {
        guard !active, lookingForNew || !ids.isEmpty, Date() >= retryAfter else { return }
        active = true
        browser.delegate = self
        browser.searchForServices(ofType: "_photobridge._tcp.", inDomain: "local.")
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard ids[service.name] != nil || (lookingForNew && service.name.hasPrefix("PhotoBridge-")
            && Phone.valid(String(service.name.dropFirst(12)))) else { return }
        services[service.name] = service
        service.delegate = self
        service.resolve(withTimeout: 6)
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        services.removeValue(forKey: service.name)?.stop()
        addresses.removeValue(forKey: service.name)
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        unavailable = true
        active = false
        retryAfter = Date().addingTimeInterval(15)
        services.values.forEach { $0.stop() }
        services.removeAll()
        addresses.removeAll()
    }
    func netServiceBrowserWillSearch(_ browser: NetServiceBrowser) {
        unavailable = false
    }
    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        guard services[sender.name] === sender else { return }
        addresses.removeValue(forKey: sender.name)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self, weak sender] in
            guard let self, let sender, self.services[sender.name] === sender else { return }
            sender.resolve(withTimeout: 6)
        }
    }
    func netServiceDidResolveAddress(_ sender: NetService) {
        guard services[sender.name] === sender, sender.port == 29844 else { return }
        for data in sender.addresses ?? [] where data.count >= MemoryLayout<sockaddr_in>.size {
            var address = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
            guard Int32(address.sin_family) == AF_INET else { continue }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &address.sin_addr, &buffer, socklen_t(buffer.count)) != nil {
                addresses[sender.name] = String(cString: buffer)
                unavailable = false
                return
            }
        }
    }
    var phones: [Phone] {
        addresses.compactMap { name, host in ids[name].map { Phone(device: $0, wifi: host) } }
            .sorted { $0.device < $1.device }
    }
}

nonisolated func probeReceiver(tool: URL, phone: Phone, key: URL, required: Int64) async throws -> ReceiverInfo {
    try await Task.detached(priority: .utility) {
        let p = Process(), out = Pipe()
        p.executableURL = tool
        p.arguments = ["probe", "--device", phone.endpoint, "--key", key.path, "--required", String(required)] + phone.route
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let response = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        switch p.terminationStatus {
        case 0: break
        case 13: throw DeviceError.pairing
        case 14: throw DeviceError.upgrade
        default: throw DeviceError.offline
        }
        var value = try JSONDecoder().decode(ReceiverInfo.self, from: response)
        // 0.8 and 0.8.1 used this label only for iPhone19,2.
        if value.modelRevision == nil && value.model == "iPhone 18 Pro Max" { value.model = "iPhone 18 Pro" }
        guard phone.transport == value.transport else { throw DeviceError.offline }
        return value
    }.value
}
