//
//  PhotosScanner.swift
//  Interlay
//
//  Scans the mounted phone filesystem for photos, indexes them, and caches
//  metadata to disk for instant subsequent loads.
//

import Foundation

nonisolated public final class PhotosScanner: Sendable {
    public static let shared = PhotosScanner()

    public static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "bmp", "tiff", "tif",
    ]

    private init() {}

    private func indexCacheURL(for deviceId: String) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("Interlay/PhotosIndex", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("\(deviceId).json")
    }

    /// Load previously cached photo list from disk (loads in ~1ms).
    public func loadCachedPhotos(for deviceId: String) -> [PhonePhoto]? {
        let file = indexCacheURL(for: deviceId)
        guard let data = try? Data(contentsOf: file),
            let list = try? JSONDecoder().decode([PhonePhoto].self, from: data)
        else {
            return nil
        }
        return list
    }

    /// Save photo list to disk cache.
    public func saveCachedPhotos(_ photos: [PhonePhoto], for deviceId: String) {
        let file = indexCacheURL(for: deviceId)
        guard let data = try? JSONEncoder().encode(photos) else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// Scan the mounted phone for photos, prioritizing DCIM/Camera, Pictures, and Download.
    public func scan(
        mountURL: URL,
        storageFolders: [String] = [],
        onBatch: (@Sendable ([PhonePhoto]) -> Void)? = nil
    ) async throws -> [PhonePhoto] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    var found: [PhonePhoto] = []
                    var seenPaths = Set<String>()
                    let roots = try FileManager.default.contentsOfDirectory(atPath: mountURL.path)
                    let volumes = try storageFolders.map { name -> URL in
                        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), roots.contains(name)
                        else { throw CocoaError(.fileReadUnknown) }
                        let url = mountURL.appendingPathComponent(name, isDirectory: true)
                        guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                            throw CocoaError(.fileReadUnknown)
                        }
                        return url
                    }
                    var subdirs: [URL] = []
                    for volume in volumes.isEmpty ? [mountURL] : volumes {
                        let folders = try FileManager.default.contentsOfDirectory(atPath: volume.path)
                        for name in ["DCIM", "Pictures", "Download"] where folders.contains(name) {
                            subdirs.append(volume.appendingPathComponent(name, isDirectory: true))
                        }
                    }
                    let keys: [URLResourceKey] = [
                        .isSymbolicLinkKey, .nameKey, .isDirectoryKey, .fileSizeKey,
                        .contentModificationDateKey,
                    ]

                    for folderURL in subdirs {
                        var directories = [folderURL]
                        var batch: [PhonePhoto] = []

                        while let directory = directories.popLast() {
                            if try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
                                continue
                            }
                            let files = try FileManager.default.contentsOfDirectory(
                                at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
                            for fileURL in files {
                                let values = try fileURL.resourceValues(forKeys: Set(keys))
                                if values.isSymbolicLink == true { continue }
                                if values.isDirectory == true {
                                    directories.append(fileURL)
                                    continue
                                }
                                let ext = fileURL.pathExtension.lowercased()
                                guard Self.supportedExtensions.contains(ext) else { continue }

                                let path = fileURL.path
                                guard !seenPaths.contains(path) else { continue }
                                seenPaths.insert(path)

                                let name = values.name ?? fileURL.lastPathComponent
                                let relPath = fileURL.path.replacingOccurrences(of: mountURL.path + "/", with: "")
                                let size = Int64(values.fileSize ?? 0)
                                let date = values.contentModificationDate ?? .distantPast

                                // Identify friendly folder name (e.g. Screenshots, Camera, WhatsApp)
                                let parentFolder = fileURL.deletingLastPathComponent().lastPathComponent
                                let folderName =
                                    (parentFolder.lowercased() == "camera" || parentFolder.lowercased() == "dcim")
                                    ? "Camera"
                                    : parentFolder

                                let photo = PhonePhoto(
                                    id: relPath,
                                    name: name,
                                    relativePath: relPath,
                                    fullPath: path,
                                    fileSize: size,
                                    modifiedDate: date,
                                    folder: folderName
                                )

                                batch.append(photo)

                                if batch.count >= 60 {
                                    found.append(contentsOf: batch)
                                    let currentBatch = batch
                                    batch.removeAll()
                                    onBatch?(currentBatch)
                                }
                            }

                        }
                        if !batch.isEmpty {
                            found.append(contentsOf: batch)
                            let currentBatch = batch
                            onBatch?(currentBatch)
                        }
                    }

                    // Sort descending by modified date (newest first)
                    found.sort { $0.modifiedDate > $1.modifiedDate }
                    continuation.resume(returning: found)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}
