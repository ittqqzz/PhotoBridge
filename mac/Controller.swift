import AppKit
import CryptoKit
import SwiftUI

struct Counts: Decodable {
    let verified, failed, pending, total: Int
    let completedCommand: String?
    var reasons: [String: Int]? = nil
    var candidateBytes: Int64? = nil
    var reused: Int? = nil
    var pendingBytes: Int64? = nil
    var largestPending: Int64? = nil
    var finished: Bool { completedCommand != nil && pending == 0 }
}



@MainActor
final class Controller: ObservableObject {
    @Published var folders: [URL] = []
    @Published var selected: Set<URL> = []
    @Published var notice = "导入一个或多个文件夹，勾选后再开始同步。"
    @Published var phones: [Phone] = []
    @Published var busy = false
    @Published var pairing = false
    @Published var results: [URL: Counts] = [:]
    @Published var needsReset: Set<URL> = []
    @Published var checked: Set<URL> = []
    @Published var waiting: Set<URL> = []
    @Published var deviceID: String?
    @Published var connection: ReceiverInfo?
    @Published var connectionHint = "未连接"
    @Published var capacityWarning: String?
    @Published var knownIDs = [String]()
    private var aliases = [String:String]()
    private var checking = false
    private var scanning = false
    private var connectionEpoch = 0
    private let wireless = WirelessDiscovery()
    var phone: Phone? { phones.first { $0.device == deviceID } }
    var saved: Bool { deviceID.map(profiles.known) == true }
    var canPair: Bool { phone?.transport == "usb" && !busy }
    var availableDevices: [String] { phones.map(\.device) + knownIDs.filter { id in !phones.contains { $0.device == id } } }
    var currentName: String { connection?.model ?? deviceID.flatMap { defaults.string(forKey: "model." + $0) } ?? "iPhone" }
    var selectedLabel: String { phone?.label ?? "离线" }
    func label(_ id: String) -> String {
        let name = defaults.string(forKey: "model." + id) ?? "iPhone"
        let route = phones.first(where: { $0.device == id })?.label ?? "离线"
        return name + " · " + id.suffix(4).uppercased() + " · " + route
    }
    private var profiles: DeviceProfiles { DeviceProfiles(root: home) }
    private func reloadProfiles() {
        let devices = profiles.devices.filter { profiles.preferred($0) == $0 }
        aliases = [:]
        for id in devices {
            if let physical = profiles.cableID(for: id), devices.filter({ profiles.cableID(for: $0) == physical }).count == 1 {
                aliases[physical] = id
            }
        }
        knownIDs = devices.filter { aliases[$0] == nil }
        #if !PREVIEW_APP
        wireless.configure(profiles)
        #endif
    }
    @Published var pairingWireless = false
    @Published var wifiHost = ""
    @Published var pairNew = false
    @Published var nearby: [Phone] = []
    @Published var comparison: String?
    @Published var permissionHint = ""
    private var directRadio: Phone?
    var host: String { wifiHost.trimmingCharacters(in: .whitespacesAndNewlines) }
    var validHost: Bool {
        var parsed = in_addr()
        return inet_pton(AF_INET, host, &parsed) == 1
    }
    var connectingKnown: Bool { pairingWireless && !pairNew && saved }
    func presentConnection() {
        guard !busy else { return }
        pairingWireless = phone?.wifi != nil || phone == nil
        pairNew = !saved
        wifiHost = phone?.wifi ?? directRadio?.wifi ?? ""
        editingKey = true
        updateBrowser()
    }
    func updateBrowser() {
        #if !PREVIEW_APP
        wireless.includeNew(editingKey && pairingWireless)
        nearby = wireless.nearby
        if wifiHost.isEmpty, pairingWireless, let known = wireless.phones.first(where: { $0.device == deviceID }) {
            wifiHost = known.wifi ?? ""
        }
        permissionHint = wireless.unavailable ? "无法访问本地网络，请检查系统权限。" :
            (nearby.isEmpty ? "正在查找附近的 iPhone，可直接输入手机 IP 地址。" : "请选择手机，或输入 IP 地址。")
        #endif
    }
    func restartBrowser() {
        wireless.restart()
        updateBrowser()
    }
    func closeConnection() {
        keyInput = ""
        pairingError = nil
        comparison = nil
        wireless.includeNew(false)
        poll()
    }
    @Published var keyInput = ""
    @Published var editingKey = false
    @Published var pairingError: String?
    @Published var elapsed: TimeInterval = 0
    @Published var current: URL?
    @Published var progressText = ""
    @Published var sendingSpeed: Double?
    @Published var albumExportProgress: AlbumExportProgress?
    private var latestPulse = -Double.infinity

    struct Pulse: Decodable {
        let speed: Double
        let available: Int64?
    }

    func receivePulse(_ pulse: Pulse) {
        guard busy, !scanning, !stopping, let target = phone else { return }
        latestPulse = ProcessInfo.processInfo.systemUptime
        sendingSpeed = pulse.speed
        if connection == nil, let previous = sendingInfo { applyInfo(previous, target) }
        if let free = pulse.available, free >= 0, connection?.available != nil {
            connection?.available = free
        }
    }
    private var sendingInfo: ReceiverInfo?
    func expireSpeed() {
        if sendingSpeed != nil && ProcessInfo.processInfo.systemUptime - latestPulse > 2 { sendingSpeed = 0 }
        if albumExportProgress?.speed != 0 && ProcessInfo.processInfo.systemUptime - latestPulse > 2 {
            albumExportProgress?.speed = 0
        }
    }

    var failedFolders: [URL] { folders.filter { (results[$0]?.failed ?? 0) > 0 } }
    var failureCount: Int { failedFolders.reduce(0) { $0 + (results[$1]?.failed ?? 0) } }
    var canRetry: Bool { saved && !editingKey && !busy && connection != nil && phone != nil }
    func failures(_ folder: URL) -> [FailedImage] {
        guard let report = read(FailureReport.self, ["report","--paths","--job",job(folder).path]) else { return [] }
        return report.items.compactMap { FailedImage(folder: folder, entry: $0) }
    }
    // Only the most recent list change can be undone. No source files,
    // receiver state or task directories are part of this operation.
    private struct Removal {
        let order: [URL]
        let selection, checked, waiting, needsReset: Set<URL>
        let counts: [URL: Counts]
    }
    @Published private var lastRemoval: Removal?
    var canUndoRemoval: Bool { lastRemoval != nil && !busy }

    private var worker: Process?
    private var monitoring: Task<Void, Never>?
    private(set) var phoneExportRunning = false
    private var stopping = false
    private var started = Date()
    private let tool: URL
    private let home: URL
    private let defaults: UserDefaults

    private let protectedParent: String?

    init(defaults: UserDefaults = .standard, base: URL? = nil, helper: URL? = nil) {
        self.defaults = defaults
        tool = helper ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/photobridge")
        home = base ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PhotoBridge/Manual", isDirectory: true)
        let path = defaults.string(forKey: "lastParent")
        protectedParent = path.map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path }
        do {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            reloadProfiles()
            // Only the old builds used this exact label for iPhone19,2.
            // Correct the cached offline name once, before receiving new data.
            if !defaults.bool(forKey: "didUpdateModelNames082") {
                for id in profiles.devices where defaults.string(forKey:"model." + id) == "iPhone 18 Pro Max" {
                    defaults.set("iPhone 18 Pro", forKey:"model." + id)
                }
                defaults.set(true, forKey:"didUpdateModelNames082")
            }
            if let last = defaults.string(forKey: "lastPairedPhone"), profiles.known(last) { deviceID = aliases[last] ?? profiles.preferred(last) }
            if let paths = defaults.stringArray(forKey: "albumPaths") {
                folders = paths.filter { $0 != protectedParent }.map { URL(fileURLWithPath: $0, isDirectory: true) }
            } else if let path = protectedParent, path != "/" {
                let children = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path),
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
                add(children.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }, select: false)
            }
            refresh()
            if folders.count > 0 { notice = "" }
        } catch { notice = "无法读取旧目录或创建任务目录，请检查访问权限。" }
    }

    func job(_ folder: URL) -> URL {
        let hash = SHA256.hash(data: Data(folder.path.utf8)).map { String(format: "%02x", $0) }.joined()
        return profiles.jobRoot(deviceID, folderID: hash).appendingPathComponent(hash)
    }

    func allowed(_ url: URL) -> Bool {
        guard url.isFileURL, url.path != "/", url.standardizedFileURL.path != protectedParent,
              url.resolvingSymlinksInPath().path == url.standardizedFileURL.path,
              let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        else { return false }
        return info.isDirectory == true && info.isSymbolicLink != true
    }

    func select(_ urls: [URL], all: Bool) {
        guard !busy else { return }
        lastRemoval = nil
        if all { selected.formUnion(urls.filter(folders.contains)) } else { selected.subtract(urls) }
        notice = selected.contains(where: verified) ? "已同步过的目录也会检查新图片。" : ""
    }

    func needsAttention(_ folder: URL) -> Bool {
        if needsReset.contains(folder) { return true }
        guard let status = results[folder] else { return false }
        return status.failed > 0 || (checked.contains(folder) && status.pending > 0)
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.title = "选择用作相簿的文件夹"
        panel.message = "按住 Command 键可多选。每个文件夹对应一个同名相簿。"
        panel.prompt = "导入文件夹"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        if panel.runModal() == .OK { add(panel.urls) }
    }

    func add(_ urls: [URL], select: Bool = true) {
        guard !busy else { return }
        lastRemoval = nil
        var accepted = 0
        for url in urls where allowed(url) {
            let folder = URL(fileURLWithPath: url.standardizedFileURL.path, isDirectory: true)
            if !folders.contains(folder) { folders.append(folder) }
            if select { selected.insert(folder) }
            update(folder)
            accepted += 1
        }
        defaults.set(folders.map(\.path), forKey: "albumPaths")
        if select {
            notice = accepted == urls.count ? "已加入列表，尚未开始同步。" : "已跳过测试父目录、非文件夹、软链接或不可访问的目录。"
        }
    }

    func remove(_ url: URL) {
        removeFromList([url])
    }

    func clearSelected() {
        removeFromList(selected)
    }

    private func removeFromList(_ urls: Set<URL>) {
        guard !busy, !editingKey else { return }
        let targets = urls.intersection(folders)
        guard !targets.isEmpty else { return }
        lastRemoval = Removal(order: folders, selection: selected, checked: checked, waiting: waiting,
                              needsReset: needsReset, counts: results.filter { targets.contains($0.key) })
        folders.removeAll { targets.contains($0) }
        selected.subtract(targets)
        results = results.filter { !targets.contains($0.key) }
        checked.subtract(targets)
        needsReset.subtract(targets)
        waiting.subtract(targets)
        // Persist [] explicitly so the legacy parent does not repopulate an empty list.
        defaults.set(folders.map(\.path), forKey: "albumPaths")
        notice = "已从列表移除 \(targets.count) 个文件夹。原件、相簿和记录均保留。"
    }

    func discardRemovalUndo() { lastRemoval = nil }

    func undoRemoval() {
        guard !busy, !editingKey, let prior = lastRemoval else { return }
        lastRemoval = nil
        folders = prior.order
        selected = prior.selection
        checked = prior.checked
        waiting = prior.waiting
        needsReset = prior.needsReset
        results.merge(prior.counts) { current, _ in current }
        defaults.set(folders.map(\.path), forKey: "albumPaths")
        notice = "已恢复刚才移除的文件夹。"
    }

    func update(_ folder: URL) {
        let dir = job(folder)
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("manifest.json").path)
        else { results[folder] = nil; return }
        results[folder] = read(Counts.self, ["status", "--job", dir.path])
    }

    func refresh() {
        guard !busy else { return }
        for folder in folders { update(folder) }
        poll()
    }

    // Only short metadata commands run here, never scans or transfers.
    private func read<T: Decodable>(_ type: T.Type, _ args: [String]) -> T? {
        let p = Process(), output = Pipe()
        p.executableURL = tool
        p.arguments = args
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return nil }
            return try JSONDecoder().decode(type, from: data)
        } catch { return nil }
    }

    private func mappedCables(_ devices: [Phone]) -> [Phone] {
        devices.map { d in aliases[d.device].map { Phone(device: $0, cable: d.device) } ?? d }
    }

    func startMonitoring() {
        guard monitoring == nil else { return }
        monitoring = Task { [weak self] in
            var seconds = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                expireSpeed()
                seconds += 1
                if seconds.isMultiple(of: 3) { poll() }
            }
        }
    }

    func poll() {
        if !busy && editingKey {
            updateBrowser()
            if !pairingWireless {
                let cables = mappedCables(read([Phone].self, ["usb-devices"]) ?? [])
                let previous = phone
                phones = Phone.merged(cables: cables, wireless: wireless.phones)
                if previous != phone { connection = nil; connectionEpoch += 1 }
                if let cable = cables.first, phone?.transport != "usb" {
                    activate(cable.device)
                }
            }
        }
        if !busy && !editingKey {
            wireless.startIfNeeded()
            let cables = mappedCables(read([Phone].self, ["usb-devices"]) ?? [])
            discover(cables: cables, radios: wireless.phones + [directRadio].compactMap { $0 })
            #if !PREVIEW_APP
            Task { await self.checkConnection() }
            #endif
        }
        if busy {
            #if !PREVIEW_APP
            if scanning {
                Task { await self.checkConnection() }
            } else if !pairing, let target = phone, target.wifi == nil,
                      let devices = read([Phone].self, ["usb-devices"]), !mappedCables(devices).contains(target) {
                connection = nil
                connectionHint = "等待 USB 重连"
            }
            #endif
            elapsed = Date().timeIntervalSince(started)
            if let current { update(current) }
        }
    }

    func discover(cables: [Phone], radios: [Phone]) {
        guard !busy, !editingKey else { return }
        let previous = phone
        let newCable = cables.first { !phones.contains($0) && Phone.valid($0.device) }
        phones = Phone.merged(cables: cables, wireless: radios)
        let choice = (previous == nil || previous?.wifi != nil ? newCable : nil) ?? phone ?? phones.first
        if let choice, choice.device != deviceID { chooseDevice(choice.device) }
        if previous != phone {
            connectionEpoch += 1
            connection = nil
            connectionHint = phone == nil ? "未连接" : (saved ? "正在验证…" : "待配对")
        }
        if phone == nil { connectionHint = wireless.unavailable ? "请检查本地网络权限" : "未连接" }
    }

    func chooseDevice(_ id: String) {
        guard !busy, !editingKey else { return }
        activate(id)
    }

    private func activate(_ id: String) {
        guard id != deviceID, phones.contains(where: { $0.device == id }) else { return }
        if deviceID != nil { selected.removeAll(); notice = "已切换手机，请重新勾选文件夹。" }
        deviceID = id
        checked.removeAll()
        waiting.removeAll()
        needsReset.removeAll()
        lastRemoval = nil
        connectionEpoch += 1
        connection = nil
        connectionHint = saved ? "正在验证…" : "待配对"
        results = [:]
        for folder in folders { update(folder) }
    }

    func checkConnection() async {
        guard let target = phone, !checking, !busy || scanning, !editingKey else { return }
        let previous = profiles.legacy
        let legacy = !saved && target.wifi == nil && FileManager.default.fileExists(atPath: previous.path)
        let candidates = target.wifi == nil && target.cable == nil ? knownIDs.filter {
            $0 != target.device && profiles.cableID(for: $0) == nil && profiles.serviceName($0) == "PhotoBridge-" + $0
        } : []
        guard saved || legacy || !candidates.isEmpty else { connectionHint = "待配对"; return }
        let epoch = connectionEpoch
        checking = true
        defer { checking = false }
        do {
            if saved || legacy {
                do {
                    let value = try await probeReceiver(tool: tool, phone: target,
                        key: legacy ? previous : profiles.key(target.device), required: 0)
                    guard !busy || scanning, !editingKey, phone == target, epoch == connectionEpoch else { return }
                    if legacy {
                        try profiles.migrate(target.device)
                        reloadProfiles()
                    }
                    applyInfo(value, target)
                    return
                } catch DeviceError.pairing where !candidates.isEmpty {
                    // A phone may have reset its key and paired again over Wi-Fi.
                }
            }
            for id in candidates {
                guard !busy, !editingKey, phone == target, epoch == connectionEpoch else { return }
                guard let info = try? await probeReceiver(tool: tool, phone: target, key: profiles.key(id), required: 0) else { continue }
                guard !busy, !editingKey, phone == target, epoch == connectionEpoch else { return }
                try profiles.bind(target.device, to: id)
                reloadProfiles()
                let linked = Phone(device: id, cable: target.device)
                phones = [linked] + phones.filter { $0.device != target.device && $0.device != id }
                activate(id)
                applyInfo(info, linked)
                return
            }
            throw DeviceError.pairing
        } catch {
            guard !busy || scanning, !editingKey, phone == target, epoch == connectionEpoch else { return }
            connection = nil
            switch error {
            case DeviceError.pairing: connectionHint = !saved ? "待配对" : "需重新配对"
            case DeviceError.upgrade: connectionHint = "请升级手机端至 0.9"
            default: connectionHint = "等待接收端"
            }
        }
    }

    private func applyInfo(_ info: ReceiverInfo, _ target: Phone) {
        connection = info
        connectionHint = "已连接"
        if defaults.string(forKey: "model." + target.device) != info.model {
            defaults.set(info.model, forKey: "model." + target.device)
        }
        if defaults.string(forKey: "lastPairedPhone") != target.device {
            defaults.set(target.device, forKey: "lastPairedPhone")
        }
    }

    var cleanKey: String { keyInput.filter { !$0.isWhitespace && $0 != "-" }.uppercased() }
    var validKey: Bool {
        cleanKey.count == 6 && cleanKey.allSatisfy { "ABCDEFGHJKLMNPQRSTUVWXYZ23456789".contains($0) }
    }

    func saveWireless() async {
        guard !busy, validHost, connectingKnown || validKey else { return }
        let reuse = connectingKnown
        let address = host
        let next = home.appendingPathComponent(UUID().uuidString + ".key")
        let confirmation = next.appendingPathExtension("confirm")
        let input = Data((cleanKey + "\n").utf8)
        keyInput = ""
        connectionEpoch += 1
        pairingError = nil
        busy = true
        pairing = true
        stopping = false
        let observer = Task { @MainActor in
            while !Task.isCancelled {
                if let check = try? String(contentsOf: confirmation, encoding: .utf8),
                   check.count == 6 && check.allSatisfy(\.isHexDigit) {
                    comparison = check
                    break
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer {
            observer.cancel()
            comparison = nil
            busy = false
            pairing = false
            try? FileManager.default.removeItem(at: next)
            try? FileManager.default.removeItem(at: confirmation)
        }
        do {
            let id: String
            if reuse, let existing = deviceID {
                id = existing
            } else {
                _ = try await run(["enroll","--wifi",address,"--key",next.path], input: input)
                guard let token = DeviceProfiles.serviceName(file: next) else { throw DeviceError.pairing }
                id = knownIDs.first { profiles.serviceName($0) == token } ?? String(token.suffix(24))
                try profiles.prepare(id)
                if !profiles.known(id) {
                    try FileManager.default.moveItem(at: next, to: profiles.key(id))
                }
                reloadProfiles()
            }
            let target = Phone(device: id, wifi: address)
            let info = try await probeReceiver(tool: tool, phone: target, key: profiles.key(id), required: 0)
            guard !stopping else { throw CancellationError() }
            directRadio = target
            phones = [target] + phones.filter { $0.device != id }
            activate(id)
            applyInfo(info, target)
            editingKey = false
            notice = "已通过无线连接。请选择要同步的文件夹。"
        } catch is CancellationError { pairingError = "已取消。" }
        catch { pairingError = error.localizedDescription }
    }

    func saveKey() async {
        if pairingWireless { await saveWireless(); return }
        guard let target = phone, canPair, validKey else { return }
        connectionEpoch += 1
        let key = profiles.key(target.device)
        lastRemoval = nil
        let next = home.appendingPathComponent(UUID().uuidString + ".key")
        let input = Data((cleanKey + "\n").utf8)
        keyInput = ""
        busy = true
        pairingError = nil
        pairing = true
        stopping = false
        notice = "正在通过 USB 验证配对码…"
        defer {
            busy = false
            pairing = false
            try? FileManager.default.removeItem(at: next)
        }
        do {
            try profiles.prepare(target.device)
            _ = try await run(["enroll", "--device", target.endpoint, "--key", next.path], input: input)
            guard rename(next.path, key.path) == 0 else { pairingError = "密钥保存失败，请重新生成配对码。"; return }
            reloadProfiles()
            editingKey = false
            connection = nil
            connectionHint = "正在验证…"
            if let value = try? await probeReceiver(tool: tool, phone: target, key: key, required: 0) {
                applyInfo(value, target)
            }
            notice = "配对已保存。请选择要同步的文件夹。"
        } catch { pairingError = error.localizedDescription; notice = "配对未完成。" }
    }

    func verified(_ folder: URL) -> Bool {
        guard let counts = results[folder] else { return false }
        return counts.finished && counts.failed == 0 && !needsReset.contains(folder)
    }
    var queue: [URL] { folders.filter { selected.contains($0) } }
    var ready: Bool { saved && !editingKey && !busy && connection != nil && phone != nil && !queue.isEmpty }

    func stop() {
        guard busy, !stopping else { return }
        stopping = true
        if let worker, worker.isRunning { worker.terminate() }
    }

    var canBrowseExportAlbums: Bool { !busy && !editingKey && saved && phone?.transport == "usb" }

    func exportCommand<T: Decodable>(_ type: T.Type, for target: Phone,
                                      selection: Set<String>? = nil, destination: URL? = nil) async throws -> T {
        guard canBrowseExportAlbums, phone == target else { throw DeviceError.offline }
        let input = try selection.map { try JSONEncoder().encode($0.sorted()) }
        let args = destination.map { ["export", "--progress", "--out", $0.path] } ?? ["export-albums"]
        let p = Process(), output = Pipe(), errors = Pipe(), stdin = Pipe()
        p.executableURL = tool
        p.arguments = args + ["--device", target.endpoint, "--key", profiles.key(target.device).path]
        p.standardOutput = output
        p.standardError = errors
        if input != nil { p.standardInput = stdin }
        busy = true
        phoneExportRunning = true
        stopping = false
        worker = p
        connectionEpoch += 1
        albumExportProgress = nil
        defer {
            worker = nil
            busy = false
            phoneExportRunning = false
            albumExportProgress = nil
        }
        try p.run()
        let reader = Task.detached { output.fileHandleForReading.readDataToEndOfFile() }
        let logger = Task.detached { [weak self] in
            var message = ""
            do {
                for try await line in errors.fileHandleForReading.bytes.lines {
                    if line.hasPrefix("PB "),
                       let progress = try? JSONDecoder().decode(AlbumExportProgress.self, from: Data(line.dropFirst(3).utf8)) {
                        await self?.updateAlbumExport(progress)
                    } else {
                        message = String((message + line + "\n").suffix(8192))
                    }
                }
            } catch { message = error.localizedDescription }
            return message
        }
        if let input {
            defer { try? stdin.fileHandleForWriting.close() }
            do { try stdin.fileHandleForWriting.write(contentsOf: input) }
            catch { p.terminate(); throw error }
        }
        let data = await reader.value
        let log = await logger.value
        p.waitUntilExit()
        if p.terminationStatus == 0 { return try JSONDecoder().decode(type, from: data) }
        if stopping { throw CancellationError() }
        if p.terminationStatus == 13 { throw DeviceError.pairing }
        let message = p.terminationStatus == 14 ? "请将 iPhone 端 PhotoBridge 更新到 0.9.2 或以上版本。" :
            (log.components(separatedBy: "photobridge: ").last ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        throw NSError(domain: "PhotoBridgeExport", code: Int(p.terminationStatus),
                      userInfo: [NSLocalizedDescriptionKey: message.isEmpty ? "无法连接 iPhone，请检查 USB 连接。" : message])
    }

    private func updateAlbumExport(_ progress: AlbumExportProgress) {
        latestPulse = ProcessInfo.processInfo.systemUptime
        albumExportProgress = progress
    }

    private func run(_ args: [String], input: Data? = nil) async throws -> String {
        let p = Process(), errors = Pipe()
        p.executableURL = tool
        p.arguments = args
        p.standardError = errors
        let output = args.first == "prepare" ? Pipe() : nil
        if let output { p.standardOutput = output } else { p.standardOutput = FileHandle.nullDevice }
        let pipe = Pipe()
        if input != nil { p.standardInput = pipe }
        worker = p
        defer { worker = nil }
        try p.run()
        if let input {
            try pipe.fileHandleForWriting.write(contentsOf: input)
            try pipe.fileHandleForWriting.close()
        }
        let log = await Task.detached { [weak self] in
            var log = ""
            do {
                for try await line in errors.fileHandleForReading.bytes.lines {
                    if line.hasPrefix("PB "),
                       let pulse = try? JSONDecoder().decode(Pulse.self, from: Data(line.dropFirst(3).utf8)) {
                        await self?.receivePulse(pulse)
                    } else {
                        log = String((log + line + "\n").suffix(8192))
                    }
                }
            } catch { log = "读取发送进度失败" }
            p.waitUntilExit()
            return log
        }.value
        if stopping { throw CancellationError() }
        guard p.terminationStatus == 0 else {
            let message = log.contains("authentication failed") ? "设备配对已失效，请点击「重新配对」。" :
                (log.components(separatedBy: "photobridge: ").last ?? "操作失败")
            throw NSError(domain: "PhotoBridge", code: p.terminationStatus == 12 ? 2 : 1,
                          userInfo: [NSLocalizedDescriptionKey: message.trimmingCharacters(in: .whitespacesAndNewlines)])
        }
        if let output { return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }
        return log
    }

    func start(retry: RetrySelection? = nil) async {
        guard canRetry, let target = phone, let info = connection else { return }
        guard let formats = info.formats, !formats.isEmpty else { notice = DeviceError.upgrade.localizedDescription; return }
        let batch = retry?.folders ?? queue
        guard !batch.isEmpty, batch.allSatisfy(folders.contains) else { return }
        if let retry, retry.device != target.device { notice = "设备已切换，请重新打开失败详情。"; return }
        lastRemoval = nil
        connectionEpoch += 1
        capacityWarning = nil
        var prepared: [URL] = []
        let device = target.device
        let key = profiles.key(device)
        let endpoint = profiles.cableID(for: device) ?? target.endpoint
        var plan = StoragePlan()
        var unchanged = 0
        checked.subtract(batch)
        waiting.formUnion(batch)
        busy = true
        stopping = false
        started = Date()
        elapsed = 0
        scanning = true
        defer { sendingSpeed = nil; sendingInfo = nil; scanning = false; current = nil; progressText = ""; busy = false; refresh() }
        do {
            // Confirm every folder before sending the first byte of any album.
            for (index, folder) in batch.enumerated() {
                guard !stopping else { throw CancellationError() }
                guard allowed(folder) else { notice = "文件夹无法访问，请重新选择。"; return }
                current = folder
                progressText = "检查 \(index + 1)/\(batch.count) · \(folder.lastPathComponent)"
                let dir = job(folder)
                let known = FileManager.default.fileExists(atPath: dir.appendingPathComponent("manifest.json").path)
                var args = ["prepare", "--source", folder.path, "--job", dir.path, "--formats", formats.joined(separator: ",")]
                if let retry {
                    guard known else { notice = "任务已变化，请刷新后重新选择。"; return }
                    notice = "只检查失败项，保留已核验的照片。"
                    args += ["--failed", retry.item ?? "all"]
                } else {
                    notice = "检查第一层图片，保留已有照片。"
                    _ = try await run([known ? "refresh" : "scan", "--source", folder.path,
                                      "--album-parent", folder.deletingLastPathComponent().path,
                                      "--job", dir.path, "--mode", "usb"])
                }
                let output = try await run(args)
                let planned = try JSONDecoder().decode(Counts.self, from: Data(output.utf8))
                update(folder)
                guard let status = results[folder] else { notice = "读取任务失败，本次未同步。"; return }
                if planned.total == 0 && (retry != nil || (status.total > 0 && status.failed == status.total)) {
                    waiting.remove(folder)
                    continue
                }
                prepared.append(folder)
                try plan.add(planned)
            }
            guard !prepared.isEmpty else { notice = "没有可发送的图片，请点失败详情查看原因。"; return }
            current = nil
            scanning = false
            connectionEpoch += 1
            progressText = "正在核对 iPhone 剩余空间"
            let required = try plan.required()
            let info = try await probeReceiver(tool: tool, phone: target, key: key, required: required)
            guard !stopping else { throw CancellationError() }
            applyInfo(info, target)
            guard info.capacity == "ok" else {
                let need = ByteCountFormatter.string(fromByteCount: required, countStyle: .file)
                let free = info.available.map { "，当前可用 " + ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? ""
                let prefix = info.capacity == "low" ? "iPhone 空间不足" : "无法确认 iPhone 剩余空间"
                capacityWarning = prefix + "。本轮预计需要 " + need + free + "。请减少待同步的图片或清理手机存储空间后重试。"
                notice = "空间检查未通过，本轮未传输。"
                return
            }
            sendingInfo = info
            for (index, folder) in prepared.enumerated() {
                guard !stopping else { throw CancellationError() }
                current = folder
                progressText = (retry == nil ? "同步" : "重试") + " \(index + 1)/\(prepared.count) · \(folder.lastPathComponent)"
                let dir = job(folder)
                if verified(folder) { unchanged += 1 }
                sendingSpeed = 0
                notice = ""
                do {
                    _ = try await run([target.transport, "--job", dir.path, "--device", endpoint, "--key", key.path, "--once", "--progress"] + target.route)
                } catch let error as NSError where error.domain == "PhotoBridge" && error.code == 2 {
                    needsReset.insert(folder)
                    waiting.remove(folder)
                    update(folder)
                    continue
                }
                if connection == nil { applyInfo(info, target) }
                waiting.remove(folder)
                needsReset.remove(folder)
                checked.insert(folder)
                update(folder)
            }
            let changed = batch.filter { needsReset.contains($0) }
            if !changed.isEmpty {
                selected = Set(changed)
                notice = "已选中 \(changed.count) 个原相簿或照片已变更的任务。请点「重置任务」后重新同步。"
                return
            }
            if let retry {
                let left = batch.reduce(0) { $0 + (results[$1]?.failed ?? 0) }
                let recovered = max(0, retry.previous - left)
                notice = "已恢复 \(recovered) 项，所选相簿仍有 \(left) 项失败。"
                return
            }
            if unchanged == batch.count && batch.allSatisfy(verified) { notice = "没有新增图片，已核对原相簿。"; return }
            let done = batch.filter(verified).count
            notice = "本轮 \(done)/\(batch.count) 个相簿全部核验通过。" + (done == batch.count ? "" : "请查看未通过的任务报告。")
        } catch is CancellationError { notice = "已停止。下次勾选相同文件夹将继续原任务。" }
        catch {
            if error is DeviceError || error.localizedDescription.contains("无线连接中断") {
                connection = nil
                connectionHint = "等待接收端"
            }
            if error.localizedDescription.contains("存储空间") { capacityWarning = error.localizedDescription }
            notice = (current.map { "「" + $0.lastPathComponent + "」" } ?? "") + error.localizedDescription
        }
    }

    func showLog(_ folder: URL) {
        let path = job(folder).appendingPathComponent("events.jsonl")
        guard FileManager.default.fileExists(atPath: path.path) else {
            notice = "此任务早于日志功能。仍可查看已有核验报告。"; return
        }
        NSWorkspace.shared.activateFileViewerSelecting([path])
    }

    func showReport(_ folder: URL) {
        guard !busy, results[folder] != nil else { return }
        let job = job(folder)
        let p = Process()
        p.executableURL = tool
        p.arguments = ["report", "--job", job.path]
        let result = job.appendingPathComponent("report.json")
        let temp = job.appendingPathComponent(UUID().uuidString + ".tmp")
        defer { try? FileManager.default.removeItem(at: temp) }
        do {
            FileManager.default.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600])
            let output = try FileHandle(forWritingTo: temp)
            defer { try? output.close() }
            p.standardOutput = output
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0, rename(temp.path, result.path) == 0 else { notice = "生成报告失败。"; return }
            NSWorkspace.shared.activateFileViewerSelecting([result])
        } catch { notice = "无法写入报告。" }
    }
}
