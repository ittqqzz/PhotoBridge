import AppKit
import SwiftUI

struct AlbumExportReport: Decodable, Sendable {
    struct Album: Identifiable, Decodable, Sendable {
        struct Folder: Decodable, Sendable {
            let title: String
        }
        let id, title: String
        let folders: [Folder]?
        let count: Int
        let path: String?
        let assets: [Asset]

        var hierarchy: String { ((folders ?? []).map(\.title) + [title]).joined(separator: " / ") }
        var verified: Int { assets.filter { $0.error == nil }.count }
        var failed: Int { assets.filter { $0.error != nil && $0.error != "incomplete" }.count }
        var pending: Int { max(0, count - verified - failed) }
    }

    struct Asset: Identifiable, Decodable, Sendable {
        let id: String
        let error: String?
        let resources: [Resource]

        var title: String { resources.first(where: { !$0.name.isEmpty })?.name ?? "未取得文件名" }
    }

    struct Resource: Decodable, Sendable {
        struct Proof: Decodable, Sendable {
            let sha256: String
            let size: Int64
        }
        let name: String
        let path, error: String?
        let source, received, readback: Proof?
    }

    let started, finished, transport: String
    let outcome: AlbumExportOutcome
    let albums: [Album]

    static func read(_ url: URL) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: url, options: .mappedIfSafe))
    }

    static func files(in destination: URL) -> [URL] {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let state = destination.appendingPathComponent(".photobridge-export", isDirectory: true)
        func isDirectory(_ url: URL) -> Bool {
            guard let values = try? url.resourceValues(forKeys: keys) else { return false }
            return values.isDirectory == true && values.isSymbolicLink != true
        }
        var folders = [destination]
        if isDirectory(state), let devices = try? manager.contentsOfDirectory(at: state, includingPropertiesForKeys: Array(keys)) {
            folders += devices.filter(isDirectory).map { $0.appendingPathComponent("reports", isDirectory: true) }.filter(isDirectory)
        }
        let reports = folders.flatMap {
            (try? manager.contentsOfDirectory(at: $0, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])) ?? []
        }.compactMap { url -> (URL, Date)? in
            guard url.lastPathComponent.hasPrefix("PhotoBridge 导出报告 "), url.pathExtension == "json",
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            return (url, values.contentModificationDate ?? .distantPast)
        }
        return reports.sorted { lhs, rhs in
            lhs.1 == rhs.1 ? lhs.0.lastPathComponent > rhs.0.lastPathComponent : lhs.1 > rhs.1
        }.map(\.0)
    }

    static func displayDate(_ value: String) -> String {
        let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
            ?? (try? Date.ISO8601FormatStyle().parse(value))
        return date?.formatted(date: .abbreviated, time: .shortened) ?? value
    }

    static func displayName(_ url: URL) -> String {
        String(url.deletingPathExtension().lastPathComponent.dropFirst("PhotoBridge 导出报告 ".count))
    }

    static func reason(_ error: String) -> String {
        switch error {
        case "no_resources": return "未取得原始资源"
        case "resource_failed": return "部分文件未通过校验"
        case "resource_read_failed": return "iPhone 未能读取原始资源"
        case "transfer_mismatch": return "传输校验不一致"
        case "readback_mismatch": return "Mac 落盘回读校验不一致"
        case "incomplete": return "传输中断，待继续"
        default: return error
        }
    }
}

struct AlbumExportReportView: View {
    let report: AlbumExportReport
    let destination: URL?
    @State private var selectedAlbum: String?
    @State private var issuesOnly = false

    private var album: AlbumExportReport.Album? {
        report.albums.first { $0.id == selectedAlbum } ?? report.albums.first
    }

    private func metric(_ label: String, _ value: Int, symbol: String, tone: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label { Text(label) } icon: { Image(systemName: symbol).foregroundStyle(tone) }
                .font(.callout.weight(.medium)).foregroundStyle(.secondary)
            Text(value, format: .number)
                .font(.system(size: 27, weight: .semibold, design: .rounded)).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(15)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Label(report.outcome.title, systemImage: report.outcome.status == "complete" ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.title2.weight(.semibold))
                    .symbolRenderingMode(.multicolor)
                Spacer()
                Text(AlbumExportReport.displayDate(report.started) + " – " + AlbumExportReport.displayDate(report.finished))
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let destination {
                HStack {
                    Label(destination.path, systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle).help(destination.path)
                    Spacer()
                    Text(report.transport == "usb" ? "USB 数据线" : "测试连接")
                    Button("在 Finder 中显示") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: destination.path) }
                }.font(.callout).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                metric("已核验项目", report.outcome.verified, symbol: "checkmark.circle", tone: .green)
                metric("复用项目", report.outcome.reused ?? 0, symbol: "arrow.counterclockwise", tone: .accentColor)
                metric("失败项目", report.outcome.failed, symbol: "exclamationmark.circle", tone: .orange)
                metric("待完成项目", report.outcome.pending, symbol: "clock", tone: .secondary)
            }
            HStack(spacing: 18) {
                Text("\(report.albums.count) 本相簿")
                Text("\(report.outcome.files) 个已校验文件")
                if let bytes = report.outcome.bytes {
                    Text("文件大小 " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                }
                if let moved = report.outcome.transferredBytes {
                    Text("本轮传输 " + ByteCountFormatter.string(fromByteCount: moved, countStyle: .file))
                }
            }.font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            if let error = report.outcome.error, !error.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            }
        }
    }

    private func tableRow(title: String, path: String, values: [String], warning: Bool = false) -> some View {
        HStack(spacing: 12) {
            Text(title).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).help(title)
            Text(path).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading).help(path)
            ForEach(values.indices, id: \.self) { index in
                Text(values[index]).monospacedDigit().frame(width: 56, alignment: .trailing)
                    .foregroundStyle(warning && index == 2 ? Color.orange : .secondary)
            }
        }.padding(.horizontal, 13).padding(.vertical, 9)
    }

    private var table: some View {
        VStack(spacing: 0) {
            tableRow(title: "相簿", path: "导出目录", values: ["总数", "已核验", "失败", "待完成"])
                .font(.callout.weight(.medium)).foregroundStyle(.secondary)
                .background(Color.primary.opacity(0.04))
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(report.albums) { item in
                        Button {
                            selectedAlbum = item.id
                        } label: {
                            tableRow(title: item.hierarchy, path: item.path ?? "—",
                                     values: [item.count, item.verified, item.failed, item.pending].map { $0.formatted() },
                                     warning: item.failed > 0)
                                .font(.callout)
                                .background(album?.id == item.id ? Color.accentColor.opacity(0.10) : .clear)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(album?.id == item.id ? .isSelected : [])
                        Divider()
                    }
                }
            }
        }
    }

    private func proofRow(_ label: String, _ proof: AlbumExportReport.Resource.Proof?) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label).frame(width: 86, alignment: .leading).foregroundStyle(.secondary)
            if let proof {
                Text(proof.sha256).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Text("\(proof.size.formatted()) 字节").fixedSize()
            } else {
                Text("未取得").foregroundStyle(.secondary)
            }
        }.font(.system(.caption, design: .monospaced))
    }

    private func fileDetails(_ asset: AlbumExportReport.Asset) -> some View {
        DisclosureGroup {
            if asset.resources.isEmpty, let error = asset.error {
                Text(AlbumExportReport.reason(error)).font(.callout).foregroundStyle(.orange)
            }
            ForEach(Array(asset.resources.enumerated()), id: \.offset) { _, resource in
                VStack(alignment: .leading, spacing: 4) {
                    Text(resource.path ?? resource.name).font(.callout.weight(.medium)).textSelection(.enabled)
                    if let error = resource.error {
                        Text(AlbumExportReport.reason(error)).font(.caption).foregroundStyle(.orange)
                    }
                    proofRow("iPhone 原件", resource.source)
                    proofRow("USB 接收", resource.received)
                    proofRow("Mac 回读", resource.readback)
                }.padding(.vertical, 5)
            }
        } label: {
            HStack {
                Text(asset.title).lineLimit(1)
                Spacer()
                if let error = asset.error {
                    Text(AlbumExportReport.reason(error)).foregroundStyle(.orange)
                } else {
                    Text("已核验 · \(asset.resources.count) 个文件").foregroundStyle(.secondary)
                }
            }.font(.callout)
        }
    }

    private func detail(_ album: AlbumExportReport.Album) -> some View {
        let assets = issuesOnly ? album.assets.filter { $0.error != nil } : album.assets
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(album.title).font(.headline).lineLimit(1)
                Spacer()
                Toggle("只看失败和中断", isOn: $issuesOnly).toggleStyle(.checkbox).disabled(album.assets.isEmpty)
            }
            if assets.isEmpty {
                Text(issuesOnly ? "此相簿没有失败或中断记录。" : "此相簿没有文件明细。")
                    .font(.callout).foregroundStyle(.secondary).padding(.vertical, 9)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(assets) { asset in
                            fileDetails(asset).padding(.vertical, 6)
                            Divider()
                        }
                    }.padding(.trailing, 12)
                }
            }
        }.padding(12).frame(minHeight: 115, maxHeight: .infinity)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            overview
            Text("相簿明细").font(.headline)
            VSplitView {
                table.frame(minHeight: 120)
                if let album { detail(album) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.09)).allowsHitTesting(false))
        }
        .padding(.horizontal, 24).padding(.vertical, 18)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: album?.id, initial: true) { _, _ in
            issuesOnly = album?.assets.contains { $0.error != nil } == true
        }
    }
}
