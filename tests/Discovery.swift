import Foundation
import CryptoKit
import dnssd

// Register a locally visible synthetic DNS-SD record only. The production
// browser resolves it, but no listener is opened and no device is dialled.
@main
struct DiscoveryTest {
    enum Issue: Error { case registration, missing, stale }

    static func spin(until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(12)
        while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        return done()
    }
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let profiles = DeviceProfiles(root: root)
        let phone = String(repeating: "a", count: 24)
        try profiles.prepare(phone)
        let secret = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let value = secret.map { String(format: "%02x", $0) }.joined() + "\n"
        try value.write(to: profiles.key(phone), atomically: true, encoding: .utf8)
        let name = "PhotoBridge-" + SHA256.hash(data: Data("PhotoBridge/Bonjour/1".utf8) + secret)
            .prefix(12).map { String(format: "%02x", $0) }.joined()
        precondition(profiles.serviceName(phone) == name)
        let browser = WirelessDiscovery()
        browser.configure(profiles)
        var record: DNSServiceRef?
        let result = DNSServiceRegister(&record, 0, kDNSServiceInterfaceIndexLocalOnly,
                    name, "_photobridge._tcp", "local.", nil, UInt16(29844).bigEndian, 0,nil,nil,nil)
        guard result == 0, let handle = record else { throw Issue.registration }
        let found = spin { browser.phones.count == 1 && browser.phones.first?.device == phone }
        DNSServiceRefDeallocate(handle)
        guard found else { throw Issue.missing }
        guard spin(until: { browser.phones.isEmpty }) else { throw Issue.stale }
        print("PASS paired Bonjour token, local-only discovery, IPv4 resolution and removal")
    }
}
