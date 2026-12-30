import AppKit
import Darwin

extension Controller {
    var resettable: [URL] {
        queue.filter { FileManager.default.fileExists(atPath: job($0).appendingPathComponent("manifest.json").path) }
    }

    // Keep old jobs intact. A later, separately confirmed sync will run the
    // normal first-level preflight and create a fresh pair of job and node IDs.
    func resetConfirmed(_ requested: [URL]) {
        guard !busy, !editingKey, !requested.isEmpty, requested == resettable else { return }
        let fm = FileManager.default
        let root = job(requested[0]).deletingLastPathComponent()
        let backup = root.appendingPathComponent("Archive", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        var handles = [Int32]()
        defer { for fd in handles { close(fd) } }
        var moves: [(URL, URL)] = []
        do {
            for folder in requested {
                let src = job(folder)
                let fd = open(src.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
                handles.append(fd)
                guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileLocking) }
            }
            try fm.createDirectory(at: backup, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for folder in requested {
                let src = job(folder), dst = backup.appendingPathComponent(src.lastPathComponent)
                try fm.moveItem(at: src, to: dst)
                moves.append((src, dst))
            }
            discardRemovalUndo()
            for folder in requested {
                results[folder] = nil
                needsReset.remove(folder)
                checked.remove(folder)
                waiting.remove(folder)
            }
            notice = "已重置 \(requested.count) 个任务。旧记录已归档，点击「开始同步」重新检查。"
        } catch {
            var restored = true
            for (src, dst) in moves.reversed() {
                do { try fm.moveItem(at: dst, to: src) } catch { restored = false }
            }
            for folder in requested { update(folder) }
            notice = restored ? "重置未完成，请确认任务已停止并检查本机存储权限。" : "部分记录已归档，请检查 Archive 目录后再继续。"
        }
    }
}
