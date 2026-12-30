import SwiftUI
import AppKit
import ImageIO

struct RetrySelection {
    let folders: [URL]
    let item: String?
    let device: String
    let previous: Int
}

struct FailureReport: Decodable {
    struct Entry: Decodable {
        let id, status: String
        let path, reason, type: String?
    }
    let items: [Entry]
}

struct FailedImage: Identifiable {
    let id, name, reason: String
    let folder: URL
    let type: String?
    var url: URL { folder.appendingPathComponent(name) }

    init?(folder: URL, entry: FailureReport.Entry) {
        guard entry.status == "failed", let name = entry.path, !name.isEmpty, !name.contains("/"),
              name != ".", name != "..", !name.contains("\0"),
              entry.id.count == 48, entry.id.allSatisfy(\.isHexDigit) else { return nil }
        self.folder = folder
        self.id = entry.id
        self.name = name
        self.reason = entry.reason ?? ""
        self.type = entry.type
    }

    static let reasons = [
        "unsupported": "未识别的图片格式或其他文件", "unsupported_format": "当前 iPhone 不支持此格式",
        "bad_image": "无法识别原件或旧版不支持该格式", "photo_rejected": "系统照片拒绝了原件",
        "source_unstable": "原文件不可用或正在更改", "source_changed": "原件已变更，请核对后重新扫描",
        "stage_mismatch": "暂存文件与原件不一致", "readback_mismatch": "图库回读结果不一致",
        "filename": "文件名不一致", "name_conflict": "重名冲突", "membership": "相簿归属待核对",
        "network": "传输中断", "storage": "暂存失败", "no_space": "设备空间不足",
        "retry_ready": "等待重试", "symlink": "已忽略符号链接", "special_file": "非常规文件",
        "library_error": "图库暂不可用", "unresolved": "上次写入结果待确认", "no_receipt": "尚未收到结果"
    ]
    var description: String { Self.reasons[reason] ?? "未能完成导入" }

    // Previews are generated locally on demand, never encoded or sent.
    func preview(maxPixels: Int) -> CGImage? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
              st.st_size > 0, st.st_size <= 256 * 1024 * 1024,
              let bytes = try? handle.read(upToCount: Int(st.st_size)),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ] as CFDictionary)
    }
}

private struct FailureThumbnail: View {
    let item: FailedImage
    var large = false
    @State private var thumbnail: CGImage?
    @State private var loaded = false
    var body: some View {
        Group {
            if let thumbnail {
                Image(decorative: thumbnail, scale: 1).resizable().scaledToFit()
            } else if !loaded {
                ProgressView().controlSize(.small)
            } else if large {
                ContentUnavailableView("无法预览", systemImage: "photo",
                    description: Text("文件可能已移动，或当前系统无法解码。"))
            } else { Image(systemName: "photo").foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))
            .task(id: item.id) {
                let target = item, size = large ? 1800 : 112
                thumbnail = nil
                loaded = false
                let preview = await Task.detached(priority: .utility) { target.preview(maxPixels: size) }.value
                guard !Task.isCancelled else { return }
                thumbnail = preview
                loaded = true
            }
    }
}

struct FailurePanel: View {
    @ObservedObject var model: Controller
    let folders: [URL]
    let device: String
    @Environment(\.dismiss) private var dismiss
    @State private var images: [FailedImage] = []
    @State private var selected: String?
    @State private var retry: RetrySelection?
    private var current: FailedImage? { images.first { $0.id == selected } }
    private var canRetry: Bool { model.deviceID == device && model.canRetry && !images.isEmpty }
    private func confirm(_ image: FailedImage?) {
        let targets = image.map { [$0.folder] } ?? folders
        let previous = targets.reduce(0) { $0 + (model.results[$1]?.failed ?? 0) }
        retry = RetrySelection(folders: targets, item: image?.id, device: device, previous: previous)
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("失败详情").font(.title2.bold())
                Text("\(images.count) 项").foregroundStyle(.secondary)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(20)
            Divider()
            HStack(spacing: 0) {
                List(images, selection: $selected) { image in
                    HStack(spacing: 10) {
                        FailureThumbnail(item: image).frame(width: 46, height: 46)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(image.name).lineLimit(1).truncationMode(.middle)
                            Text(image.folder.lastPathComponent).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }.padding(.vertical, 4).tag(image.id)
                }.listStyle(.sidebar).frame(width: 278)
                Divider()
                if let current {
                    VStack(alignment: .leading, spacing: 10) {
                        FailureThumbnail(item: current, large: true)
                        Text(current.name).font(.headline).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                        Label(current.description, systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
                        if let type = current.type { Text("识别格式  " + type).font(.caption).foregroundStyle(.secondary) }
                        HStack {
                            Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([current.url]) }
                            Spacer()
                            Button("重试这一项") { confirm(current) }.disabled(!canRetry)
                        }
                    }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                } else { Text("请选择失败项").frame(maxWidth: .infinity).foregroundStyle(.secondary) }
            }
            Divider()
            HStack {
                Text(canRetry ? "只处理失败项，保留已核验照片。" : "请连接原任务的 iPhone 后重试。")
                    .foregroundStyle(.secondary)
                Spacer()
                Button(folders.count == 1 ? "重试本相簿全部失败项" : "重试全部失败项") { confirm(nil) }
                    .buttonStyle(.borderedProminent).disabled(!canRetry)
            }.padding(18)
        }.frame(width: 748, height: 500)
            .onAppear {
                images = folders.flatMap { model.failures($0) }
                selected = images.first?.id
            }
            .onChange(of: model.deviceID) { _, id in if id != device { dismiss() } }
            .alert("重试失败的图片？", isPresented: Binding(get: { retry != nil }, set: { if !$0 { retry = nil } }),
                   presenting: retry) { plan in
                Button("取消", role: .cancel) {}
                Button("确认重试") {
                    dismiss()
                    Task { await model.start(retry: plan) }
                }
            } message: { plan in
                Text("将向 \(model.currentName) 重试 \(plan.item == nil ? images.count : 1) 项。请保持 iPhone 解锁并将 PhotoBridge 留在前台。仅当系统拒绝重名时才会给 Mac 源文件追加随机后缀。")
            }
    }
}
