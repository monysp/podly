import SwiftUI
import AppKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers
import ImageIO

// MARK: - Online Lookup (Apple Music search + LRCLIB lyrics)

struct OnlineMatch: Identifiable, Equatable {
    let id: Int
    let title: String
    let artist: String
    let album: String
    let genre: String
    let year: String
    let track: String
    let artworkURL: URL?
    let thumbnailURL: URL?

    var subtitle: String {
        album.isEmpty ? artist : "\(artist) — \(album)"
    }

    init?(itunes d: [String: Any]) {
        guard let title = d["trackName"] as? String,
              let artist = d["artistName"] as? String
        else { return nil }

        self.title = title
        self.artist = artist
        id = d["trackId"] as? Int ?? Int.random(in: 1...Int.max)
        album = d["collectionName"] as? String ?? ""
        genre = d["primaryGenreName"] as? String ?? ""
        year = String((d["releaseDate"] as? String ?? "").prefix(4))

        let number = d["trackNumber"] as? Int ?? 0
        let total = d["trackCount"] as? Int ?? 0
        track = number == 0 ? "" : (total > 0 ? "\(number)/\(total)" : "\(number)")

        let small = d["artworkUrl100"] as? String
        thumbnailURL = small.flatMap { URL(string: $0) }
        artworkURL = small.flatMap {
            URL(string: $0.replacingOccurrences(of: "100x100bb", with: "1200x1200bb"))
        }
    }

    func looksLike(title other: String) -> Bool {
        let a = Self.normalize(title)
        let b = Self.normalize(other)
        return !a.isEmpty && !b.isEmpty && (a.contains(b) || b.contains(a))
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }
}

struct PreparedCover: Sendable {
    let path: String
    let data: Data
}

enum OnlineLookup {
    struct Lyrics {
        var plain: String?
        var synced: String?
    }

    enum LyricsLookupResult {
        case found(Lyrics)
        case notFound
        case unavailable
    }

    private static func fetch(_ url: URL) async -> Data? {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("SpotDLDownloader/1.0", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200
        else { return nil }

        return data
    }

    /// Apple Music (iTunes Search API). No key needed.
    static func searchSongs(_ term: String) async -> [OnlineMatch] {
        let region = Locale.current.region?.identifier ?? "US"
        let regions = region == "US" ? ["US"] : [region, "US"]

        for country in regions {
            var components = URLComponents(string: "https://itunes.apple.com/search")!
            components.queryItems = [
                URLQueryItem(name: "term", value: term),
                URLQueryItem(name: "media", value: "music"),
                URLQueryItem(name: "entity", value: "song"),
                URLQueryItem(name: "limit", value: "6"),
                URLQueryItem(name: "country", value: country)
            ]

            guard let url = components.url,
                  let data = await fetch(url),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let results = json["results"] as? [[String: Any]]
            else { continue }

            let matches = results.compactMap { OnlineMatch(itunes: $0) }
            if !matches.isEmpty { return matches }
        }

        return []
    }

    static func cover(url: URL) async -> PreparedCover? {
        guard let data = await fetch(url) else { return nil }
        return CoverTool.prepare(data: data)
    }

    /// Best-effort cover for a song, only when the result clearly matches the title.
    static func cover(title: String, artist: String) async -> PreparedCover? {
        let matches = await searchSongs("\(artist) \(title)")

        guard let match = matches.first(where: { $0.looksLike(title: title) }),
              let url = match.artworkURL
        else { return nil }

        return await cover(url: url)
    }

    /// LRCLIB: free lyrics database, plain and timed (LRC).
    static func lyrics(title: String, artist: String, duration: Int) async -> LyricsLookupResult {
        var attempts: [[URLQueryItem]] = []
        var gotValidResponse = false

        var precise = [URLQueryItem(name: "track_name", value: title)]
        if !artist.isEmpty { precise.append(URLQueryItem(name: "artist_name", value: artist)) }
        attempts.append(precise)
        attempts.append([URLQueryItem(name: "q", value: "\(artist) \(title)")])

        for items in attempts {
            var components = URLComponents(string: "https://lrclib.net/api/search")!
            components.queryItems = items

            guard let url = components.url,
                  let (data, response) = try? await URLSession.shared.data(from: url),
                  let http = response as? HTTPURLResponse,
                  http.statusCode == 200,
                  let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
            else { continue }
            gotValidResponse = true

            let usable = list.filter {
                !(($0["plainLyrics"] as? String) ?? "").isEmpty ||
                !(($0["syncedLyrics"] as? String) ?? "").isEmpty
            }
            guard !usable.isEmpty else { continue }

            var best = usable[0]
            if duration > 0 {
                best = usable.min { a, b in
                    abs(((a["duration"] as? Double) ?? 0) - Double(duration)) <
                    abs(((b["duration"] as? Double) ?? 0) - Double(duration))
                } ?? usable[0]
            }

            let plain = (best["plainLyrics"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let synced = (best["syncedLyrics"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            return .found(Lyrics(plain: plain, synced: synced))
        }

        return gotValidResponse ? .notFound : .unavailable
    }

    /// "[00:12.34] text" → "text"
    static func stripTimestamps(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"\[[0-9:.]+\]\s*"#,
            with: "",
            options: .regularExpression
        )
    }
}

enum CoverTool {
    private final class CachedThumbnail: NSObject {
        let image: CGImage

        init(_ image: CGImage) {
            self.image = image
        }
    }

    private final class ThumbnailRequest: @unchecked Sendable {
        // All mutable request state is protected by this lock.
        private let lock = NSLock()
        private var continuation: CheckedContinuation<CGImage?, Never>?
        private var operation: Operation?
        private var isCancelled = false
        private var isCompleted = false

        func install(
            continuation: CheckedContinuation<CGImage?, Never>,
            operation: Operation
        ) {
            lock.lock()
            if isCancelled {
                isCompleted = true
                lock.unlock()
                operation.cancel()
                continuation.resume(returning: nil)
                return
            }
            self.continuation = continuation
            self.operation = operation
            lock.unlock()
        }

        func shouldRun() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return !isCancelled
        }

        func finish(_ image: CGImage?) {
            lock.lock()
            guard !isCompleted else {
                lock.unlock()
                return
            }
            isCompleted = true
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: image)
        }

        func cancel() {
            lock.lock()
            isCancelled = true
            let operation = self.operation
            guard !isCompleted else {
                lock.unlock()
                operation?.cancel()
                return
            }
            isCompleted = true
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            operation?.cancel()
            continuation?.resume(returning: nil)
        }
    }

    private static let thumbnailCache: NSCache<NSString, CachedThumbnail> = {
        let cache = NSCache<NSString, CachedThumbnail>()
        cache.countLimit = 96
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    private static let thumbnailQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "Podly.CoverThumbnails"
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .utility
        return queue
    }()

    static func thumbnailCGImage(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard maxPixelSize > 0 else { return nil }
        let key = "\(url.path)|\(maxPixelSize)" as NSString
        if let cached = thumbnailCache.object(forKey: key) {
            return cached.image
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = thumbnail(from: source, maxPixelSize: maxPixelSize)
        else { return nil }
        let cost = image.bytesPerRow * image.height
        thumbnailCache.setObject(CachedThumbnail(image), forKey: key, cost: cost)
        return image
    }

    static func thumbnailCGImageAsync(at url: URL, maxPixelSize: Int) async -> CGImage? {
        guard maxPixelSize > 0 else { return nil }
        let key = "\(url.path)|\(maxPixelSize)" as NSString
        if let cached = thumbnailCache.object(forKey: key) {
            return cached.image
        }

        let request = ThumbnailRequest()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let operation = BlockOperation {
                    guard request.shouldRun() else { return }
                    request.finish(thumbnailCGImage(at: url, maxPixelSize: maxPixelSize))
                }
                request.install(continuation: continuation, operation: operation)
                thumbnailQueue.addOperation(operation)
            }
        } onCancel: {
            request.cancel()
        }
    }

    static func thumbnail(data: Data, maxPixelSize: Int) -> NSImage? {
        guard maxPixelSize > 0,
              let source = CGImageSourceCreateWithData(data as CFData, nil)
        else { return nil }
        guard let cgImage = thumbnail(from: source, maxPixelSize: maxPixelSize) else { return nil }
        return image(from: cgImage)
    }

    private static func thumbnail(from source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            options as CFDictionary
        ) else { return nil }

        return cgImage
    }

    static func image(from cgImage: CGImage) -> NSImage {
        return NSImage(
            cgImage: cgImage,
            size: NSSize(width: cgImage.width, height: cgImage.height)
        )
    }

    /// Re-encodes any image as a JPEG (max 1200 px), optionally padding it to a square.
    static func prepare(data: Data, square: Bool = false) -> PreparedCover? {
        guard let source = NSImage(data: data),
              let cg = source.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return nil }

        let width = CGFloat(cg.width)
        let height = CGFloat(cg.height)
        let scale = min(1, 1200 / max(width, height))
        let imageSize = NSSize(width: (width * scale).rounded(), height: (height * scale).rounded())
        let canvasSide = max(imageSize.width, imageSize.height)
        let size = square ? NSSize(width: canvasSide, height: canvasSide) : imageSize

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width),
            pixelsHigh: Int(size.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        let origin = NSPoint(
            x: (size.width - imageSize.width) / 2,
            y: (size.height - imageSize.height) / 2
        )
        NSImage(cgImage: cg, size: imageSize).draw(in: NSRect(origin: origin, size: imageSize))
        NSGraphicsContext.restoreGraphicsState()

        guard let jpeg = rep.representation(
            using: .jpeg,
            properties: [.compressionFactor: 0.92]
        ) else { return nil }

        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("spotdl-cover-\(UUID().uuidString).jpg")

        do {
            try jpeg.write(to: file)
        } catch {
            return nil
        }

        return PreparedCover(path: file.path, data: jpeg)
    }
}
