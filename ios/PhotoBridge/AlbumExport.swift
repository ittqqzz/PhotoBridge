import UIKit
import Combine
import Foundation
import Photos
#if DEBUG && targetEnvironment(simulator)
import AVFoundation
#endif

@MainActor
final class AlbumExportAccess: ObservableObject {
    private static let unfiledID = "PhotoBridge/library/unfiled"
    @Published var allowed = false
    private let meter = PayloadMeter()
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var active = Set<UUID>()
    private var batch = ""
    private var processed = 0
    private var failed = 0
    var transferring: Bool { !active.isEmpty }

    func start(_ channel: USBChannel, measure: @escaping (PayloadMeter?) -> Void,
               update: @escaping (String, Int, Int) -> Void) {
        guard tasks.count < 8 else { return }
        let id = UUID()
        tasks[id] = Task {
            defer { tasks.removeValue(forKey: id) }
            await serve(channel, id: id, measure: measure, update: update)
        }
    }

    func cancel() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        active.removeAll()
        batch = ""
    }

    private struct Folder: Encodable {
        let id: String
        let title: String
    }

    private struct Album: Encodable {
        let id: String
        let title: String
        let folders: [Folder]
        let count: Int
        var unfiled = false
        var members: [Member]?
    }

    private enum Assets {
        case album(PHFetchResult<PHAsset>)
        case library([PHAsset])

        var count: Int {
            switch self {
            case .album(let result): return result.count
            case .library(let assets): return assets.count
            }
        }

        subscript(_ index: Int) -> PHAsset {
            switch self {
            case .album(let result): return result.object(at: index)
            case .library(let assets): return assets[index]
            }
        }
    }

    private struct Request: Decodable {
        let version: Int?
        let operation: String
        let selection: [String]?
        let includeUnfiled: Bool?
        let members: [Member]?
        let batch: String?
        let total: Int?
    }

    private struct Member: Codable, Equatable {
        let id: String
        let revision: String

        init(_ asset: PHAsset) {
            id = asset.localIdentifier
            revision = asset.modificationDate.map { String($0.timeIntervalSinceReferenceDate.bitPattern, radix: 16) } ?? ""
        }
    }

    private struct Catalog: Encodable {
        var version = 2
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
                         selection: Set<String>? = nil) throws -> [(Album, Assets)] {
        guard folders.count <= 64 else { throw Failure.unresolved }
        var result: [(Album, Assets)] = []
        for index in 0..<collections.count {
            try checkAccess()
            let object = collections.object(at: index)
            if let folder = object as? PHCollectionList, folder.collectionListType == .folder {
                let entry = Folder(id: folder.localIdentifier, title: folder.localizedTitle ?? "未命名文件夹")
                result += try catalog(PHCollection.fetchCollections(in: folder, options: nil),
                                      folders: folders + [entry], selection: selection)
            } else if let collection = object as? PHAssetCollection, collection.assetCollectionType == .album,
                      selection?.contains(collection.localIdentifier) != false {
                result.append(album(collection, folders: folders))
            }
        }
        return result
    }

    private func exportAssetOptions() -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.includeHiddenAssets = false
        options.includeAssetSourceTypes = [.typeUserLibrary, .typeCloudShared, .typeiTunesSynced]
        return options
    }

    private func album(_ collection: PHAssetCollection, folders: [Folder] = []) -> (Album, Assets) {
        let assets = PHAsset.fetchAssets(in: collection, options: exportAssetOptions())
        return (Album(id: collection.localIdentifier, title: collection.localizedTitle ?? "未命名相簿",
                      folders: folders, count: assets.count), .album(assets))
    }

    private func unfiledAssets(in collections: PHFetchResult<PHAssetCollection>) async throws -> [PHAsset] {
        let options = exportAssetOptions()
        var filed = Set<String>()
        for index in 0..<collections.count {
            try checkAccess()
            let members = PHAsset.fetchAssets(in: collections.object(at: index), options: options)
            for member in 0..<members.count {
                if member.isMultiple(of: 512) {
                    await Task.yield()
                    try checkAccess()
                }
                filed.insert(members.object(at: member).localIdentifier)
            }
        }

        let library = PHAsset.fetchAssets(with: options)
        var unfiled: [PHAsset] = []
        for index in 0..<library.count {
            if index.isMultiple(of: 512) {
                await Task.yield()
                try checkAccess()
            }
            let asset = library.object(at: index)
            if (asset.mediaType == .image || asset.mediaType == .video) && !filed.contains(asset.localIdentifier) {
                unfiled.append(asset)
            }
        }
        return unfiled
    }

    private func exportCatalog(selection: Set<String>?, includeUnfiled: Bool) async throws -> [(Album, Assets)] {
        let albumIDs = selection?.subtracting([Self.unfiledID])
        var result: [(Album, Assets)] = []
        if albumIDs?.isEmpty != true {
            result = try catalog(PHCollection.fetchTopLevelUserCollections(with: nil), selection: albumIDs)
        }
        let wantsUnfiled = selection?.contains(Self.unfiledID) ?? includeUnfiled
        var listed = Set(result.map { $0.0.id })
        guard wantsUnfiled || albumIDs != nil && albumIDs != listed else { return result }
        let collections = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        for index in 0..<collections.count {
            try checkAccess()
            let collection = collections.object(at: index)
            if albumIDs?.contains(collection.localIdentifier) != false, listed.insert(collection.localIdentifier).inserted {
                result.append(album(collection))
            }
        }
        if wantsUnfiled {
            let assets = try await unfiledAssets(in: collections)
            result.insert((Album(id: Self.unfiledID, title: "未归入相簿", folders: [],
                                 count: assets.count, unfiled: true), .library(assets)), at: 0)
        }
        return result
    }

    private func serve(_ channel: USBChannel, id: UUID, measure: (PayloadMeter?) -> Void,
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

        var disconnected = false
        defer {
            if active.remove(id) != nil && active.isEmpty {
                measure(nil)
                if disconnected && !Task.isCancelled { update("导出已中断，请在 Mac 继续导出。", 0, 0) }
            }
        }
        do {
            var data = Data()
            while true {
                let frame = try await channel.open()
                if frame.isEmpty { break }
                guard data.count + frame.count <= 64 * 1024 * 1024 else { throw Failure.unresolved }
                data.append(frame)
            }
            let request = try JSONDecoder().decode(Request.self, from: data)
            guard request.version == 2 else {
                try await sendCatalog(Catalog(version: 1, error: "请将 Mac 端 PhotoBridge 更新到 0.9.2 或以上版本。"))
                return
            }
            guard allowed, PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
                try await sendCatalog(Catalog(error: "请在 iPhone 上开启「允许导出」并授予照片完整访问权限。"))
                return
            }
            let selection = Set(request.selection ?? [])
            let listing = request.operation == "list"
            guard listing || (!selection.isEmpty && selection.count == request.selection?.count) else { throw Failure.unresolved }
            let albums = try await exportCatalog(selection: listing ? nil : selection,
                                                  includeUnfiled: request.includeUnfiled == true)
            if !listing && Set(albums.map { $0.0.id }) != selection {
                try await sendCatalog(Catalog(error: "所选相簿已变更，请在 Mac 上刷新相簿列表后重试。"))
                return
            }
            if listing {
                try await sendCatalog(Catalog(albums: albums.map { $0.0 }))
                return
            }
            if request.operation == "plan" {
                var planned: [Album] = []
                for (var album, assets) in albums {
                    var members: [Member] = []
                    for i in 0..<assets.count {
                        try checkAccess()
                        members.append(Member(assets[i]))
                    }
                    album.members = members
                    planned.append(album)
                }
                try await sendCatalog(Catalog(albums: planned))
                return
            }
            guard request.operation == "album", albums.count == 1, let members = request.members, !members.isEmpty,
                  let batchID = request.batch, let total = request.total, total >= members.count
            else { throw Failure.unresolved }
            let (album, assets) = albums[0]
            let wanted = Set(members.map(\.id))
            guard wanted.count == members.count else { throw Failure.unresolved }
            var current: [String: PHAsset] = [:]
            for i in 0..<assets.count {
                let asset = assets[i]
                if wanted.contains(asset.localIdentifier) { current[asset.localIdentifier] = asset }
            }
            guard members.allSatisfy({ member in current[member.id].map(Member.init) == member }) else {
                try await sendCatalog(Catalog(error: "相簿成员或原件已变更，请在 Mac 上继续导出以刷新清单。"))
                return
            }
            try await sendCatalog(Catalog(albums: [album]))
            guard try await channel.open(timeout: 120) == Data("start".utf8) else { throw Failure.network }
            try checkAccess()
            if batch != batchID {
                for lane in active { tasks.removeValue(forKey: lane)?.cancel() }
                active.removeAll()
                batch = batchID
                processed = 0
                failed = 0
            }
            if active.isEmpty {
                measure(meter)
            }
            active.insert(id)
            update("正在导出：" + album.title, processed, total)
            for member in members {
                try checkAccess()
                guard let asset = current[member.id] else { throw Failure.unresolved }
                let resources = PHAssetResource.assetResources(for: asset)
                try await channel.seal(encoder.encode(Asset(id: member.id, resources: resources.count)))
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
            try await channel.seal(Data("end".utf8))
            guard try await channel.open(timeout: 120) == Data("done".utf8) else { throw Failure.network }
            if processed == total {
                update(failed == 0 ? "导出完成 · \(processed) 项" : "导出结束 · \(failed) 项有失败资源", 0, 0)
            }
        } catch {
            disconnected = true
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
        let offset = try JSONDecoder().decode(Int64.self, from: try await channel.open(timeout: 360))
        if offset == -1 { return }
        guard let source = info.source, offset >= 0, offset <= source.size else { throw Failure.network }
        try input.seek(toOffset: UInt64(offset))
        let size = 256 * 1024
        while let chunk = try input.read(upToCount: size), !chunk.isEmpty {
            try checkAccess()
            try await channel.seal(chunk, limit: size)
            meter.add(chunk.count)
        }
        try await channel.seal(Data())
    }
}

#if DEBUG && targetEnvironment(simulator)
extension AlbumExportAccess {
    private static func makeFixtureVideo(_ url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(input) else { throw Failure.storage }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure.storage }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw Failure.storage }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let address = CVPixelBufferGetBaseAddress(buffer) {
            memset(address, 55, CVPixelBufferGetDataSize(buffer))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        for frame in 0..<8 {
            for _ in 0..<100 {
                if input.isReadyForMoreMediaData { break }
                if writer.status != .writing { throw writer.error ?? Failure.storage }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard input.isReadyForMoreMediaData,
                  adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 8))
            else { throw writer.error ?? Failure.storage }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.storage }
    }

    static func seedFixture() async throws {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let fixture = docs.appendingPathComponent("export-fixture")
        let ready = fixture.appendingPathComponent("ready")
        if FileManager.default.fileExists(atPath: ready.path) { return }
        let files = [fixture.appendingPathComponent("first/sample.jpg"),
                     fixture.appendingPathComponent("second/sample.jpg"),
                     fixture.appendingPathComponent("first/large.png")]
        guard files.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { throw Failure.storage }
        let loosePhoto = fixture.appendingPathComponent("unfiled.jpg")
        let looseVideo = fixture.appendingPathComponent("unfiled.mov")
        if FileManager.default.fileExists(atPath: looseVideo.path) { try FileManager.default.removeItem(at: looseVideo) }
        try await makeFixtureVideo(looseVideo)
        var unfiledIDs: [String] = []
        var filedIDs: [String] = []
        let baseline = PHAsset.fetchAssets(with: nil)
        try await PHPhotoLibrary.shared().performChanges {
            if baseline.count > 0 {
                let baselineAlbum = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "模拟器已有项目")
                baselineAlbum.addAssets(baseline)
            }
            let images = files.map { url in
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .photo, fileURL: url, options: nil)
                return request.placeholderForCreatedAsset!
            }
            for (url, kind) in [(loosePhoto, PHAssetResourceType.photo), (looseVideo, .video)] {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: kind, fileURL: url, options: nil)
                unfiledIDs.append(request.placeholderForCreatedAsset!.localIdentifier)
            }
            filedIDs = images.map(\.localIdentifier)
            let root = PHCollectionListChangeRequest.creationRequestForCollectionList(withTitle: "导出测试")
            let nested = PHCollectionListChangeRequest.creationRequestForCollectionList(withTitle: "第二层")
            let first = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "重名相簿")
            let second = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "跨相簿")
            let empty = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "空相簿")
            let queued = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "导出队列")
            let later = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "后续相簿")
            let omitted = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: "不导出")
            first.addAssets(images as NSArray)
            second.addAssets([images[0]] as NSArray)
            queued.addAssets([images[0]] as NSArray)
            later.addAssets([images[1]] as NSArray)
            omitted.addAssets([images[1]] as NSArray)
            root.addChildCollections([nested.placeholderForCreatedCollectionList] as NSArray)
            nested.addChildCollections([first.placeholderForCreatedAssetCollection, second.placeholderForCreatedAssetCollection,
                                        queued.placeholderForCreatedAssetCollection, later.placeholderForCreatedAssetCollection,
                                        empty.placeholderForCreatedAssetCollection] as NSArray)
        }
        try JSONEncoder().encode(["unfiled": unfiledIDs, "filed": filedIDs]).write(to: ready, options: .atomic)
    }
}
#endif
