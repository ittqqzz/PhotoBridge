import Foundation

// Diagnostic data only. The reservation, journal and exact partial file
// length remain authoritative even if an event cannot be written.
struct Events {
    let directory: URL
    func record(_ event: String, item: String? = nil, receipt: Receipt? = nil, bytes: Int64? = nil) {
        let path = directory.appendingPathComponent("events.jsonl")
        var record: [String: Any] = ["at": ISO8601DateFormatter().string(from: Date()), "event": event]
        record["item"] = item
        record["status"] = receipt?.status
        record["reason"] = receipt?.reason
        record["attempt"] = receipt?.attempt
        record["bytes"] = bytes
        do {
            let data = try JSONSerialization.data(withJSONObject: record) + Data([10])
            if !FileManager.default.fileExists(atPath: path.path) {
                try data.write(to: path, options: .withoutOverwriting)
                return
            }
            let file = try FileHandle(forWritingTo: path)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: data)
        } catch { return }
    }
}
