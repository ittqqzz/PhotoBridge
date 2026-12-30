import Foundation
import Photos
import UniformTypeIdentifiers
import ImageIO

final class PhotoLibrary: Library {
    #if targetEnvironment(simulator)
    let mode = "simulator"
    #else
    let mode = "usb"
    #endif

    // Only ordinary writable albums can be targets. Leave their title,
    // parent collection, assets, and ordering entirely under Photos' control.
    func existingAlbum(_ node: Node) throws -> String? {
        let all = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        var found: [PHAssetCollection] = []
        all.enumerateObjects { album, _, stop in
            if album.localizedTitle == node.title {
                found.append(album)
                if found.count > 1 { stop.pointee = true }
            }
        }
        guard let target = found.first else { return nil }
        guard found.count == 1, target.assetCollectionSubtype == .albumRegular,
              target.canPerform(.addContent) else { throw Failure.album_conflict }
        return target.localIdentifier
    }

    func existingPhotos(in id: String, names: Set<String>) throws -> [String: [String]] {
        guard !names.isEmpty else { return [:] }
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
        else { throw Failure.album_conflict }
        var matches: [String: [String]] = [:]
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        let assets = PHAsset.fetchAssets(in: album, options: options)
        assets.enumerateObjects { asset, _, _ in
            guard asset.mediaType == .image else { return }
            let resources = PHAssetResource.assetResources(for: asset)
            for original in resources where original.type == .photo && names.contains(original.originalFilename) {
                matches[original.originalFilename, default: []].append(asset.localIdentifier)
            }
        }
        return matches
    }

    func createAlbum(_ node: Node, record: @escaping (String) -> Void) throws {
        do {
            try PHPhotoLibrary.shared().performChangesAndWait {
                let change = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: node.title)
                record(change.placeholderForCreatedAssetCollection.localIdentifier)
            }
        } catch { throw Failure.library_error }
    }

    func checkAlbum(_ node: Node, id: String) throws {
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { throw Failure.album_conflict }
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject,
              album.localizedTitle == node.title else { throw Failure.history_changed }
        guard album.assetCollectionType == .album,
              album.assetCollectionSubtype == .albumRegular, album.canPerform(.addContent)
        else { throw Failure.album_conflict }
    }

    func createAsset(_ item: Item, file: URL, album: String, record: @escaping (String) -> Void) throws {
        guard let target = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [album], options: nil).firstObject,
              target.localizedTitle == item.route.first?.title, target.assetCollectionSubtype == .albumRegular,
              target.canPerform(.addContent) else { throw Failure.album_conflict }
        // Keep file-backed imports. Data-based creation can rewrite JPEGs.
        // Give Photos a correctly suffixed hard link while keeping both the
        // resumable staging path and the original display name unchanged.
        let source = try ImageFormats.source(file)
        guard let type = CGImageSourceGetType(source) as String? else { throw Failure.bad_image }
        var resource = file
        if let ext = UTType(type)?.preferredFilenameExtension,
           ext != file.pathExtension, ext.allSatisfy({ $0.isLetter || $0.isNumber }) {
            let alias = file.appendingPathExtension("import").appendingPathExtension(ext)
            if FileManager.default.fileExists(atPath: alias.path) { try FileManager.default.removeItem(at: alias) }
            try FileManager.default.linkItem(at: file, to: alias)
            resource = alias
        }
        defer { if resource != file { try? FileManager.default.removeItem(at: resource) } }
        let original = resource
        do {
            try PHPhotoLibrary.shared().performChangesAndWait {
                guard let add = PHAssetCollectionChangeRequest(for: target) else { return }
                let options = PHAssetResourceCreationOptions()
                options.originalFilename = item.name
                if #available(iOS 26, *), let contentType = UTType(type) {
                    options.contentType = contentType
                } else {
                    options.uniformTypeIdentifier = type
                }
                options.shouldMoveFile = false
                let create = PHAssetCreationRequest.forAsset()
                create.addResource(with: .photo, fileURL: original, options: options)
                if let placeholder = create.placeholderForCreatedAsset {
                    record(placeholder.localIdentifier)
                    add.addAssets([placeholder] as NSArray)
                }
            }
        } catch {
            // performChangesAndWait failed atomically. Only a definite
            // file-exists result permits a second transaction.
            let failure = error as NSError
            if failure.domain == PHPhotosErrorDomain && failure.code == PHPhotosError.Code.invalidResource.rawValue {
                throw Failure.photo_rejected
            }
            var cause: NSError? = failure
            for _ in 0..<6 {
                guard let reason = cause else { break }
                if (reason.domain == NSCocoaErrorDomain && reason.code == NSFileWriteFileExistsError)
                    || (reason.domain == NSPOSIXErrorDomain && reason.code == Int(EEXIST)) {
                    throw Failure.name_conflict
                }
                cause = reason.userInfo[NSUnderlyingErrorKey] as? NSError
            }
            throw Failure.library_error
        }
    }

    func readback(_ item: Item, asset: String, album: String) async throws -> Readback {
        guard let object = PHAsset.fetchAssets(withLocalIdentifiers: [asset], options: nil).firstObject
        else { throw Failure.unresolved }
        let originals = PHAssetResource.assetResources(for: object).filter { $0.type == .photo }
        guard originals.count == 1, let original = originals.first else { throw Failure.unresolved }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        let result: Digest = try await withCheckedThrowingContinuation { continuation in
            let stream = DigestStream()
            PHAssetResourceManager.default().requestData(for: original, options: options) { data in
                stream.append(data)
            } completionHandler: { error in
                if error != nil { continuation.resume(throwing: Failure.library_error) }
                else { continuation.resume(returning: stream.finish()) }
            }
        }
        let albums = PHAssetCollection.fetchAssetCollectionsContaining(object, with: .album, options: nil)
        var member = false
        albums.enumerateObjects { value, _, stop in
            if value.localIdentifier == album {
                member = true
                stop.pointee = true
            }
        }
        return Readback(digest: result, member: member, originalName: original.originalFilename == item.name)
    }
}
