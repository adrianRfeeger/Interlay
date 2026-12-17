//
//  PhotoThumbnailService.swift
//  Interlay
//
//  High-performance thumbnail generation and caching for phone photos.
//  Uses ImageIO downsampling, decompressed memory caching, and bounded
//  background concurrency so large photos over NFS scroll with zero UI lag.
//

import AppKit
import CryptoKit
import Foundation
import ImageIO

nonisolated public final class PhotoThumbnailService: @unchecked Sendable {
    public static let shared = PhotoThumbnailService()

    private let memoryCache = NSCache<NSString, NSImage>()
    private let lock = NSLock()
    private var inFlight: [String: Task<NSImage?, Never>] = [:]

    /// Limit concurrent NFS network reads to 4 workers to prevent overloading phone NFS server.
    private static let nfsLimiter = ConcurrencyLimiter(limit: 4)

    private init() {
        memoryCache.countLimit = 2000
        memoryCache.totalCostLimit = 128 * 1024 * 1024 // 128 MB
    }

    private func cacheDirectory(for deviceId: String) -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("Interlay/Thumbnails/\(deviceId)", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    // Relative paths repeat across devices. Include the revision and requested size
    // in the same identity for memory, disk and in-flight requests.
    func key(for photo: PhonePhoto, deviceId: String, maxPixelSize: CGFloat = 320) -> String {
        let fields = [deviceId, photo.id, String(photo.modifiedDate.timeIntervalSince1970),
                      String(photo.fileSize), String(Double(maxPixelSize))]
        let digest = SHA256.hash(data: Data(fields.joined(separator: "\0").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func cachedThumbnail(for photo: PhonePhoto, deviceId: String, maxPixelSize: CGFloat = 320) -> NSImage? {
        memoryCache.object(forKey: key(for: photo, deviceId: deviceId, maxPixelSize: maxPixelSize) as NSString)
    }

    /// Retrieve or generate a downsampled thumbnail.
    /// Fast-path returns from RAM; background tasks load from disk or generate from phone NFS.
    public func thumbnail(for photo: PhonePhoto, deviceId: String, maxPixelSize: CGFloat = 320) async -> NSImage? {
        let id = key(for: photo, deviceId: deviceId, maxPixelSize: maxPixelSize)
        let cacheKey = id as NSString
        if let cached = memoryCache.object(forKey: cacheKey) {
            return cached
        }

        let diskFile = cacheDirectory(for: deviceId).appendingPathComponent(id + ".jpg")

        // Deduplicate in-flight requests
        let (task, owner) = lock.withLock { () -> (Task<NSImage?, Never>, Bool) in
            if let running = inFlight[id] { return (running, false) }
            let task = Task.detached(priority: .userInitiated) { () -> NSImage? in
                // Step 1: Check disk cache and decompress immediately on background thread
                if FileManager.default.fileExists(atPath: diskFile.path),
                   let source = CGImageSourceCreateWithURL(diskFile as CFURL, nil),
                   let cgImage = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) {
                    let diskImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                    return diskImage
                }

                guard !Task.isCancelled else { return nil }

                // Step 2: Generate thumbnail across NFS using bounded concurrency limiter
                return await Self.nfsLimiter.withPermit {
                    guard !Task.isCancelled else { return nil }
                    return Self.generateThumbnail(from: photo.url, diskFile: diskFile, maxPixelSize: maxPixelSize)
                }
            }

            inFlight[id] = task
            return (task, true)
        }

        let image = await task.value
        if owner {
            if let image { memoryCache.setObject(image, forKey: cacheKey) }
            lock.withLock { inFlight[id] = nil }
        }
        return image
    }

    private static func generateThumbnail(from sourceURL: URL, diskFile: URL, maxPixelSize: CGFloat) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
            return nil
        }

        // Fast path: Use embedded thumbnail if present; create only if absent
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        // Save decompressed thumbnail to disk cache atomically for instant future reads
        let rep = NSBitmapImageRep(cgImage: cgImage)
        if let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82]) {
            try? jpegData.write(to: diskFile, options: .atomic)
        }

        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}

// MARK: - Concurrency Limiter Actor

actor ConcurrencyLimiter {
    private let limit: Int
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.limit = limit
    }

    func withPermit<T: Sendable>(_ operation: @Sendable () async -> T) async -> T {
        await acquire()
        defer { release() }
        return await operation()
    }

    private func acquire() async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            running -= 1
        }
    }
}
