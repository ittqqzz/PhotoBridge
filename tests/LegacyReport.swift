import Foundation

// This exercises only generated, receipt-shaped data in a scratch directory.
@main
struct LegacyReportTest {
    struct LegacyEntry: Encodable { let receipt: Receipt; let acknowledged: Bool }

    static func main() throws {
        precondition(ProbeResponse.models["iPhone19,2"] == "iPhone 18 Pro")
        let required = try DeviceStorage.required(bytes: 3000, largest: 1000)
        precondition(required == 67112864 && DeviceStorage.check(required, free: nil) == "unknown")
        precondition(DeviceStorage.check(required, free: required - 1) == "low")
        precondition(DeviceStorage.check(required, free: required) == "ok")
        precondition(DeviceStorage.check(0, free: nil) == "ok")
        precondition((try? DeviceStorage.required(bytes: Int64.max, largest: 1)) == nil)
        let large = try DeviceStorage.required(bytes: 2_000_000_000, largest: 10_000_000)
        precondition(large == 2_110_000_000)
        print("PASS storage margins, exact threshold, unavailable storage, overflow guard")
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let source = Digest(sha256: String(repeating: "a", count: 64), size: 1024)
        for name in ["a", "b", "c"] {
            let dir = base.appendingPathComponent(String(repeating: name, count: 48))
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try dir.appendingPathComponent("node-1").save(["id": name])
            let r = Receipt(status: "verified", attempt: 1, stage: source, library: source, album: "1",
                            collectionIDs: [name], member: true, originalName: true, asset: "asset-" + name)
            try dir.appendingPathComponent(String(repeating: "1", count: 48) + ".json")
                .save(LegacyEntry(receipt: r, acknowledged: true))
        }
        let reports = ReceiveReport.history(in: base) { $0.uppercased() }
        precondition(Set(reports.map(\.title)) == ["A","B","C"])
        precondition(reports.allSatisfy { $0.clean && $0.verified == 1 && $0.bytes == 1024 })
        precondition(ReceiveReport.history(in: base) { _ in nil }.isEmpty)
        let old = reports[0]
        old.persist(in: base.appendingPathComponent(old.id))
        precondition(ReceiveReport.history(in: base) { _ in nil }.isEmpty)
        let restored = ReceiveReport.history(in: base) { $0.uppercased() }
        precondition(restored.count == 3 && restored.reduce(0) { $0 + $1.verified } == 3)
        print("PASS legacy iPhone report, 3 verified photos in 3 albums, missing lookup and retry")
    }
}
