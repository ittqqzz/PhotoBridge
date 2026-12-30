import Foundation

// One row per job. A retry rebuilds the row from the same per-item receipts.
// A completed command may still have failed or pending items.
struct ReceiveReport: Codable, Identifiable, Equatable {
    let id: String
    var title: String
    var total: Int
    var collection: String?
    var reused: Int?
    var verified = 0
    var failed = 0
    var bytes: Int64 = 0
    var finished = false
    var date = Date()
    var reasons: [String: Int] = [:]
    var pending: Int { max(0, total - verified - failed) }
    var clean: Bool { finished && failed == 0 && pending == 0 }
    var status: String {
        if !finished { return "待继续" }
        if pending > 0 { return "待核对" }
        if failed > 0 { return "部分失败" }
        return "已完成"
    }

    mutating func add(_ r: Receipt) {
        if r.status == "verified", r.member, r.originalName, let stage = r.stage, stage == r.library {
            verified += 1
            if r.reused == true { reused = (reused ?? 0) + 1 } else { bytes += stage.size }
        } else if r.status == "failed" {
            failed += 1
        }
        if let reason = r.reason { reasons[reason, default: 0] += 1 }
    }

    func persist(in directory: URL) {
        do { try directory.appendingPathComponent("summary.json").save(self) }
        catch { Events(directory: directory).record("summary_write_failed") }
    }

    // Pre-0.5 installs have receipts and a node reservation, but no summary.
    // Only use this app's own recorded collection IDs for lookup.
    static func history(in base: URL, albumTitle: (String) -> String?) -> [ReceiveReport] {
        struct Legacy: Decodable { let receipt: Receipt; let acknowledged: Bool }
        struct NodeID: Decodable { let id: String? }
        func isID(_ s: String) -> Bool { s.utf8.count == 48 && s.allSatisfy { $0.isASCII && $0.isHexDigit } }
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? []
        var reports: [ReceiveReport] = []
        for dir in dirs where isID(dir.lastPathComponent) {
            let saved = try? dir.appendingPathComponent("summary.json").load(Self.self)
            if let saved, saved.id == dir.lastPathComponent, saved.finished {
                // Keep the evidence on disk but do not display a missing
                // collection as an active album after a reset or deletion.
                if let id = saved.collection, albumTitle(id) != saved.title { continue }
                reports.append(saved)
                continue
            }
            let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            guard let node = files.first(where: { $0.lastPathComponent.hasPrefix("node-") }),
                  let nodeID = try? node.load(NodeID.self)?.id else { continue }
            let items = files.filter { $0.pathExtension == "json" && isID($0.deletingPathExtension().lastPathComponent) }
            guard let title = albumTitle(nodeID), saved == nil || saved?.title == title else { continue }
            var row = Self(id: dir.lastPathComponent, title: title, total: saved?.total ?? items.count)
            row.collection = nodeID
            row.date = (try? node.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            var acknowledged = 0
            for file in items {
                guard let old = try? file.load(Legacy.self), old.acknowledged else { continue }
                acknowledged += 1
                row.add(old.receipt)
                if let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                    row.date = max(row.date, date)
                }
            }
            row.finished = saved == nil && acknowledged == items.count && !items.isEmpty
            reports.append(row)
        }
        return reports.sorted { $0.date > $1.date }
    }
}
