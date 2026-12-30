import AppKit
import SwiftUI

@main
struct TestWindow {
    // Run the production controller with a fixed synthetic helper only. No
    // NSWindow, open panel, real USB discovery or user preferences are used.
    @MainActor
    static func main() async throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("pb-" + UUID().uuidString, isDirectory: true)
        let defaultsName = "PhotoBridgeTest." + UUID().uuidString
        let store = UserDefaults(suiteName: defaultsName)!
        defer { store.removePersistentDomain(forName: defaultsName); try? fm.removeItem(at: work) }
        let parent = work.appendingPathComponent("临时父级", isDirectory: true)
        let tool = work.appendingPathComponent("test-helper")
        let base = work.appendingPathComponent("test-state", isDirectory: true)
        let list = ["一","二","三"].map { parent.appendingPathComponent($0, isDirectory: true) }
        let extra = work.appendingPathComponent("外部目录", isDirectory: true)
        for url in list + [extra] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        store.set(parent.path, forKey: "lastParent")
        let script = #"""
        #!/bin/bash
        set -eu
        cd "$(dirname "$0")"
        echo "$1" >>calls
        cmd=$1
        shift
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --job) job="$2"; shift 2;;
                --source) src="$2"; shift 2;;
                --out) destination="$2"; shift 2;;
                --key) key="$2"; shift 2;;
                --device) device="$2"; shift 2;;
                --required) required="$2"; shift 2;;
                --wifi) wifi="$2"; shift 2;;
                --failed) echo "$2" >> selections; shift 2;;
                *) shift;;
            esac
        done
        case "$cmd" in
          usb-devices) echo '[{"device":"aaaaaaaaaaaaaaaaaaaaaaaa"}]';;
          probe)
            test -f "$key"
            if [[ -e rekey ]]; then
                [[ "$(cat "$key")" == 00112233445566778899aabbccddeeff && "$device" == aaaaaaaaaaaaaaaaaaaaaaaa ]] || exit 13
            else
                [[ "$(cat "$key")" == "$device" ]] || exit 13
            fi
            [[ ! -e lost ]] || exit 1
            route=usb; [[ -z "${wifi:-}" ]] || route=wifi
            capacity=ok
            if [[ -e low && "$required" != 0 ]]; then capacity=low; fi
            echo "$required" > requirement
            printf '{"model":"iPhone 18 Pro","system":"27.3.1","transport":"%s","capacity":"%s","formats":["public.jpeg","public.png"],"available":7500000000}' "$route" "$capacity";;
          enroll) read -r input; test "$input" = K7M2Q8; echo "$device" >"$key";;
          export-albums)
            [[ "$(cat "$key")" == "$device" && -z "${wifi:-}" ]]
            echo '{"version":1,"albums":[{"id":"first","title":"相簿一","folders":[{"title":"测试文件夹"}],"count":2},{"id":"second","title":"相簿二","folders":[],"count":1}]}';;
          export)
            [[ "$(cat "$key")" == "$device" && -z "${wifi:-}" && -d "$destination" ]]
            test "$(cat)" = '["second"]'
            echo 'PB {"total":1,"processed":1,"verified":1,"failed":0,"files":1,"speed":4.25}' >&2
            printf '{"total":1,"processed":1,"verified":1,"failed":0,"files":1,"status":"complete","report":"%s/report.json"}' "$destination";;
          prepare) echo '{"verified":0,"failed":0,"pending":1,"total":1,"pendingBytes":1000,"largestPending":1000}';;
          resume|retry) true;;
          refresh) test -f "$job/manifest.json";;
          scan) if [[ -e cancel && "$src" == */二 ]]; then echo 'photobridge: 已取消' >&2; exit 1; fi
            mkdir "$job"; touch "$job/manifest.json";;
          report) echo '{"items":[{"status":"verified","id":"old"},{"status":"failed","id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","path":"sample.heic","reason":"bad_image"}]}';;
          status) if [[ -e "$job/problem" ]]; then
              echo '{"verified":1,"failed":1,"pending":0,"total":2,"pendingBytes":1000,"largestPending":1000,"completedCommand":"test"}'
            elif [[ -e "$job/done" ]]; then
              echo '{"verified":1,"failed":0,"pending":0,"total":1,"pendingBytes":0,"largestPending":0,"completedCommand":"test"}'
            else echo '{"verified":0,"failed":0,"pending":1,"total":1,"pendingBytes":1000,"largestPending":1000}'; fi;;
          usb|wifi) if [[ -e "$job/stale" ]]; then exit 12; fi
            if [[ -e "$job/problem" ]]; then
              echo 'PB {"speed":4.25,"available":6543210000}' >&2
              mv "$job/problem" "$job/resolved"
            fi
            touch "$job/done";;
          *) exit 1;;
        esac
        """#
        try script.write(to: tool, atomically: false, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let m = Controller(defaults: store, base: base, helper: tool)
        precondition(m.folders.count == 3 && m.selected.isEmpty && !m.saved)
        m.add([parent, list[0], list[1], list[0], extra])
        precondition(m.selected.count == 3 && m.folders.count == 4 && !m.folders.contains(parent))
        m.select(m.folders, all: true)
        precondition(m.selected.count == 4)
        m.select([extra], all: false)
        m.keyInput = "k7m2q8"
        precondition(m.validKey)
        await m.saveKey()
        precondition(m.ready && m.keyInput.isEmpty)
        let exportPhone = m.phone!
        let catalog = try await m.exportCommand(AlbumExportCatalog.self, for: exportPhone)
        precondition(catalog.albums.map(\.title) == ["相簿一", "相簿二"] &&
                     catalog.albums.first?.parentPath == "测试文件夹")
        let exported = try await m.exportCommand(AlbumExportOutcome.self, for: exportPhone,
                                                 selection: ["second"], destination: extra)
        precondition(exported.verified == 1 && exported.files == 1 &&
                     exported.report == extra.appendingPathComponent("report.json").path && !m.busy)
        print("PASS USB export catalog, selected album IDs, destination and report result")
        let reportFolder = extra.appendingPathComponent(".photobridge-export/sample-device/reports")
        try fm.createDirectory(at: reportFolder, withIntermediateDirectories: true)
        let reportFile = reportFolder.appendingPathComponent("PhotoBridge 导出报告 20261230-130000.json")
        try #"""
        {
          "started":"2026-12-30T05:00:00.123456789Z","finished":"2026-12-30T05:00:45Z","transport":"test-mux",
          "outcome":{"total":3,"processed":2,"verified":1,"failed":1,"files":1,"bytes":12,"reused":1,"status":"interrupted"},
          "albums":[{"id":"test","title":"旅行","folders":[{"title":"相簿"}],"count":3,"path":"相簿/旅行","assets":[
            {"id":"success","resources":[{"name":"合照.jpg","path":"合照.jpg","source":{"size":12,"sha256":"sample"}}]},
            {"id":"failure","error":"resource_failed","resources":[{"name":"海边.mov","error":"resource_read_failed"}]},
            {"id":"pending","error":"incomplete","resources":[]}
          ]}]
        }
        """#.write(to: reportFile, atomically: true, encoding: .utf8)
        let document = try AlbumExportReport.read(reportFile)
        precondition(AlbumExportReport.files(in: extra).map { $0.resolvingSymlinksInPath().path } ==
                     [reportFile.resolvingSymlinksInPath().path])
        precondition(document.outcome.pending == 1 && document.albums.first?.hierarchy == "相簿 / 旅行")
        precondition(document.albums.first?.verified == 1 && document.albums.first?.failed == 1 &&
                     document.albums.first?.pending == 1)
        precondition(AlbumExportReport.displayDate(document.started) != document.started)
        print("PASS export report history, readable dates, album and resource details")
        try Data().write(to: work.appendingPathComponent("cancel"))
        await m.start()
        let calls = work.appendingPathComponent("calls")
        let before = try String(contentsOf: calls, encoding: .utf8).components(separatedBy: "\n")
        precondition(!before.contains("usb"))
        try fm.removeItem(at: work.appendingPathComponent("cancel"))
        await m.start()
        precondition(m.queue.count == 3 && m.results.count == 3 && m.results.values.allSatisfy(\.finished))
        m.select(m.folders, all: true)
        precondition(m.queue.count == 4 && m.queue.contains(extra))
        await m.start()
        let after = try String(contentsOf: calls, encoding: .utf8).components(separatedBy: "\n")
        precondition(after.filter { $0 == "usb" }.count == 7)
        let prior = try String(contentsOf: calls, encoding: .utf8)
        let targetID = String(repeating: "a", count: 48)
        for folder in list { try Data().write(to: m.job(folder).appendingPathComponent("problem")) }
        m.refresh()
        let failures = m.failures(list[0])
        precondition(failures.count == 1 && failures.first?.id == targetID && m.failureCount == 3)
        let oldDevice = m.deviceID!
        await m.start(retry: RetrySelection(folders: list, item: nil, device: "other", previous: 3))
        precondition(m.failureCount == 3)
        await m.start(retry: RetrySelection(folders: [list[0]], item: targetID, device: oldDevice, previous: 1))
        precondition(m.failureCount == 2 && m.connection?.available == 6543210000 && m.sendingSpeed == nil)
        await m.start(retry: RetrySelection(folders: m.failedFolders, item: nil, device: oldDevice, previous: 2))
        let selections = try String(contentsOf: work.appendingPathComponent("selections"), encoding: .utf8)
        let history = try String(contentsOf: calls, encoding: .utf8).dropFirst(prior.count).split(separator: "\n")
        precondition(selections == "\(targetID)\nall\nall\n" && m.failureCount == 0)
        precondition(!history.contains("scan") && !history.contains("refresh") && history.filter({ $0 == "usb" }).count == 3)
        precondition(FailedImage(folder: list[0], entry: .init(id: targetID, status: "failed", path: "../escape", reason: nil, type: nil)) == nil)
        print("PASS failure details, wrong-device block, retry single and across folders, live capacity, no rescan")
        var entry = CodeEntry()
        for c in "k7m2q8" { entry.insert(String(c)) }
        precondition(entry.text == "K7M2Q8")
        entry.delete(backward: true)
        precondition(entry.text == "K7M2Q")
        entry.insert("a")
        entry.move(2)
        entry.insert("b")
        precondition(entry.text == "K7B2QA")
        entry.insert("k7m-2q8")
        precondition(entry.text == "K7M2Q8" && entry.cursor == 6)
        entry.selectAll = true
        entry.delete(backward: true)
        precondition(entry.text.isEmpty)
        m.remove(extra)
        let reopened = Controller(defaults: store, base: base, helper: tool)
        precondition(reopened.folders.count == 3 && reopened.results.count == 3 && reopened.selected.isEmpty)
        precondition(fm.fileExists(atPath: m.job(extra).appendingPathComponent("done").path))
        await reopened.checkConnection()
        reopened.select(list, all: true)
        precondition(reopened.checked.isEmpty)
        for folder in list {
            try Data().write(to: reopened.job(folder).appendingPathComponent("stale"))
        }
        await reopened.start()
        precondition(reopened.needsReset.count == 3 && reopened.checked.isEmpty && reopened.waiting.isEmpty)
        precondition(list.allSatisfy { !reopened.verified($0) })
        let targets = reopened.resettable
        precondition(targets.count == 3)
        reopened.resetConfirmed([])
        precondition(reopened.resettable.count == 3)
        let fd = open(reopened.job(list[1]).path, O_RDONLY | O_DIRECTORY)
        precondition(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0)
        reopened.resetConfirmed(targets)
        precondition(reopened.resettable.count == 3)
        close(fd)
        let beforeReset = try Data(contentsOf: calls)
        reopened.resetConfirmed(targets)
        let afterReset = try Data(contentsOf: calls)
        precondition(afterReset == beforeReset && reopened.results.isEmpty && reopened.saved && reopened.ready)
        let archives = try fm.contentsOfDirectory(at: reopened.job(list[0]).deletingLastPathComponent().appendingPathComponent("Archive"), includingPropertiesForKeys: nil)
        precondition(archives.count == 1 && fm.fileExists(atPath: reopened.job(extra).appendingPathComponent("done").path))
        for folder in list {
            precondition(fm.fileExists(atPath: archives[0].appendingPathComponent(reopened.job(folder).lastPathComponent + "/done").path))
        }
        await reopened.start()
        precondition(reopened.results.count == 3 && reopened.results.values.allSatisfy(\.finished))
        print("PASS six character code, cancel, preflight, recheck, locked job, reset, archive, fresh sync, persistence")
        // An old batch of 20 folders, including 3 with completed tasks.
        let more = (4...20).map { work.appendingPathComponent("样本-\($0)", isDirectory: true) }
        for url in more { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        // The initial folders are sorted according to the system locale.
        let batch = reopened.folders + more
        let marker = Data("synthetic file".utf8)
        for url in batch { try marker.write(to: url.appendingPathComponent("test.jpg")) }
        reopened.add(more)
        reopened.select(batch, all: false)
        reopened.clearSelected()
        precondition(reopened.folders == batch && !reopened.canUndoRemoval)
        reopened.select([list[0], more[3]], all: true)
        reopened.busy = true
        reopened.clearSelected()
        precondition(reopened.folders == batch)
        reopened.busy = false
        let beforeClear = try Data(contentsOf: calls)
        reopened.clearSelected()
        precondition(reopened.folders == batch.filter { $0 != list[0] && $0 != more[3] })
        precondition(reopened.selected.isEmpty && reopened.canUndoRemoval && reopened.results.count == 2)
        precondition(!reopened.checked.contains(list[0]) && reopened.checked.contains(list[1]))
        precondition(store.stringArray(forKey: "albumPaths") == reopened.folders.map(\.path))
        reopened.undoRemoval()
        precondition(reopened.folders == batch && reopened.selected == Set([list[0], more[3]]))
        precondition(reopened.results.count == 3 && reopened.checked == Set(list))
        reopened.select(reopened.folders, all: true)
        precondition(reopened.selected.count == 20)
        reopened.clearSelected()
        precondition(reopened.folders.isEmpty && reopened.queue.isEmpty && reopened.selected.isEmpty)
        precondition(reopened.results.isEmpty && reopened.checked.isEmpty && !reopened.ready)
        let afterClear = try Data(contentsOf: calls)
        precondition(beforeClear == afterClear && store.stringArray(forKey: "albumPaths") == [])
        for url in batch {
            let unchanged = try Data(contentsOf: url.appendingPathComponent("test.jpg"))
            precondition(unchanged == marker)
        }
        let empty = Controller(defaults: store, base: base, helper: tool)
        precondition(empty.folders.isEmpty && empty.saved && !empty.canUndoRemoval)
        empty.add([extra])
        precondition(empty.folders == [extra] && empty.verified(extra))
        empty.add(list)
        precondition(empty.results.count == 4 && list.allSatisfy(empty.verified))
        print("PASS clear 2 of 20, undo, select all 20, busy guard, no helper calls, empty on restart, reimport")
        let other = work.appendingPathComponent("multi")
        store.set([] as [String], forKey: "albumPaths")
        let multi = Controller(defaults: store, base: other, helper: tool)
        let cable = Phone(device: String(repeating: "a", count: 24))
        let b = Phone(device: String(repeating: "b", count: 24))
        let radio = Phone(device: cable.device, wifi: "192.168.1.8")
        multi.add(list)
        multi.keyInput = "k7m2q8"
        await multi.saveKey()
        precondition(multi.ready && multi.phone == cable && multi.connection?.available == 7500000000)
        let jobA = multi.job(list[0])
        let low = work.appendingPathComponent("low")
        try Data().write(to: low)
        func transmissions() throws -> [String] {
            try String(contentsOf: calls, encoding: .utf8).components(separatedBy: "\n").filter { $0 == "usb" || $0 == "wifi" }
        }
        let original = try transmissions()
        await multi.start()
        let required = try String(contentsOf: work.appendingPathComponent("requirement"), encoding: .utf8)
        let blocked = try transmissions()
        precondition(multi.capacityWarning != nil && required == "67112864\n" && original == blocked)
        try fm.removeItem(at: low)
        multi.discover(cables: [b], radios: [])
        precondition(!multi.saved && !multi.ready && multi.selected.isEmpty && multi.job(list[0]).path != jobA.path)
        multi.keyInput = "K7M2Q8"
        await multi.saveKey()
        precondition(multi.connection != nil && multi.saved && multi.knownIDs.count == 2 && multi.results.isEmpty)
        multi.discover(cables: [], radios: [radio])
        await multi.checkConnection()
        precondition(multi.saved && multi.job(list[0]).path == jobA.path && multi.connection?.transport == "wifi")
        multi.select(list, all: true)
        await multi.start()
        let wireless = try transmissions()
        precondition(wireless == original + ["wifi","wifi","wifi"] && multi.results.count == 3 && list.allSatisfy(multi.verified))
        multi.discover(cables: [cable], radios: [radio])
        await multi.checkConnection()
        precondition(multi.phones == [cable] && multi.connection?.transport == "usb")
        multi.discover(cables: [], radios: [radio])
        multi.discover(cables: [b], radios: [radio])
        await multi.checkConnection()
        precondition(multi.phone == b && multi.saved && multi.results.isEmpty && multi.selected.isEmpty)
        multi.chooseDevice(cable.device)
        multi.discover(cables: [b], radios: [radio])
        await multi.checkConnection()
        precondition(multi.phone == radio && multi.results.count == 3)
        let lost = work.appendingPathComponent("lost")
        try Data().write(to: lost)
        await multi.checkConnection()
        precondition(multi.connection == nil && !multi.ready)
        try fm.removeItem(at: lost)
        let restart = Controller(defaults: store, base: other, helper: tool)
        await restart.checkConnection()
        precondition(restart.saved && restart.connection?.transport == "usb" && restart.knownIDs.count == 2)
        let old = work.appendingPathComponent("legacy")
        let legacy = DeviceProfiles(root: old)
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        try cable.device.write(to: legacy.legacy, atomically: true, encoding: .utf8)
        let upgrade = Controller(defaults: store, base: old, helper: tool)
        upgrade.discover(cables: [b], radios: [])
        await upgrade.checkConnection()
        precondition(!upgrade.saved && fm.fileExists(atPath: legacy.legacy.path))
        upgrade.discover(cables: [cable], radios: [])
        await upgrade.checkConnection()
        precondition(upgrade.saved && upgrade.connection != nil && !fm.fileExists(atPath: legacy.legacy.path))
        print("PASS multi-device isolation, wired priority, remembered keys, offline recovery, authenticated migration, Wi-Fi and blocked batch")
        let wirelessOnly = work.appendingPathComponent("radio-only")
        let saved = DeviceProfiles(root: wirelessOnly)
        try saved.prepare(cable.device)
        try "stale".write(to: saved.key(cable.device), atomically: true, encoding: .utf8)
        let testKey = "00112233445566778899aabbccddeeff"
        let tempKey = work.appendingPathComponent("temp-pairing")
        try testKey.write(to: tempKey, atomically: true, encoding: .utf8)
        let token = String(DeviceProfiles.serviceName(file: tempKey)!.suffix(24))
        try saved.prepare(token)
        try fm.moveItem(at: tempKey, to: saved.key(token))
        try Data().write(to: work.appendingPathComponent("rekey"))
        let linked = Controller(defaults: store, base: wirelessOnly, helper: tool)
        precondition(linked.phone == cable)
        await linked.checkConnection()
        precondition(linked.phone?.device == token && linked.phone?.endpoint == cable.device)
        precondition(linked.connection?.transport == "usb" && linked.knownIDs == [token])
        let linkedAgain = Controller(defaults: store, base: wirelessOnly, helper: tool)
        await linkedAgain.checkConnection()
        precondition(linkedAgain.phone?.device == token && linkedAgain.connection != nil)
        let originalJob = linkedAgain.job(list[0])
        linkedAgain.discover(cables: [], radios: [Phone(device:token, wifi:"192.168.1.8")])
        precondition(linkedAgain.job(list[0]).path == originalJob.path)
        try fm.removeItem(at: work.appendingPathComponent("rekey"))
        print("PASS wireless enrollment after stale USB key, authenticated USB alias, restart, same job path")
        let twice = DeviceProfiles(root: work.appendingPathComponent("two-profiles"))
        for id in [token, cable.device] {
            try twice.prepare(id)
            try testKey.write(to: twice.key(id), atomically: true, encoding: .utf8)
        }
        let fixture = String(repeating:"d",count:64)
        try fm.createDirectory(at: twice.home(token).appendingPathComponent(fixture), withIntermediateDirectories:true)
        precondition(twice.preferred(token) == cable.device)
        precondition(twice.jobRoot(cable.device, folderID:fixture) == twice.home(token))
        try fm.createDirectory(at: twice.home(cable.device).appendingPathComponent(fixture), withIntermediateDirectories:true)
        precondition(twice.jobRoot(cable.device, folderID:fixture) == twice.home(cable.device))
        precondition(fm.fileExists(atPath: twice.home(token).appendingPathComponent(fixture).path))
        store.set(token, forKey:"lastPairedPhone")
        let compact = Controller(defaults: store, base: twice.root, helper: tool)
        precondition(compact.knownIDs == [cable.device] && compact.phone == cable)
        print("PASS duplicate 0.8.1 USB/Wi-Fi profiles display once and preserve both histories")
        if CommandLine.arguments.count > 1 {
            try draw(m, to: URL(fileURLWithPath: CommandLine.arguments[1]))
        }
    }

    @MainActor
    static func draw(_ model: Controller, to destination: URL) throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.appearance = NSAppearance(named: .aqua)
        model.folders = ["京都 · 秋日","湖边散步","家庭相册","沿海公路","春日花园","周末随拍"].map {
            URL(fileURLWithPath: "/照片/旅行与生活/" + $0, isDirectory: true)
        }
        model.connection = ReceiverInfo(model: "iPhone 18 Pro", system: "27.3.1", transport: "usb", capacity: "ok", available: 78500000000)
        model.connectionHint = "已连接"
        model.selected = []
        model.results = [:]
        for (i, folder) in model.folders.enumerated() {
            if i < 3 {
                let n = [128,36,254][i]
                model.results[folder] = Counts(verified:n, failed:0, pending:0, total:n, completedCommand:"test")
            }
        }
        model.select(Array(model.folders.suffix(3)), all: true)
        model.results[model.folders[2]] = Counts(verified: 252, failed: 2, pending: 0, total: 254, completedCommand: "test")
        if let icon = NSImage(contentsOfFile: ".local/AppIcon.iconset/icon_128x128.png") {
            app.applicationIconImage = icon
        }
        model.checked = Set(model.folders.prefix(3))
        let content = MainPanel(m: model).frame(width: 974, height: 601)
            .environment(\.colorScheme, .light)
        let view = NSHostingView(rootView: content)
        view.frame = NSRect(x: 0, y: 0, width: 974, height: 601)
        view.layoutSubtreeIfNeeded()
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1948, pixelsHigh: 1202,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = view.frame.size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: destination)
    }
}
