import UIKit
import Combine
import Foundation
import Photos

@MainActor
final class AlbumExportAccess: ObservableObject {
    @Published var allowed = false

    private struct Folder: Encodable {
        let id: String
        let title: String
    }

    private struct Album: Encodable {
        let id: String
        let title: String
        let folders: [Folder]
        let count: Int
    }

    private struct Request: Decodable {
        let operation: String
        let selection: [String]?
    }

    private struct Catalog: Encodable {
        let version = 1
        var albums: [Album] = []
        var error: String?
    }

    private struct Asset: Encodable {
        let id: String
        let resources: Int
    }

    private struct Resource: Encodable {
        let name: String
        let type: Int
        var source: Digest?
        var error: String?
    }

    private func checkAccess() throws {
        try Task.checkCancellation()
        guard allowed, PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
        else { throw Failure.library_error }
    }

    private func catalog(_ collections: PHFetchResult<PHCollection>, folders: [Folder] = [],
                         selection: Set<String>? = nil) throws -> [(Album, PHFetchResult<PHAsset>)] {
        guard folders.count <= 64 else { throw Failure.unresolved }
        var result: [(Album, PHFetchResult<PHAsset>)] = []
        for index in 0..<collections.count {
            try checkAccess()
            let object = collections.object(at: index)
            if let folder = object as? PHCollectionList, folder.collectionListType == .folder {
                let entry = Folder(id: folder.localIdentifier, title: folder.localizedTitle ?? "未命名文件夹")
                result += try catalog(PHCollection.fetchCollections(in: folder, options: nil),
                                      folders: folders + [entry], selection: selection)
            } else if let collection = object as? PHAssetCollection, collection.assetCollectionType == .album,
                      selection?.contains(collection.localIdentifier) != false {
                let options = PHFetchOptions()
                options.includeAllBurstAssets = true
                let assets = PHAsset.fetchAssets(in: collection, options: options)
                let entry = Album(id: collection.localIdentifier, title: collection.localizedTitle ?? "未命名相簿",
                                  folders: folders, count: assets.count)
                result.append((entry, assets))
            }
        }
        return result
    }

    func serve(_ channel: USBChannel, measure: (PayloadMeter?) -> Void,
               update: (String, Int, Int) -> Void) async {
        let encoder = JSONEncoder()
        func sendCatalog(_ result: Catalog) async throws {
            let data = try encoder.encode(result)
            guard data.count <= 64 * 1024 * 1024 else { throw Failure.unresolved }
            let size = 256 * 1024
            for offset in stride(from: 0, to: data.count, by: size) {
                try await channel.seal(data.subdata(in: offset..<min(offset + size, data.count)), limit: size)
            }
            try await channel.seal(Data())
        }

        var exporting = false
        defer { if exporting { measure(nil) } }
        do {
            var data = Data()
            while true {
                let frame = try await channel.open()
                if frame.isEmpty { break }
                guard data.count + frame.count <= 64 * 1024 * 1024 else { throw Failure.unresolved }
                data.append(frame)
            }
            let request = try JSONDecoder().decode(Request.self, from: data)
            let selection = Set(request.selection ?? [])
            let listing = request.operation == "list" && request.selection == nil
            guard listing || (request.operation == "export" && !selection.isEmpty &&
                              selection.count == request.selection?.count) else { throw Failure.unresolved }
            guard allowed, PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
                try await sendCatalog(Catalog(error: "请在 iPhone 上开启「允许导出」并授予照片完整访问权限。"))
                return
            }
            let albums = try catalog(PHCollection.fetchTopLevelUserCollections(with: nil),
                                     selection: listing ? nil : selection)
            if !listing && Set(albums.map { $0.0.id }) != selection {
                try await sendCatalog(Catalog(error: "所选相簿已变更，请在 Mac 上刷新相簿列表后重试。"))
                return
            }
            try await sendCatalog(Catalog(albums: albums.map { $0.0 }))
            guard !listing else { return }
            guard try await channel.open(timeout: 120) == Data("start".utf8) else { throw Failure.network }
            try checkAccess()
            exporting = true
            UIApplication.shared.isIdleTimerDisabled = true
            defer { UIApplication.shared.isIdleTimerDisabled = false }
            measure(channel.meter)
            let total = albums.reduce(0) { $0 + $1.0.count }
            var processed = 0
            var failed = 0
            update("正在导出到 Mac", 0, total)
            for (album, assets) in albums {
                for index in 0..<assets.count {
                    try checkAccess()
                    let object = assets.object(at: index)
                    let resources = PHAssetResource.assetResources(for: object)
                    try await channel.seal(encoder.encode(Asset(id: object.localIdentifier, resources: resources.count)))
                    for resource in resources {
                        try checkAccess()
                        try await sendResource(resource, channel: channel, encoder: encoder)
                    }
                    switch try await channel.open(timeout: 360) {
                    case Data("ok".utf8): break
                    case Data("failed".utf8): failed += 1
                    default: throw Failure.network
                    }
                    processed += 1
                    update("正在导出：" + album.title, processed, total)
                }
            }
            try await channel.seal(Data("end".utf8))
            let done = try await channel.open(timeout: 120)
            guard done == Data("done".utf8) else { throw Failure.network }
            update(failed == 0 ? "导出完成 · \(processed) 项" : "导出结束 · \(failed) 项有失败资源", 0, 0)
        } catch {
            if exporting && !Task.isCancelled { update("导出已中断，请查看 Mac 上的结果。", 0, 0) }
        }
    }

    private func sendResource(_ resource: PHAssetResource, channel: USBChannel, encoder: JSONEncoder) async throws {
        var info = Resource(name: resource.originalFilename, type: resource.type.rawValue)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pb-export-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let input: FileHandle
        do {
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: file, options: options)
            try checkAccess()
            info.source = try await Task.detached(priority: .utility) { try Digest.file(file) }.value
            input = try FileHandle(forReadingFrom: file)
        } catch {
            try checkAccess()
            info.source = nil
            info.error = "resource_read_failed"
            try await channel.seal(encoder.encode(info))
            return
        }
        defer { try? input.close() }
        try await channel.seal(encoder.encode(info))
        let size = 256 * 1024
        while let chunk = try input.read(upToCount: size), !chunk.isEmpty {
            try checkAccess()
            try await channel.seal(chunk, limit: size)
            channel.meter.add(chunk.count)
        }
        try await channel.seal(Data())
    }
}

#if DEBUG && targetEnvironment(simulator)
extension AlbumExportAccess {
    static func seedFixture() async throws {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let fixture = docs.appendingPathComponent("export-fixture")
        let ready = fixture.appendingPathComponent("ready")
        if FileManager.default.fileExists(atPath: ready.path) { return }
        let files = [fixture.appendingPathComponent("first/sample.jpg"),
                     fixture.appendingPathComponent("second/sample.jpg")]
        guard files.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { throw Failure.storage }
        try await PHPhotoLibrary.shared().performChanges {
            let images = files.map { url in
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, fileURL: url, options: nil)
                return request.placeholderForCreatedAsset!
            }
            let root = PHCollectionListChangeRequest.creationRequestForCollectionList(withTitle: "导出测试")
            let nested = PHCollectionListChangeRequest.creationRequestForCollectionList(withTitle: "第二层")
            let first = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "重名相簿")
            let second = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "跨相簿")
            let empty = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "空相簿")
            let omitted = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "不导出")
            first.addAssets(images as NSArray)
            second.addAssets([images[0]] as NSArray)
            omitted.addAssets([images[1]] as NSArray)
            root.addChildCollections([nested.placeholderForCreatedCollectionList] as NSArray)
            nested.addChildCollections([first.placeholderForCreatedAssetCollection, second.placeholderForCreatedAssetCollection,
                                        empty.placeholderForCreatedAssetCollection] as NSArray)
        }
        try Data().write(to: ready)
    }
}
#endif
