import SwiftUI

#if !PREVIEW_APP
@main
struct PhotoBridgeMac: App {
    @StateObject private var model = Controller()
    @StateObject private var exportWorkspace = AlbumExportWorkspace()
    var body: some Scene {
        Window("PhotoBridge", id: "main") {
            MainPanel(m: model)
                .onAppear { model.startMonitoring() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in model.stop() }
                .onDisappear { if !model.phoneExportRunning { model.stop() } }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 974, height: 602)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .newItem) {
                Button("导入文件夹…") { model.choose() }
                    .keyboardShortcut("o").disabled(model.busy)
            }
        }
        Window("从 iPhone 导出", id: "album-export") {
            AlbumExportPanel(model: model, workspace: exportWorkspace)
                .onAppear { model.startMonitoring() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in model.stop() }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1080, height: 720)
    }
}
#endif

private struct AlbumCheckbox: ToggleStyle {
    @Environment(\.isEnabled) private var enabled
    var partial = false
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(configuration.isOn || partial ? Color.accentColor : Color(nsColor: .textBackgroundColor))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(0.24), lineWidth: 0.8))
                    if configuration.isOn || partial {
                        Image(systemName: partial ? "minus" : "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                    }
                }.frame(width: 15, height: 15)
                configuration.label
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).opacity(enabled ? 1 : 0.5)
            .accessibilityValue(partial ? "部分选择" : (configuration.isOn ? "已选" : "未选"))
    }
}

private struct SyncButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.foregroundStyle(enabled ? Color.white : Color.secondary)
            .font(.body.weight(.medium)).padding(.horizontal, 21).frame(height: 34)
            .background(enabled ? Color.accentColor : Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

private enum Scope: String, CaseIterable {
    case all = "全部文件夹", waiting = "待同步", done = "已完成", issues = "需检查"
    var icon: String {
        switch self {
        case .all: return "folder"
        case .waiting: return "clock"
        case .done: return "checkmark.circle"
        case .issues: return "exclamationmark.circle"
        }
    }
}

struct MainPanel: View {
    @ObservedObject var m: Controller
    @State private var confirm = false
    @State private var resetTargets: [URL] = []
    @State private var reportFolder: URL?
    @State private var failureFolders: [URL] = []
    @State private var failureDevice = ""
    @Environment(\.openWindow) private var openWindow
    private func showFailures(_ folders: [URL]) {
        guard let id = m.deviceID, !m.busy else { return }
        failureDevice = id
        failureFolders = folders
    }
    @State private var scope: Scope = .all
    private var status: String {
        if let phone = m.phone { return phone.label + " · " + m.connectionHint }
        return m.connectionHint
    }

    private var devicePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "iphone").font(.system(size: 24, weight: .light))
                if m.availableDevices.count > 1 {
                    Menu {
                        ForEach(m.availableDevices, id: \.self) { id in
                            Button { m.chooseDevice(id); scope = .all } label: {
                                if m.deviceID == id { Label(m.label(id), systemImage: "checkmark") }
                                else { Text(m.label(id)) }
                            }.disabled(!m.phones.contains(where: { $0.device == id }))
                        }
                    } label: { Text(m.currentName).font(.headline).lineLimit(1) }
                        .menuStyle(.borderlessButton).disabled(m.busy).help("选择目标手机")
                } else {
                    Text(m.currentName).font(.headline).lineLimit(2)
                }
            }
            HStack(spacing: 6) {
                Circle().fill(m.connection != nil ? Color.green : Color.secondary).frame(width: 6, height: 6)
                Text(status).font(.callout).lineLimit(2)
            }.foregroundStyle(.secondary)
            if let info = m.connection {
                Text("iOS " + info.system).font(.callout).foregroundStyle(.secondary)
                Text(info.storageText).font(.callout.monospacedDigit())
                    .help("在 iPhone 端「连接设置」中允许显示可用空间")
                if info.available == nil {
                    Text("可在手机「连接设置」开启显示").font(.caption).foregroundStyle(.secondary)
                }
            } else if m.phone != nil && m.saved {
                Text("请打开手机端 PhotoBridge").font(.caption).foregroundStyle(.secondary)
            } else if m.phone == nil {
                Text("连接 USB，或在手机端开启无线连接。").font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button { m.presentConnection() } label: {
                Label("连接 iPhone…", systemImage: "link")
            }.disabled(m.busy).padding(.top, 4)
        }.padding(.horizontal, 9)
    }

    private func rows(_ scope: Scope) -> [URL] {
        m.folders.filter { url in
            switch scope {
            case .all: return true
            case .waiting: return !(m.verified(url) && m.checked.contains(url)) && !m.needsAttention(url)
            case .done: return m.verified(url) && m.checked.contains(url)
            case .issues: return m.needsAttention(url)
            }
        }
    }

    private var selectAll: Binding<Bool> {
        Binding(get: { !rows(scope).isEmpty && Set(rows(scope)).isSubset(of: m.selected) },
                set: { m.select(rows(scope), all: $0) })
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 9) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().frame(width: 36, height: 36)
                Text("PhotoBridge").font(.system(size: 18, weight: .semibold))
            }.padding(.horizontal, 6).padding(.bottom, 18)
            Text("传输").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.bottom, 4)
            ForEach(Scope.allCases, id: \.self) { item in
                Button {
                    scope = item
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: item.icon).font(.system(size: 15)).foregroundStyle(.tint).frame(width: 18)
                        Text(item.rawValue)
                        Spacer()
                        Text("\(rows(item).count)").foregroundStyle(.secondary).font(.callout.monospacedDigit())
                    }.padding(.horizontal, 10).frame(height: 34)
                        .background(item == scope ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            Button { openWindow(id: "album-export") } label: {
                HStack(spacing: 10) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 15)).foregroundStyle(.tint).frame(width: 18)
                    Text("从 iPhone 导出").fixedSize(horizontal: true, vertical: false)
                    Spacer()
                }
                .padding(.horizontal, 10).frame(height: 34).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Spacer()
            Divider().padding(.bottom, 10)
            devicePanel
        }
        .padding(.horizontal, 14).padding(.top, 48).padding(.bottom, 23)
        .frame(width: 205).background(Color(nsColor: .windowBackgroundColor))
    }

    private var canConnect: Bool {
        if m.busy { return false }
        if m.pairingWireless { return m.validHost && (m.connectingKnown || m.validKey) }
        return m.validKey && m.canPair
    }

    private var wirelessSettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("在 iPhone 左上角的「连接设置」打开「允许无线连接」。两端需允许本地网络访问。")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("手机 IP 地址", text: $m.wifiHost)
                    .textFieldStyle(.roundedBorder).accessibilityLabel("手机 IP 地址")
                Menu("附近的 iPhone") {
                    ForEach(m.nearby) { row in
                        Button("iPhone · " + row.device.suffix(4).uppercased() + "   " + (row.wifi ?? "")) {
                            m.wifiHost = row.wifi ?? ""
                        }
                    }
                }.fixedSize().disabled(m.nearby.isEmpty)
                Button { m.restartBrowser() } label: { Image(systemName: "arrow.clockwise") }
                    .help("重新查找")
            }
            Text(m.permissionHint).font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("打开本地网络设置") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                        NSWorkspace.shared.open(url)
                    }
                }.buttonStyle(.link)
                Spacer()
                if m.saved {
                    Toggle("配对另一台或重新配对", isOn: $m.pairNew).toggleStyle(.checkbox)
                }
            }
            if m.connectingKnown {
                Text("使用已保存的配对连接 " + m.currentName + "，无需再次输入配对码。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.disabled(m.busy)
    }

    private var pairing: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("连接 iPhone").font(.title2.bold())
            Picker("连接方式", selection: $m.pairingWireless) {
                Text("无线局域网").tag(true)
                Text("USB 数据线").tag(false)
            }.labelsHidden().pickerStyle(.segmented).disabled(m.busy)
            .onChange(of: m.pairingWireless) { _, _ in
                m.keyInput = ""
                m.pairingError = nil
                m.updateBrowser()
                m.poll()
            }
            if m.pairingWireless { wirelessSettings }
            else if m.phone?.transport != "usb" {
                Text("用数据线连接并解锁 iPhone，按提示信任这台 Mac。")
            } else {
                Text(m.currentName + " · USB" + (m.saved ? " · 已保存配对" : ""))
            }
            if let check = m.comparison {
                Text("请核对手机上的确认码，一致后在 iPhone 上允许配对。")
                Text(check).font(.system(size: 32, weight: .medium, design: .monospaced))
                    .tracking(6).frame(maxWidth: .infinity).privacySensitive()
            } else if !m.connectingKnown {
                Text("在 iPhone 上点「配对」，输入显示的 6 位配对码。").foregroundStyle(.secondary)
                PairingCodeField(value: $m.keyInput, enabled: !m.busy).frame(height: 62).privacySensitive()
            }
            if let error = m.pairingError {
                Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if m.pairing { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { if m.busy { m.stop() } else { m.editingKey = false } }.keyboardShortcut(.cancelAction)
                Button(m.connectingKnown ? "连接" : "配对") { Task { await m.saveKey() } }
                    .keyboardShortcut(.defaultAction).disabled(!canConnect)
            }
        }.padding(26).frame(width: 464)
    }

    private var toolbar: some View {
        HStack(spacing: 14) {
            Text(scope.rawValue).font(.system(size: 22, weight: .semibold))
            Spacer()
            Button { m.clearSelected() } label: {
                Label("清除", systemImage: "minus.circle")
            }.disabled(m.busy || m.selected.isEmpty)
                .help("从列表移除已勾选的 \(m.selected.count) 个文件夹，保留原件、相簿和同步记录")
            Button { resetTargets = m.resettable } label: {
                Label("重置任务…", systemImage: "arrow.counterclockwise")
            }.disabled(m.busy || m.resettable.isEmpty)
                .help("勾选要从头同步的文件夹，确认后归档旧记录")
            Button { m.refresh() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.plain).help("刷新任务状态").disabled(m.busy)
            Button { m.choose(); scope = .all } label: { Label("导入文件夹", systemImage: "folder.badge.plus") }
                .controlSize(.large).disabled(m.busy).help("选择一个或多个文件夹作为相簿")
        }.padding(.horizontal, 24).padding(.top, 39).padding(.bottom, 22)
    }

    private var columnHeadings: some View {
        HStack(spacing: 12) {
            Toggle("全选", isOn: selectAll).toggleStyle(AlbumCheckbox(partial: !selectAll.wrappedValue && rows(scope).contains(where: m.selected.contains))).frame(width: 62, alignment: .leading)
                .disabled(m.busy || rows(scope).isEmpty)
            Text("相簿名称")
            Spacer()
            Text("已核验 / 总数").frame(width: 104, alignment: .trailing)
            Text("状态").frame(width: 116, alignment: .leading).padding(.leading, 20)
            Color.clear.frame(width: 28, height: 1)
        }.foregroundStyle(.secondary).font(.callout)
            .padding(.horizontal, 24).frame(height: 35)
            .background(Color.primary.opacity(0.03))
    }

    @ViewBuilder private func state(_ folder: URL) -> some View {
        if m.current == folder {
            HStack { ProgressView().controlSize(.small); Text("处理中") }
        } else if m.needsReset.contains(folder) {
            Label("需重置", systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
        } else if m.waiting.contains(folder) {
            Text(m.busy ? "排队中" : "本轮未执行").foregroundStyle(.secondary)
        } else if m.verified(folder) && m.checked.contains(folder) {
            Label("已完成", systemImage: "checkmark.circle.fill").foregroundStyle(Color(red: 0.08, green: 0.57, blue: 0.36))
        } else if let c = m.results[folder], m.needsAttention(folder) {
            if c.failed > 0 {
                Button { showFailures([folder]) } label: {
                    Label("\(c.failed) 项失败 ›", systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
                }.buttonStyle(.plain).disabled(m.busy).help("查看失败的图片并重试")
            } else {
                Label("待核对", systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
            }
        } else {
            Text(m.results[folder] == nil ? "待同步" : (m.verified(folder) ? "上次已完成" : "待继续")).foregroundStyle(.secondary)
        }
    }

    private func folderRow(_ folder: URL) -> some View {
        let c = m.results[folder]
        return HStack(spacing: 12) {
            Toggle("", isOn: Binding(get: { m.selected.contains(folder) }, set: { m.select([folder], all: $0) }))
                .labelsHidden().toggleStyle(AlbumCheckbox()).disabled(m.busy).accessibilityLabel(folder.lastPathComponent)
            Image(systemName: "folder.fill").font(.system(size: 25)).symbolRenderingMode(.hierarchical)
                .foregroundStyle(Color(red: 0.15, green: 0.62, blue: 0.96)).frame(width: 34)
            VStack(alignment: .leading, spacing: 4) {
                Text(folder.lastPathComponent).font(.body.weight(.medium)).lineLimit(1)
                Text(folder.deletingLastPathComponent().path).font(.caption)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }.contentShape(Rectangle()).onTapGesture {
                m.select([folder], all: !m.selected.contains(folder))
            }.help(folder.path)
            Spacer()
            Text(c.map { m.needsReset.contains(folder) || m.waiting.contains(folder) ? "— / \($0.total)" : "\($0.verified) / \($0.total)" } ?? "—")
                .monospacedDigit().frame(width: 104, alignment: .trailing)
            state(folder).frame(width: 116, alignment: .leading).padding(.leading, 20)
            Menu {
                if (c?.failed ?? 0) > 0 {
                    Button("失败详情与重试…") { showFailures([folder]) }.disabled(m.busy)
                }
                Button("查看报告") { reportFolder = folder }.disabled(c == nil || m.busy)
                Button("查看日志") { m.showLog(folder) }.disabled(c == nil)
                Divider()
                Button("从列表移除") { m.remove(folder) }.disabled(m.busy)
            } label: { Image(systemName: "ellipsis.circle").font(.title3) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width: 28)
                .accessibilityLabel("相簿操作")
        }.padding(.horizontal, 24).frame(height: 62)
            .background(m.selected.contains(folder) ? Color.accentColor.opacity(0.08) : Color.clear)
            .contentShape(Rectangle())
    }

    private var footer: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 12) {
                    Text(m.busy ? m.progressText : "已选 \(m.selected.count) 个文件夹")
                        .font(.body.weight(.medium)).lineLimit(1)
                    if m.canUndoRemoval {
                        Button("撤销清除") { m.undoRemoval() }.buttonStyle(.link)
                    }
                }
                if !m.notice.isEmpty {
                    Text(m.notice).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer()
            if m.busy {
                if let speed = m.sendingSpeed {
                    Text("发送速度：" + String(format: "%.2f MB/s", speed)).monospacedDigit().fontWeight(.medium)
                } else { Text("\(Int(m.elapsed)) 秒").monospacedDigit() }
                Button("停止本轮") { m.stop() }
            } else if m.connection == nil {
                Button("连接 iPhone") { m.presentConnection() }.buttonStyle(SyncButton())
            } else {
                Button("开始同步") { confirm = true }
                    .buttonStyle(SyncButton()).disabled(!m.ready)
            }
        }.padding(.horizontal, 24).frame(height: 74)
    }

    private var confirmationMessage: String {
        let batch = m.queue
        var text = m.currentName + " · " + m.selectedLabel + (m.deviceID.map { " · " + $0.suffix(4).uppercased() } ?? "") + "\n将检查 \(batch.count) 个文件夹。有同名相簿就追加，没有才创建。\n"
        text += batch.prefix(8).map { $0.lastPathComponent }.joined(separator: "、")
        if batch.count > 8 { text += "…" }
        return text + "\n只同步第一层图片，保留所有原有照片。仅当 iPhone 拒绝重名时，才给 Mac 原文件名加上 6 位随机后缀。"
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                toolbar
                Divider()
                if m.busy || m.connection != nil || m.failureCount > 0 {
                    HStack(spacing: 10) {
                        if m.busy || m.connection != nil {
                            Label("同步时请保持 iPhone 解锁，勿将 PhotoBridge 切到后台", systemImage: "exclamationmark.triangle.fill")
                                .font(.body.weight(.semibold)).foregroundStyle(.primary)
                                .symbolRenderingMode(.multicolor).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if m.failureCount > 0 {
                            Button("失败详情与重试 (\(m.failureCount))") { showFailures(m.failedFolders) }
                                .disabled(m.busy)
                        }
                    }.padding(.horizontal, 22).padding(.vertical, 11).background(.orange.opacity(0.14))
                    Divider()
                }
                columnHeadings
                Divider()
                if rows(scope).isEmpty {
                    ContentUnavailableView(m.folders.isEmpty ? "添加要同步的文件夹" : "此处暂无记录",
                        systemImage: scope.icon, description: Text(m.folders.isEmpty ? "按住 Command 可选择多个文件夹。" : ""))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows(scope), id: \.self) { folder in
                                folderRow(folder)
                                Divider().padding(.leading, 24)
                            }
                        }
                    }
                }
                Divider()
                footer
            }.background(Color(nsColor: .textBackgroundColor))
        }
        .frame(minWidth: 865, minHeight: 494)
        .sheet(isPresented: Binding(get: { !failureFolders.isEmpty }, set: { if !$0 { failureFolders = [] } })) {
            FailurePanel(model: m, folders: failureFolders, device: failureDevice)
        }
        .sheet(isPresented: $m.editingKey, onDismiss: { m.closeConnection() }) { pairing }
        .sheet(isPresented: Binding(get: { reportFolder != nil }, set: { if !$0 { reportFolder = nil } })) {
            if let folder = reportFolder, let counts = m.results[folder] {
                AlbumSummary(folder: folder, counts: counts, details: {
                    reportFolder = nil
                    showFailures([folder])
                }) { m.showReport(folder) }
            }
        }
        .sheet(isPresented: Binding(get: { !resetTargets.isEmpty }, set: { if !$0 { resetTargets = [] } })) {
            let targets = resetTargets
            VStack(alignment: .leading, spacing: 16) {
                Text("重置这 \(targets.count) 个同步任务？").font(.title2.bold())
                Text("只归档 Mac 上的旧任务记录，保留配对、电脑原件和 iPhone 中的所有相簿与照片。")
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(targets, id: \.self) { folder in
                            Label(folder.lastPathComponent, systemImage: "folder")
                            Text(folder.deletingLastPathComponent().path).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: min(CGFloat(targets.count) * 56, 180))
                Text("重置后不会自动同步。下次开始时会重新扫描，已有同名相簿只追加。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("取消") { resetTargets = [] }.keyboardShortcut(.cancelAction)
                    Button("确认重置", role: .destructive) {
                        m.resetConfirmed(targets)
                        resetTargets = []
                        scope = .all
                    }
                }
            }.padding(24).frame(width: 404)
        }
        .alert("已停止同步", isPresented: Binding(get: { m.capacityWarning != nil }, set: { if !$0 { m.capacityWarning = nil } })) {
            Button("知道了", role: .cancel) { m.capacityWarning = nil }
        } message: { Text(m.capacityWarning ?? "") }
        .alert("同步到 iPhone", isPresented: $confirm) {
            Button("取消", role: .cancel) {}
            Button("确认同步") { scope = .all; Task { await m.start() } }
        } message: {
            Text(confirmationMessage)
        }
    }
}

private struct AlbumSummary: View {
    let folder: URL
    let counts: Counts
    let details: () -> Void
    let export: () -> Void
    @Environment(\.dismiss) private var dismiss
    private let causes = FailedImage.reasons

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(folder.lastPathComponent).font(.title2.bold()).lineLimit(2)
            Text(folder.path).font(.callout).foregroundStyle(.secondary).lineLimit(2)
            Divider()
            LabeledContent("扫描项目", value: "\(counts.total)")
            if let bytes = counts.candidateBytes {
                LabeledContent("候选图片大小", value: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
            }
            LabeledContent("已核验照片", value: "\(counts.verified)")
            LabeledContent("匹配已有原件", value: "\(counts.reused ?? 0)")
            LabeledContent("待处理", value: "\(counts.pending)")
            LabeledContent("失败", value: "\(counts.failed)")
            if let reasons = counts.reasons, !reasons.isEmpty {
                Divider()
                ForEach(reasons.keys.sorted(), id: \.self) { key in
                    LabeledContent(causes[key] ?? "其他原因", value: "\(reasons[key] ?? 0) 项")
                }
            }
            Divider()
            HStack {
                if counts.failed > 0 { Button("失败详情与重试", action: details) }
                Button("导出 JSON") { export() }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(26).frame(width: 412)
    }
}
