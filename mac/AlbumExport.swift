import AppKit
import SwiftUI

struct PhoneExportAlbum: Decodable, Identifiable {
    struct Folder: Decodable {
        let title: String
    }
    let id, title: String
    let folders: [Folder]
    let count: Int
    var parentPath: String { folders.map(\.title).joined(separator: " / ") }
}

struct AlbumExportCatalog: Decodable {
    let albums: [PhoneExportAlbum]
}

struct AlbumExportProgress: Decodable {
    let total, processed, verified, failed, files: Int
    var speed: Double
}

struct AlbumExportOutcome: Decodable {
    let total, processed, verified, failed, files: Int
    let status: String
    let error, report: String?

    var summary: String {
        let title: String
        switch status {
        case "complete": title = "导出完成"
        case "partial": title = "导出完成，部分项目失败"
        case "stopped": title = "已停止导出"
        default: title = "导出中断"
        }
        let pending = total - processed
        return "\(title) · \(verified) 项通过 · \(failed) 项失败 · \(pending) 项未完成 · \(files) 个文件"
    }
}

struct AlbumExportPanel: View {
    @ObservedObject var model: Controller
    let connect: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var listedPhone: Phone?
    @State private var albums: [PhoneExportAlbum] = []
    @State private var selected = Set<String>()
    @State private var destination: URL?
    @State private var query = ""
    @State private var loading = false
    @State private var exporting = false
    @State private var stopping = false
    @State private var message: String?
    @State private var outcome: AlbumExportOutcome?

    private var working: Bool { loading || exporting }
    private var visible: [PhoneExportAlbum] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return albums }
        return albums.filter { $0.title.localizedStandardContains(query) || $0.parentPath.localizedStandardContains(query) }
    }

    private func chooseDestination() {
        let panel = NSOpenPanel()
        panel.title = "选择导出文件夹"
        panel.prompt = "选择"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = destination
        if panel.runModal() == .OK { destination = panel.url }
    }

    private func load() async {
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

    private func start() async {
        guard let target = listedPhone, let destination, !selected.isEmpty, !working else { return }
        exporting = true
        stopping = false
        outcome = nil
        message = nil
        defer { exporting = false; stopping = false }
        do {
            outcome = try await model.exportCommand(AlbumExportOutcome.self, for: target,
                                                     selection: selected, destination: destination)
        } catch is CancellationError { message = "已停止导出。" }
        catch { message = error.localizedDescription }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("从 iPhone 导出").font(.title2.bold())
                Spacer()
                if model.phone?.transport == "usb" {
                    Label(model.currentName + " · USB", systemImage: "iphone")
                        .foregroundStyle(.secondary)
                }
                Button("读取相簿") { Task { await load() } }.disabled(working || !model.canBrowseExportAlbums)
            }
            if !model.saved || model.phone?.transport != "usb" {
                HStack {
                    Text("用数据线连接 iPhone，并完成配对。").foregroundStyle(.secondary)
                    Spacer()
                    Button("连接 iPhone…", action: connect).disabled(working)
                }
            } else {
                Text("在 iPhone 上点「允许导出」，传输时保持手机解锁并打开 PhotoBridge。")
                    .foregroundStyle(.secondary)
            }
            HStack {
                TextField("搜索相簿或文件夹", text: $query).textFieldStyle(.roundedBorder)
                Button("全选当前列表") { selected.formUnion(visible.map(\.id)) }.disabled(visible.isEmpty || working)
                Button("清空勾选") { selected.removeAll() }.disabled(selected.isEmpty || working)
            }
            GroupBox {
                if albums.isEmpty {
                    ContentUnavailableView(loading ? "正在读取相簿…" : (listedPhone == nil ? "读取手机相簿" : "没有可导出的相簿"),
                                           systemImage: "rectangle.stack")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if visible.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(visible) { album in
                                Toggle(isOn: Binding(get: { selected.contains(album.id) }, set: { checked in
                                    if checked { selected.insert(album.id) } else { selected.remove(album.id) }
                                })) {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(album.title)
                                            if !album.folders.isEmpty {
                                                Text(album.parentPath).font(.caption).foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        Text("\(album.count) 项").foregroundStyle(.secondary).monospacedDigit()
                                    }
                                }.toggleStyle(.checkbox).padding(.horizontal, 10).padding(.vertical, 7)
                                Divider().padding(.leading, 9)
                            }
                        }
                    }.disabled(working)
                }
            }.frame(height: 246)
            HStack {
                Button("选择导出文件夹…", action: chooseDestination).disabled(working)
                Text(destination?.path ?? "尚未选择文件夹")
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help(destination?.path ?? "")
            }
            if let progress = model.albumExportProgress, exporting {
                ProgressView(value: Double(progress.processed), total: Double(max(1, progress.total)))
                Text("\(progress.processed) / \(progress.total) 项 · \(progress.files) 个文件 · " +
                     String(format: "%.2f MB/s", progress.speed))
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            } else if working {
                ProgressView().controlSize(.small)
            }
            if let message { Text(message).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            if let outcome {
                HStack {
                    Text(outcome.summary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if let path = outcome.report {
                        Button("打开导出报告") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                    }
                }
                if let error = outcome.error { Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            }
            Divider()
            HStack {
                Text("已勾选 \(selected.count) 本相簿").foregroundStyle(.secondary)
                Spacer()
                if working {
                    Button(stopping ? "正在停止…" : "停止") {
                        stopping = true
                        model.stop()
                    }.disabled(stopping)
                }
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
                Button("开始导出") { Task { await start() } }.keyboardShortcut(.defaultAction)
                    .disabled(working || selected.isEmpty || destination == nil ||
                              !model.canBrowseExportAlbums || listedPhone != model.phone)
            }
        }
        .padding(22).frame(width: 685)
        .interactiveDismissDisabled(working)
        .onChange(of: model.phone) {
            guard listedPhone != model.phone else { return }
            listedPhone = nil
            albums = []
            selected = []
        }
    }
}
