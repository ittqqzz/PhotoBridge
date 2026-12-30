import AppKit
import SwiftUI

struct PhoneExportAlbum: Decodable, Identifiable {
    struct Folder: Decodable {
        let title: String
    }
    let id, title: String
    let folders: [Folder]
    let count: Int
    let unfiled: Bool?
    var parentPath: String { folders.map(\.title).joined(separator: " / ") }
}

struct AlbumExportCatalog: Decodable {
    let albums: [PhoneExportAlbum]
}

struct AlbumExportProgress: Decodable {
    let total, processed, verified, failed, files: Int
    let reused, albumsDone, albumsTotal: Int?
    var speed: Double
}

struct AlbumExportOutcome: Decodable, Sendable {
    let total, processed, verified, failed, files: Int
    let reused: Int?
    let bytes, transferredBytes: Int64?
    let status: String
    let error, report: String?

    var pending: Int { max(0, total - processed) }

    var title: String {
        switch status {
        case "complete": return "导出完成"
        case "partial": return "导出完成，部分项目失败"
        case "stopped": return "已停止导出"
        default: return "导出中断"
        }
    }
}

@MainActor
final class AlbumExportWorkspace: ObservableObject {
    enum Page: String, CaseIterable {
        case albums = "导出相簿"
        case report = "导出报告"
    }

    @Published var page = Page.albums
    @Published var selected = Set<String>()
    @Published var query = ""
    @Published private(set) var listedPhone: Phone?
    @Published private(set) var albums: [PhoneExportAlbum] = []
    @Published private(set) var destination: URL?
    @Published private(set) var loading = false
    @Published private(set) var exporting = false
    @Published private(set) var stopping = false
    @Published private(set) var message: String?
    @Published private(set) var outcome: AlbumExportOutcome?
    @Published private(set) var report: AlbumExportReport?
    @Published private(set) var reportFile: URL?
    @Published private(set) var reportFiles: [URL] = []
    @Published private(set) var reportMessage: String?
    @Published private(set) var readingReport = false

    var working: Bool { loading || exporting }

    var visible: [PhoneExportAlbum] {
        let filter = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !filter.isEmpty else { return albums }
        return albums.filter { $0.title.localizedStandardContains(filter) || $0.parentPath.localizedStandardContains(filter) }
    }

    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.title = "选择导出文件夹"
        panel.prompt = "选择"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = destination
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        let url = picked.resolvingSymlinksInPath().standardizedFileURL
        guard url != destination else { return }
        destination = url
        outcome = nil
        reportFile = nil
        report = nil
        reportFiles = []
        reportMessage = nil
        readingReport = false
        Task { await refreshReports(in: url) }
    }

    func deviceChanged(to deviceID: String?) {
        guard let listedPhone, listedPhone.device != deviceID else { return }
        self.listedPhone = nil
        albums = []
        selected = []
    }

    func load(using model: Controller) async {
        guard model.canBrowseExportAlbums, let target = model.phone, !working else { return }
        loading = true
        stopping = false
        message = nil
        defer { loading = false; stopping = false }
        do {
            let catalog = try await model.exportCommand(AlbumExportCatalog.self, for: target)
            guard model.phone == target else { return }
            albums = catalog.albums
            selected.formIntersection(albums.map(\.id))
            listedPhone = target
        } catch is CancellationError {
            message = "已停止读取相簿。"
        } catch {
            albums = []
            selected = []
            listedPhone = nil
            message = error.localizedDescription
        }
    }

    func start(using model: Controller) async {
        guard let target = listedPhone, let destination, !selected.isEmpty, !working else { return }
        exporting = true
        stopping = false
        outcome = nil
        message = nil
        defer { exporting = false; stopping = false }
        do {
            let result = try await model.exportCommand(AlbumExportOutcome.self, for: target,
                                                        selection: selected, destination: destination)
            outcome = result
            page = .report
            if let path = result.report {
                await showReport(URL(fileURLWithPath: path))
                await refreshReports(in: destination)
            } else {
                reportFile = nil
                report = nil
                reportMessage = result.error ?? "本轮报告未能保存。"
            }
        } catch is CancellationError { message = "已停止导出。" }
        catch { message = error.localizedDescription }
    }

    func stop(using model: Controller) {
        guard working, !stopping else { return }
        stopping = true
        model.stop()
    }

    func showReport(_ file: URL) async {
        reportFile = file
        reportMessage = nil
        readingReport = true
        defer { if reportFile == file { readingReport = false } }
        do {
            let document = try await Task.detached(priority: .utility) { try AlbumExportReport.read(file) }.value
            guard reportFile == file else { return }
            report = document
        } catch {
            guard reportFile == file else { return }
            report = nil
            reportMessage = "无法读取这份报告，请检查导出文件夹是否仍可访问。"
        }
    }

    private func refreshReports(in directory: URL) async {
        let files = await Task.detached(priority: .utility) { AlbumExportReport.files(in: directory) }.value
        guard destination == directory else { return }
        reportFiles = files
        if reportFile == nil, let latest = reportFiles.first { await showReport(latest) }
    }
}

struct AlbumExportPanel: View {
    @ObservedObject var model: Controller
    @ObservedObject var workspace: AlbumExportWorkspace
    @Environment(\.openWindow) private var openWindow

    private var ordinaryAlbums: [PhoneExportAlbum] { workspace.visible.filter { $0.unfiled != true } }

    private var header: some View {
        HStack(spacing: 16) {
            if let phone = model.phone, phone.transport == "usb" {
                Label(model.currentName + " · USB", systemImage: "iphone")
                    .font(.callout.weight(.medium)).lineLimit(1)
            } else {
                Label("等待 USB 连接", systemImage: "iphone.slash").foregroundStyle(.secondary)
            }
            Spacer()
            Picker("导出窗口", selection: $workspace.page) {
                ForEach(AlbumExportWorkspace.Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).frame(width: 200)
        }
        .padding(.horizontal, 24).padding(.vertical, 15)
    }

    private var albumList: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("手机相簿", systemImage: "rectangle.stack").font(.title2.weight(.semibold))
                Spacer()
                Button("读取相簿") { Task { await workspace.load(using: model) } }
                    .disabled(workspace.working || !model.canBrowseExportAlbums)
            }
            HStack {
                TextField("搜索相簿或文件夹", text: $workspace.query).textFieldStyle(.roundedBorder)
                Button("全选当前相簿") { workspace.selected.formUnion(ordinaryAlbums.map(\.id)) }
                    .disabled(ordinaryAlbums.isEmpty || workspace.working)
                Button("清空勾选") { workspace.selected.removeAll() }
                    .disabled(workspace.selected.isEmpty || workspace.working)
            }
            Group {
                if workspace.albums.isEmpty {
                    ContentUnavailableView(workspace.loading ? "正在读取相簿…" : (workspace.listedPhone == nil ? "读取手机相簿" : "没有可导出的相簿"),
                                           systemImage: "rectangle.stack")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if workspace.visible.isEmpty {
                    ContentUnavailableView.search(text: workspace.query)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(workspace.visible) { album in
                                Toggle(isOn: Binding(get: { workspace.selected.contains(album.id) }, set: { checked in
                                    if checked { workspace.selected.insert(album.id) } else { workspace.selected.remove(album.id) }
                                })) {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(album.title).lineLimit(1)
                                            if album.unfiled == true {
                                                Text("图库中未加入相簿的照片和视频").font(.caption).foregroundStyle(.secondary)
                                            } else if !album.folders.isEmpty {
                                                Text(album.parentPath).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                            }
                                        }
                                        Spacer()
                                        Text("\(album.count) 项").foregroundStyle(.secondary).monospacedDigit()
                                    }
                                }
                                .toggleStyle(.checkbox).padding(.horizontal, 13).padding(.vertical, 10)
                                Divider().padding(.leading, 13)
                            }
                        }
                    }.disabled(workspace.working)
                }
            }
            .background(.background, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.09)).allowsHitTesting(false))
        }.padding(24)
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Label("导出位置", systemImage: "folder").font(.headline)
                if let destination = workspace.destination {
                    Text(destination.lastPathComponent).font(.body.weight(.medium)).lineLimit(2)
                    Text(destination.deletingLastPathComponent().path).font(.caption)
                        .foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle).help(destination.path)
                }
                Button("选择导出文件夹…") { workspace.chooseDestination() }.disabled(workspace.working)
            }
            Divider()
            VStack(alignment: .leading, spacing: 9) {
                if !model.saved || model.phone?.transport != "usb" {
                    Text("用数据线连接 iPhone，并完成配对。").font(.callout).foregroundStyle(.secondary)
                    Button("连接 iPhone…") {
                        openWindow(id: "main")
                        model.presentConnection()
                    }.disabled(model.busy)
                } else {
                    Text("在 iPhone 左上角「连接设置」开启「允许导出」。").font(.callout).foregroundStyle(.secondary)
                }
                if let message = workspace.message {
                    Label(message, systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(20).frame(width: 250, alignment: .leading)
        .background(Color.primary.opacity(0.028))
    }

    private var reportPage: some View {
        VStack(spacing: 0) {
            if !workspace.reportFiles.isEmpty {
                HStack {
                    Spacer()
                    Menu {
                        ForEach(workspace.reportFiles, id: \.self) { file in
                            Button {
                                Task { await workspace.showReport(file) }
                            } label: {
                                if workspace.reportFile == file {
                                    Label(AlbumExportReport.displayName(file), systemImage: "checkmark")
                                } else {
                                    Text(AlbumExportReport.displayName(file))
                                }
                            }
                        }
                    } label: {
                        Label("历史报告", systemImage: "clock.arrow.circlepath")
                    }.fixedSize()
                }.padding(.horizontal, 24).padding(.top, 12)
            }
            if workspace.readingReport {
                ProgressView("正在读取报告…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let report = workspace.report {
                AlbumExportReportView(report: report, destination: workspace.destination)
                    .id(workspace.reportFile)
            } else if let message = workspace.reportMessage {
                ContentUnavailableView(workspace.outcome?.title ?? "报告无法显示",
                                       systemImage: "exclamationmark.circle", description: Text(message))
            } else {
                ContentUnavailableView("暂无导出报告", systemImage: "doc.text",
                                       description: Text("完成导出后可查看本轮结果，选择原导出文件夹可查看历史报告。"))
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 13) {
            if let progress = model.albumExportProgress, workspace.exporting {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: Double(progress.processed), total: Double(max(1, progress.total)))
                    Text("\(progress.albumsDone ?? 0) / \(progress.albumsTotal ?? 0) 本相簿 · " +
                         "\(progress.processed) / \(progress.total) 项 · " + String(format: "%.2f MB/s", progress.speed))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }.frame(maxWidth: 330)
            } else if workspace.working {
                ProgressView().controlSize(.small)
            }
            if workspace.page == .albums {
                Text("已勾选 \(workspace.selected.count) 本相簿").foregroundStyle(.secondary)
            }
            Spacer()
            if workspace.working {
                Button(workspace.stopping ? "正在停止…" : "停止") { workspace.stop(using: model) }
                    .disabled(workspace.stopping)
            }
            if workspace.page == .albums {
                Button("开始或继续导出") {
                    Task { await workspace.start(using: model) }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).fixedSize()
                    .disabled(workspace.working || workspace.selected.isEmpty || workspace.destination == nil ||
                              !model.canBrowseExportAlbums || workspace.listedPhone != model.phone)
            }
        }.padding(.horizontal, 24).padding(.vertical, 14)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if workspace.page == .albums {
                HStack(spacing: 0) {
                    albumList
                    Divider()
                    options
                }.frame(maxHeight: .infinity)
            } else {
                reportPage
            }
            if workspace.page == .albums || workspace.working {
                Divider()
                footer
            }
        }
        .frame(minWidth: 820, minHeight: 590)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: model.deviceID, initial: true) { _, id in workspace.deviceChanged(to: id) }
    }
}
