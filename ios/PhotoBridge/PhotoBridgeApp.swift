import Photos
import SwiftUI
import CryptoKit

@main
struct PhotoBridgeApp: App {
    var body: some Scene {
        WindowGroup { ReceiverView() }
    }
}

private enum ConnectionPhase: Equatable {
    case waiting, paused, disconnected, connected(LinkKind), receiving(LinkKind), exporting
    var kind: LinkKind? {
        switch self {
        case .connected(let k), .receiving(let k): return k
        case .exporting: return .usb
        default: return nil
        }
    }
    var title: String {
        switch self {
        case .waiting: return "等待 Mac 连接"
        case .paused: return "接收已暂停"
        case .disconnected: return "与 Mac 的连接已断开"
        case .connected(let via): return "已连接 Mac · " + via.label
        case .receiving(let via): return "正在接收 · " + via.label
        case .exporting: return "正在导出 · USB"
        }
    }
}

@MainActor
private final class ConnectionDisplay: ObservableObject {
    @Published var state: ConnectionPhase = .waiting
    @Published var wifiWarning: String?
    @Published var speed = 0.0
    @Published var importing = false
    private var sampling: Task<Void, Never>?
    func measure(_ meter: PayloadMeter?) {
        sampling?.cancel()
        speed = 0
        guard let meter else { return }
        sampling = Task { [weak self] in
            var start = ProcessInfo.processInfo.systemUptime
            var bytes = meter.snapshot()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                let now = ProcessInfo.processInfo.systemUptime
                let total = meter.snapshot()
                self?.speed = Double(total - bytes) / max(0.001, now - start) / 1_000_000
                bytes = total
                start = now
            }
        }
    }
    private var timeout: Task<Void, Never>?
    func set(_ next: ConnectionPhase) {
        timeout?.cancel()
        state = next
        switch next {
        case .receiving, .exporting: break
        default: measure(nil)
        }
        if case .connected = next {
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(11)) } catch { return }
                self?.state = .disconnected
            }
        }
    }
}

private struct ReceiverView: View {
    @State private var message = "等待 Mac 发送"
    @State private var count = 0
    @State private var total = 0
    @State private var running = true
    @AppStorage("wirelessEnabled") private var wireless = false
    @AppStorage("shareFreeSpace") private var shareSpace = false
    @State private var settings = false
    @State private var requestingExportAccess = false
    @State private var restartWireless = false
    @State private var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    private var accessText: String {
        switch authorization {
        case .authorized: return "完整访问"
        case .limited: return "仅部分照片"
        case .notDetermined: return "尚未申请"
        case .denied: return "未允许"
        case .restricted: return "系统限制"
        @unknown default: return "待检查"
        }
    }
    @StateObject private var display = ConnectionDisplay()
    @StateObject private var exportAccess = AlbumExportAccess()
    private var useWireless: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--test-wifi") { return true }
        #endif
        return wireless
    }
    @State private var secret = Data()
    @StateObject private var pairing = PairingWindow.shared
    @State private var resetting = false
    @Environment(\.scenePhase) private var phase
    private var keepScreenAwake: Bool {
        running && phase == .active && (exportAccess.allowed || display.importing)
    }

    private var usb: Bool {
        #if targetEnvironment(simulator)
        ProcessInfo.processInfo.arguments.contains("--test-usb")
        #else
        true
        #endif
    }

    private func pairingKey(reset: Bool = false) throws -> Data {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        var path = base.appendingPathComponent("usb.key")
        if reset || !FileManager.default.fileExists(atPath: path.path) {
            let key = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
            try key.write(to: path, options: [.atomic, .completeFileProtection])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try path.setResourceValues(values)
        }
        let key = try Data(contentsOf: path)
        guard key.count == 16 else { throw Failure.storage }
        return key
    }

    @State private var reports: [ReceiveReport] = []
    @State private var showPairing = false
    private var photos: Int { reports.reduce(0) { $0 + $1.verified - ($1.reused ?? 0) } }
    private var bytes: Int64 { reports.reduce(0) { $0 + $1.bytes } }

    private func loadHistory() async {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let rows = await Task.detached(priority: .utility) {
            ReceiveReport.history(in: base) { id in
                guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return nil }
                return PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject?.localizedTitle
            }
        }.value
        if !Task.isCancelled { reports = rows }
    }

    private func metric(_ number: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(number).font(.system(size: 30, weight: .semibold, design: .rounded))
                .monospacedDigit().minimumScaleFactor(0.6).lineLimit(1)
            Text(label).font(.subheadline).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }

    private func legend(_ text: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var summary: some View {
        let failed = reports.reduce(0) { $0 + $1.failed }
        let pending = reports.reduce(0) { $0 + $1.pending }
        let total = photos + failed + pending
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                metric(photos.formatted(), "已收照片")
                metric(Set(reports.map { $0.collection ?? $0.id }).count.formatted(), "相簿")
                metric(formatBytes(bytes), "已收大小")
            }
            if total > 0 {
                GeometryReader { geo in
                    HStack(spacing: 0) {
                        Color.accentColor.frame(width: geo.size.width * CGFloat(photos) / CGFloat(total))
                        Color.orange.frame(width: geo.size.width * CGFloat(failed) / CGFloat(total))
                        Color.secondary.opacity(0.28)
                    }.clipShape(Capsule())
                }.frame(height: 7).padding(.top, 22).accessibilityHidden(true)
                HStack(spacing: 18) {
                    legend("已核验 \(photos)", .accentColor)
                    legend("失败 \(failed)", .orange)
                    legend("待核对 \(pending)", .secondary.opacity(0.5))
                }.padding(.top, 12)
            }
        }
    }

    private var history: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("接收报告").font(.largeTitle.bold()).padding(.top, 10)
                summary.padding(.top, 24)
                Text("历史传输记录").font(.title3.bold()).padding(.top, 35).padding(.bottom, 12)
                Divider()
                if reports.isEmpty {
                    ContentUnavailableView("暂无记录", systemImage: "photo.on.rectangle",
                        description: Text("打开 Mac 端「连接 iPhone」，选择无线或 USB。"))
                        .padding(.top, 40)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(reports) { row in
                            NavigationLink { ReportDetail(row: row) } label: {
                                HStack(spacing: 13) {
                                    Image(systemName: "folder.fill").font(.title).foregroundStyle(Color(red: 0.15, green: 0.62, blue: 0.96))
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(row.title).font(.body.weight(.medium)).lineLimit(1)
                                        Text("新增 \(row.verified - (row.reused ?? 0)) 张  ·  \(formatBytes(row.bytes))  ·  \(row.date.formatted(.dateTime.month(.twoDigits).day(.twoDigits)))")
                                            .font(.subheadline).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(row.status).font(.subheadline)
                                        .foregroundStyle(row.clean ? Color(red: 0.08, green: 0.57, blue: 0.36) : Color.orange)
                                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                                }.padding(.vertical, 16).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                            Divider().padding(.leading, 48)
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 24)
        }
    }

    private var footer: some View {
        VStack(spacing: 10) {
            if total > 0 {
                ProgressView(value: Double(count), total: Double(total))
                Text("\(count) / \(total)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                let state = running ? display.state : .paused
                Image(systemName: state.kind?.symbol ?? (running ? "desktopcomputer" : "pause.circle"))
                    .font(.title3).foregroundStyle(state.kind == nil ? Color.secondary : Color.accentColor)
                VStack(alignment: .leading, spacing: 4) {
                    if state == .exporting {
                        Text(message).font(.subheadline.weight(.semibold)).lineLimit(2)
                        Text("导出速度：" + String(format: "%.2f MB/s", display.speed))
                            .font(.subheadline.monospacedDigit())
                    } else if case .receiving(let channel) = state, total > 0 {
                        Text(message).font(.subheadline.weight(.semibold)).lineLimit(2)
                        Text("接收速度：" + String(format: "%.2f MB/s", display.speed))
                            .font(.subheadline.monospacedDigit())
                        Text("连接模式：" + (channel == .usb ? "USB" : "无线")).font(.subheadline)
                    } else if state == .disconnected && exportAccess.allowed {
                        Text("等待 Mac 开始或继续导出").font(.subheadline.weight(.semibold))
                    } else {
                        Text(state.title).font(.subheadline.weight(.semibold))
                    }
                    if running && state != .exporting && !(total > 0 && state.kind != nil) {
                        if useWireless, state.kind == nil, let ip = LAN.address {
                            Text("无线地址 " + ip).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Text(message == "等待 Mac 发送" && state.kind == nil
                             ? (useWireless ? "使用数据线或同一局域网" : "接入数据线，或在连接设置中开启无线")
                             : message).font(.footnote).foregroundStyle(.secondary).lineLimit(3)
                    }
                }
                Spacer()
                Button(running ? "暂停" : "继续") {
                    pairing.close()
                    exportAccess.allowed = false
                    if display.state == .exporting { count = 0; total = 0 }
                    running.toggle()
                    display.set(running ? .waiting : .paused)
                    if running { message = "等待 Mac 发送" }
                }.buttonStyle(.bordered)
            }
        }.padding(.horizontal, 22).padding(.vertical, 14).background(.bar)
    }

    private func setExportAccess(_ allowed: Bool) {
        if !allowed {
            exportAccess.allowed = false
            message = "等待 Mac 发送"
            return
        }
        guard running, !requestingExportAccess else { return }
        func apply(_ status: PHAuthorizationStatus) {
            authorization = status
            exportAccess.allowed = status == .authorized && running
            message = exportAccess.allowed ? "屏幕将保持亮起，请在 Mac 上开始导出" : "请在设置中授予照片完整访问权限"
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("--test-authorization") {
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                try? docs.appendingPathComponent("authorized.json").save(exportAccess.allowed)
            }
            #endif
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status != .notDetermined {
            apply(status)
            return
        }
        requestingExportAccess = true
        Task {
            defer { requestingExportAccess = false }
            apply(await PHPhotoLibrary.requestAuthorization(for: .readWrite))
        }
    }

    var body: some View {
        NavigationStack {
            history
                .navigationTitle("PhotoBridge")
                .navigationBarTitleDisplayMode(.inline)
                .safeAreaInset(edge: .bottom) { footer }
                .toolbar {
                    if usb {
                        ToolbarItem(placement: .topBarLeading) {
                            Button { settings = true } label: {
                                Label("连接设置", systemImage: "slider.horizontal.3")
                            }.disabled(total > 0 || display.state == .exporting)
                                .accessibilityIdentifier("connectionSettings")
                        }
                    }
                    if usb && running {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("配对") { pairing.show(); showPairing = true }
                                .disabled(secret.isEmpty || total > 0 || display.state == .exporting)
                        }
                    }
                    if usb && !running {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("重置配对", role: .destructive) { resetting = true }
                        }
                    }
                }
        }
        .sheet(isPresented: $settings) {
            NavigationStack {
                Form {
                    Section {
                        Toggle("允许导出", isOn: Binding(get: { exportAccess.allowed }, set: setExportAccess))
                            .disabled(!running || requestingExportAccess || display.state == .exporting)
                            .accessibilityIdentifier("allowAlbumExport")
                    } header: {
                        Text("导出到 Mac")
                    } footer: {
                        Text("需要照片完整访问权限。开启后，PhotoBridge 在前台时保持屏幕亮起。")
                    }
                    Section {
                        Label(display.state.title, systemImage: display.state.kind?.symbol ?? "desktopcomputer")
                        Toggle("允许无线连接", isOn: $wireless)
                        if wireless {
                            if let address = LAN.address {
                                LabeledContent("手机 IP 地址", value: address).textSelection(.enabled)
                            } else { Text("请先连接 Wi-Fi").foregroundStyle(.orange) }
                            if let warning = display.wifiWarning {
                                Text(warning).foregroundStyle(.orange)
                            } else if running {
                                Label("无线服务已就绪", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                            }
                            Button("重新启动无线服务") { restartWireless.toggle() }.disabled(!running)
                        }
                    } footer: {
                        Text("无线配对和接收需要同一局域网。请允许本地网络访问，保持此应用在前台。")
                    }
                    Section {
                        Toggle("在已配对的 Mac 上显示可用空间", isOn: $shareSpace)
                    } footer: {
                        Text("开启后，允许将本机可用存储空间发送到你自己的 Mac 用于显示。关闭时仍在本机检查空间是否充足。")
                    }
                    Section {
                        LabeledContent("照片权限", value: accessText)
                        if authorization == .notDetermined {
                            Button("申请照片完整访问权限") {
                                Task { authorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
                            }
                        }
                        Button("打开系统设置") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    } header: { Text("系统权限") } footer: {
                        Text("无线连接需要本地网络权限。核验原件需要照片完整访问权限。可以在系统设置中修改授权。")
                    }
                }.navigationTitle("连接设置").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("完成") { settings = false } }
            }.presentationDetents([.large])
                .onAppear { authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite) }
        }
        .sheet(isPresented: $showPairing, onDismiss: { pairing.close() }) {
            VStack(spacing: 20) {
                Text("与 Mac 配对").font(.title2.bold())
                if let check = pairing.comparison {
                    Text("核对无线配对请求").font(.headline)
                    Text(check).font(.system(size: 40, weight: .medium, design: .monospaced)).privacySensitive()
                    Text("仅在 Mac 显示相同核对码时允许。")
                    HStack {
                        Button("拒绝", role: .destructive) { pairing.approve(false) }
                        Button("一致，允许配对") { pairing.approve(true) }.buttonStyle(.borderedProminent)
                    }
                } else if let code = pairing.code {
                    Text(code).font(.system(size: 42, weight: .medium, design: .monospaced))
                        .tracking(6).privacySensitive()
                    Text("在 Mac 上输入，3 分钟内有效。").foregroundStyle(.secondary)
                    if wireless, let address = LAN.address {
                        Text("无线 · " + address + " · " + LAN.serviceName(secret).suffix(4).uppercased())
                            .font(.callout.monospacedDigit()).textSelection(.enabled)
                    } else { Text("使用 USB，或在连接设置开启无线。").font(.footnote) }
                } else {
                    Text("配对码已失效。")
                    Button("生成新配对码") { pairing.show() }
                }
                Button("关闭") { showPairing = false }
            }.presentationDetents([.medium])
        }
        .onChange(of: keepScreenAwake, initial: true) { _, awake in
            UIApplication.shared.isIdleTimerDisabled = awake
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("--test-export") {
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                try? docs.appendingPathComponent("screen-awake.json").save(UIApplication.shared.isIdleTimerDisabled)
            }
            #endif
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .onChange(of: phase) { _, phase in
            if phase == .active { authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite) }
            if phase == .background {
                if exportAccess.allowed {
                    count = 0
                    total = 0
                    message = "在连接设置中重新开启「允许导出」，再在 Mac 继续。"
                }
                exportAccess.allowed = false
            }
            if phase != .active { pairing.close(); showPairing = false; display.set(.waiting) }
        }
        .alert("确认重置配对？", isPresented: $resetting) {
            Button("取消", role: .cancel) {}
            Button("确认重置", role: .destructive) {
                do { secret = try pairingKey(reset: true) }
                catch { message = "密钥写入失败" }
            }
        } message: {
            Text("已配对的 Mac 将无法自动连接，需要重新配对。相簿、照片和传输记录都会保留。")
        }
        .task(id: [running && phase == .active, useWireless, shareSpace, restartWireless]) {
            guard running && phase == .active else { return }
            #if DEBUG && targetEnvironment(simulator)
            if ProcessInfo.processInfo.arguments.contains("--test-export") {
                do { try await AlbumExportAccess.seedFixture(); exportAccess.allowed = true }
                catch { message = "无法生成导出测试图库"; return }
            }
            #endif
            if usb {
                do { secret = try pairingKey() }
                catch { message = "无法读取配对密钥，请暂停后重置"; return }
            }
            display.set(.waiting)
            display.wifiWarning = useWireless ? "正在检查无线服务与本地网络权限…" : nil
            await loadHistory()
            await worker.start(key: usb ? secret : nil, wireless: useWireless, share: shareSpace,
                               display: display, exportAccess: exportAccess, report: { row in
                reports.removeAll { $0.id == row.id }
                reports.insert(row, at: 0)
            }) { text, n, all in
                if text == "配对成功" { showPairing = false }
                message = text
                count = n
                total = all
            }
        }
    }

    @State private var worker = Worker()
}

@MainActor
private final class Worker {
    private var busy = false

    #if DEBUG && targetEnvironment(simulator)
    private struct Audit: Encodable {
        let images: Int
        let collections: Int
        let members: [String: [String]]
    }

    private func auditCounts() -> Audit {
        var members = [String: [String]]()
        let top = PHCollection.fetchTopLevelUserCollections(with: nil)
        top.enumerateObjects { object, _, _ in
            guard let album = object as? PHAssetCollection else { return }
            var ids = [String]()
            PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { asset, _, _ in
                ids.append(asset.localIdentifier)
            }
            members[album.localIdentifier] = ids.sorted()
        }
        return Audit(images: PHAsset.fetchAssets(with: .image, options: nil).count,
                     collections: top.count, members: members)
    }
    #endif

    func start(key: Data?, wireless: Bool, share: Bool, display: ConnectionDisplay, exportAccess: AlbumExportAccess,
               report: @escaping @MainActor (ReceiveReport) -> Void, update: @escaping @MainActor (String, Int, Int) -> Void) async {
        // Wait for a cancelled pass to leave any synchronous PhotoKit transaction.
        while busy {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
        }
        busy = true
        defer { busy = false }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        func checkpoint(_ message: String) {
            #if DEBUG && targetEnvironment(simulator)
            try? docs.appendingPathComponent("checkpoint.json").save(message)
            #endif
        }
        var inbox: LinkInbox?
        defer { inbox?.close(); exportAccess.cancel() }
        var lastCommand: String?
        var wired: Transfer?
        var connectionInterrupted = false
        var completed = false
        var currentJob: String?
        while !Task.isCancelled {
            do {
                let transfer: Transfer
                if let key {
                    if let wired {
                        transfer = wired
                    } else {
                        if inbox == nil {
                            inbox = try LinkInbox(secret: key, wireless: wireless) { [weak display] warning in
                                display?.wifiWarning = warning
                            }
                        }
                        guard let inbox else { throw Failure.network }
                        transfer = try await USBChannel.receive(inbox, secret: key, share: share) { channel in
                            exportAccess.start(channel, measure: { meter in
                                if meter != nil { display.set(.exporting) }
                                else { display.set(.connected(.usb)) }
                                display.measure(meter)
                            }, update: update)
                        }
                        if exportAccess.transferring { continue }
                        connectionInterrupted = false
                        if let link = transfer.link { display.set(.receiving(link)) }
                        wired = transfer
                        lastCommand = nil
                    }
                } else {
                    guard let pair = try docs.appendingPathComponent("pairing.json").load(Pairing.self) else {
                        update("等待本机测试配置", 0, 0)
                        try await Task.sleep(for: .seconds(2))
                        continue
                    }
                    transfer = Transfer(pair: pair)
                }
                let command = try await transfer.command()
                if lastCommand != command.id {
                    completed = false
                    checkpoint("loading manifest")
                    let importer = try await Importer(transfer: transfer, library: PhotoLibrary(), base: base)
                    currentJob = importer.manifest.job
                    let title = importer.manifest.album.title
                    let planned = command.action == "retry-selected" ? (command.only?.count ?? 0) : importer.manifest.items.count
                    update("正在接收：" + title, 0, planned)
                    checkpoint("requesting photos access")
                    let auth = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                    guard auth == .authorized else {
                        checkpoint("photos access status \(auth.rawValue)")
                        update("请在设置中授予照片完整访问权限", 0, 0)
                        if let via = transfer.link {
                            await transfer.rejectPermission()
                            display.set(.connected(via))
                            wired = nil
                            continue
                        }
                        return
                    }
                    checkpoint("photos access granted")
                    #if DEBUG && targetEnvironment(simulator)
                    if ProcessInfo.processInfo.arguments.contains("--interrupt-after-write") {
                        try docs.appendingPathComponent("before.json").save(auditCounts())
                    }
                    #endif
                    checkpoint("running import")
                    display.importing = true
                    defer { display.importing = false }
                    display.measure(transfer.meter)
                    defer { display.measure(nil) }
                    let row = try await importer.run(command) { n, all in update("正在接收：" + title, n, all) }
                    completed = true
                    if let link = transfer.link { display.set(.connected(link)) }
                    report(row)
                    let result = row.clean ? "已接收「" + title + "」" : "「" + title + "」有未通过的图片"
                    update(result, 0, 0)
                    checkpoint("pass_complete")
                    if transfer.ended {
                        Events(directory: base.appendingPathComponent(row.id)).record("session_closed")
                        wired = nil
                    }
                    #if DEBUG && targetEnvironment(simulator)
                    if ProcessInfo.processInfo.arguments.contains("--audit") {
                        try docs.appendingPathComponent(command.id + ".json").save(auditCounts())
                    }
                    #endif
                    lastCommand = command.id
                    if transfer.ended { continue }
                }
            } catch LinkSignal.exportFinished {
                connectionInterrupted = false
                if Task.isCancelled { return }
                if !exportAccess.transferring { display.set(.connected(.usb)) }
                continue
            } catch LinkSignal.heartbeat(let kind, let capacity) {
                if exportAccess.transferring { continue }
                display.set(.connected(kind))
                if connectionInterrupted {
                    update("等待 Mac 发送", 0, 0)
                    connectionInterrupted = false
                }
                if capacity != "ok" { update("空间不足或无法核实，请减少待同步的图片或清理手机存储空间", 0, 0) }
                continue
            } catch LinkSignal.rejected {
                // A failed handshake is not a connection and cannot replace a valid task report.
                continue
            } catch let outcome as EnrollmentResult {
                wired = nil
                update(outcome == .paired ? "配对成功" : "配对未完成，请检查配对码", 0, 0)
                continue
            } catch {
                wired = nil
                if Task.isCancelled { return }
                let reason = error as? Failure
                // Older one-shot senders close after a successful completion
                // without a close flag. Preserve the acknowledged result.
                if completed && (reason == .network || error is URLError) {
                    try? await Task.sleep(for: .milliseconds(300))
                    continue
                }
                if let via = display.state.kind, reason == .history_changed || reason == .album_conflict || reason == .no_space {
                    display.set(.connected(via))
                } else { display.set(.disconnected) }
                if reason == nil && !(error is URLError) { inbox?.close(); inbox = nil }
                checkpoint(reason?.rawValue ?? "disconnected")
                if let currentJob, reason != .history_changed && reason != .album_conflict {
                    Events(directory: base.appendingPathComponent(currentJob)).record("connection_interrupted")
                }
                switch reason {
                case .history_changed: update("原相簿或照片已变更。请在 Mac 上重置对应任务，再开始同步。", 0, 0)
                case .album_conflict: update("无法确定可追加的相簿，请检查相簿名和权限", 0, 0)
                case .unresolved: update("任务绑定冲突，请核对", 0, 0)
                case .storage, .no_space: update("请减少待同步的图片或清理手机存储空间", 0, 0)
                case .membership, .library_error: update("请检查相簿和照片访问权限", 0, 0)
                default: connectionInterrupted = true; update("连接中断，等待 Mac 重新连接", 0, 0)
                }
            }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }
}

private func formatBytes(_ bytes: Int64) -> String {
    bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private struct ReportDetail: View {
    let row: ReceiveReport

    private func reason(_ value: String) -> String {
        switch value {
        case "bad_image": return "无法识别图片"
        case "photo_rejected": return "系统照片拒绝了该原件"
        case "unsupported_format": return "此设备不支持该格式"
        case "no_space": return "设备空间不足"
        case "storage": return "本机存储错误"
        case "source_changed": return "发送端原件已变化"
        case "stage_mismatch", "readback_mismatch": return "原件内容不一致"
        case "filename": return "原文件名不一致"
        case "membership": return "相簿归属待核对"
        case "network": return "连接中断"
        default: return "图库写入结果待核对"
        }
    }

    var body: some View {
        List {
            Section {
                LabeledContent("状态", value: row.status)
                LabeledContent("最近处理", value: row.date.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("已接收大小", value: formatBytes(row.bytes))
            }
            Section("图片明细") {
                LabeledContent("图片总数", value: "\(row.total)")
                LabeledContent("相簿已有", value: "\(row.reused ?? 0)")
                LabeledContent("本任务新增", value: "\(row.verified - (row.reused ?? 0))")
                LabeledContent("原件核验通过", value: "\(row.verified)")
                LabeledContent("失败", value: "\(row.failed)")
                LabeledContent("待核对", value: "\(row.pending)")
            }
            if let files = row.failures, !files.isEmpty {
                Section {
                    ForEach(files) { file in
                        NavigationLink {
                            FailedPreview(job: row.id, file: file)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(file.name).lineLimit(2).truncationMode(.middle)
                                Text(reason(file.reason)).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: { Text("失败的图片") }
                  footer: { Text("在 Mac 的失败详情中重试单张或全部失败项。") }
            }
            if !row.reasons.isEmpty {
                Section("需要处理") {
                    ForEach(row.reasons.keys.sorted(), id: \.self) { key in
                        LabeledContent(reason(key), value: "\(row.reasons[key] ?? 0) 张")
                    }
                }
            }
        }.navigationTitle(row.title).navigationBarTitleDisplayMode(.large)
    }
}

private struct FailedPreview: View {
    let job: String
    let file: ReceiveReport.FailedFile
    @State private var image: UIImage?
    @State private var loading = true

    var body: some View {
        VStack(spacing: 18) {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else if loading {
                ProgressView()
            } else {
                ContentUnavailableView("暂无预览", systemImage: "photo", description: Text("请在 Mac 端查看原文件。"))
            }
            Text(file.name).font(.callout).textSelection(.enabled)
        }.padding().navigationTitle("失败的图片").navigationBarTitleDisplayMode(.inline)
        .task {
            defer { loading = false }
            guard job.count == 48, job.allSatisfy(\.isHexDigit), file.id.count == 48, file.id.allSatisfy(\.isHexDigit),
                  ["jpg", "jpeg", "png", "image"].contains(where: { file.stage == file.id + "." + $0 }) else { return }
            let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let url = root.appendingPathComponent(job).appendingPathComponent(file.stage)
            let thumbnail = await Task.detached {
                guard let source = try? ImageFormats.source(url) else { return nil as CGImage? }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1800
                ] as CFDictionary)
            }.value
            if let thumbnail { image = UIImage(cgImage: thumbnail) }
        }
    }
}
