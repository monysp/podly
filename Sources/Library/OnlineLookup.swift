import SwiftUI
import AppKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers
import ImageIO

// MARK: - Online Lookup (Apple Music search + LRCLIB lyrics)

struct OnlineMatch: Identifiable, Equatable {
    let id: String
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
        if let trackID = d["trackId"] as? Int {
            id = String(trackID)
        } else {
            let album = d["collectionName"] as? String ?? ""
            let trackNumber = d["trackNumber"] as? Int ?? 0
            id = "\(title)|\(artist)|\(album)|\(trackNumber)"
        }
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

    func matchScore(title expectedTitle: String, artist expectedArtist: String) -> Int? {
        guard let titleScore = Self.textMatchScore(title, expectedTitle) else { return nil }
        guard expectedArtist.isEmpty else {
            guard let artistScore = Self.textMatchScore(artist, expectedArtist) else { return nil }
            return titleScore + artistScore
        }
        return titleScore
    }

    fileprivate static func normalized(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func textMatchScore(_ candidate: String, _ expected: String) -> Int? {
        let candidate = normalized(candidate)
        let expected = normalized(expected)
        guard !candidate.isEmpty, !expected.isEmpty else { return nil }
        if candidate == expected { return 100 }

        let candidateWords = Set(candidate.split(separator: " "))
        let expectedWords = Set(expected.split(separator: " "))
        let overlap = candidateWords.intersection(expectedWords).count
        let similarity = Double(overlap) / Double(max(candidateWords.count, expectedWords.count))
        guard similarity >= 0.8 else { return nil }
        return Int(similarity * 100)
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
        case cancelled
    }

    enum SongSearchResult {
        case matches([OnlineMatch])
        case noResults
        case unavailable
        case cancelled
    }

    enum CoverLookupResult {
        case found(PreparedCover)
        case notFound
        case unavailable
        case cancelled
    }

    private final class SongSearchCacheEntry: NSObject {
        let result: SongSearchResult
        let storedAt: Date

        init(result: SongSearchResult) {
            self.result = result
            storedAt = Date()
        }
    }

    private final class LyricsCacheEntry: NSObject {
        let result: LyricsLookupResult
        let storedAt: Date

        init(result: LyricsLookupResult) {
            self.result = result
            storedAt = Date()
        }
    }

    private static let songSearchCache: NSCache<NSString, SongSearchCacheEntry> = {
        let cache = NSCache<NSString, SongSearchCacheEntry>()
        cache.countLimit = 128
        return cache
    }()
    private static let lyricsCache: NSCache<NSString, LyricsCacheEntry> = {
        let cache = NSCache<NSString, LyricsCacheEntry>()
        cache.countLimit = 128
        return cache
    }()

    private enum FetchResult {
        case data(Data)
        case unavailable
        case rateLimited
        case cancelled
    }

    private static func fetch(_ url: URL, control: DownloadJobControl? = nil) async -> FetchResult {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("SpotDLDownloader/1.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, _) = try await DownloadHTTPClient.data(
                for: request,
                maximumBytes: 2 * 1024 * 1024,
                control: control
            )
            return .data(data)
        } catch is CancellationError {
            return .cancelled
        } catch DownloadHTTPClient.ClientError.unsuccessfulStatus(429) {
            return .rateLimited
        } catch ExternalProcessError.cancelled {
            return .cancelled
        } catch {
            return control?.isCancelled == true ? .cancelled : .unavailable
        }
    }

    /// Apple Music (iTunes Search API). No key needed.
    static func searchSongs(_ term: String, control: DownloadJobControl? = nil) async -> SongSearchResult {
        if Task.isCancelled || control?.isCancelled == true { return .cancelled }
        let cacheKey = OnlineMatch.normalized(term) as NSString
        if let cached = songSearchCache.object(forKey: cacheKey),
           Date().timeIntervalSince(cached.storedAt) < 300 {
            return cached.result
        }

        let region = Locale.current.region?.identifier ?? "US"
        let regions = region == "US" ? ["US"] : [region, "US"]
        var receivedValidResponse = false

        for country in regions {
            if Task.isCancelled || control?.isCancelled == true { return .cancelled }
            var components = URLComponents(string: "https://itunes.apple.com/search")!
            components.queryItems = [
                URLQueryItem(name: "term", value: term),
                URLQueryItem(name: "media", value: "music"),
                URLQueryItem(name: "entity", value: "song"),
                URLQueryItem(name: "limit", value: "6"),
                URLQueryItem(name: "country", value: country)
            ]

            guard let url = components.url else { continue }
            let data: Data
            switch await fetch(url, control: control) {
            case .data(let responseData):
                data = responseData
            case .cancelled:
                return .cancelled
            case .rateLimited:
                return .unavailable
            case .unavailable:
                continue
            }
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let results = json["results"] as? [[String: Any]]
            else { continue }
            receivedValidResponse = true

            let matches = results.compactMap { OnlineMatch(itunes: $0) }
            if !matches.isEmpty {
                let result = SongSearchResult.matches(matches)
                songSearchCache.setObject(SongSearchCacheEntry(result: result), forKey: cacheKey)
                return result
            }
        }

        guard receivedValidResponse else { return .unavailable }
        let result = SongSearchResult.noResults
        songSearchCache.setObject(SongSearchCacheEntry(result: result), forKey: cacheKey)
        return result
    }

    static func cover(url: URL, control: DownloadJobControl? = nil) async -> PreparedCover? {
        guard case .found(let cover) = await downloadCover(url: url, control: control) else {
            return nil
        }
        return cover
    }

    private static func downloadCover(
        url: URL,
        control: DownloadJobControl?
    ) async -> CoverLookupResult {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await DownloadHTTPClient.data(
                for: request,
                maximumBytes: 20 * 1024 * 1024,
                control: control
            )
            guard response.value(forHTTPHeaderField: "Content-Type")?
                    .lowercased().hasPrefix("image/") == true,
                  let cover = await CoverTool.prepare(data: data)
            else { return .unavailable }
            return .found(cover)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return Task.isCancelled || control?.isCancelled == true ? .cancelled : .unavailable
        }
    }

    /// Best-effort cover for a song, only when the result clearly matches the title.
    static func cover(
        title: String,
        artist: String,
        control: DownloadJobControl? = nil
    ) async -> CoverLookupResult {
        let matches: [OnlineMatch]
        switch await searchSongs("\(artist) \(title)", control: control) {
        case .matches(let results):
            matches = results
        case .noResults:
            return .notFound
        case .unavailable:
            return .unavailable
        case .cancelled:
            return .cancelled
        }
        guard let match = matches
                .compactMap({ match -> (OnlineMatch, Int)? in
                    match.matchScore(title: title, artist: artist).map { (match, $0) }
                })
                .max(by: { $0.1 < $1.1 })?.0,
              let url = match.artworkURL
        else { return .notFound }

        return await downloadCover(url: url, control: control)
    }

    /// LRCLIB: free lyrics database, plain and timed (LRC).
    static func lyrics(
        title: String,
        artist: String,
        duration: Int,
        control: DownloadJobControl? = nil
    ) async -> LyricsLookupResult {
        if Task.isCancelled || control?.isCancelled == true { return .cancelled }
        let cacheKey = "\(OnlineMatch.normalized(title))|\(OnlineMatch.normalized(artist))|\(duration)" as NSString
        if let cached = lyricsCache.object(forKey: cacheKey),
           Date().timeIntervalSince(cached.storedAt) < 300 {
            return cached.result
        }

        var attempts: [[URLQueryItem]] = []
        var gotValidResponse = false

        var precise = [URLQueryItem(name: "track_name", value: title)]
        if !artist.isEmpty { precise.append(URLQueryItem(name: "artist_name", value: artist)) }
        attempts.append(precise)
        attempts.append([URLQueryItem(name: "q", value: "\(artist) \(title)")])

        for items in attempts {
            if Task.isCancelled || control?.isCancelled == true { return .cancelled }
            var components = URLComponents(string: "https://lrclib.net/api/search")!
            components.queryItems = items

            guard let url = components.url else { continue }
            let data: Data
            switch await fetch(url, control: control) {
            case .data(let responseData):
                data = responseData
            case .cancelled:
                return .cancelled
            case .rateLimited:
                return .unavailable
            case .unavailable:
                continue
            }
            guard let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
            else { continue }
            gotValidResponse = true

            let usable = list.compactMap { result -> ([String: Any], Int, Double)? in
                guard !(result["plainLyrics"] as? String ?? "").isEmpty ||
                      !(result["syncedLyrics"] as? String ?? "").isEmpty,
                      let resultTitle = result["trackName"] as? String,
                      let score = OnlineMatch(
                        itunes: [
                            "trackName": resultTitle,
                            "artistName": result["artistName"] as? String ?? artist
                        ]
                      )?.matchScore(
                        title: title,
                        artist: artist
                      )
                else { return nil }
                let durationDifference: Double
                if duration > 0 {
                    guard let resultDuration = result["duration"] as? Double,
                          resultDuration.isFinite
                    else { return nil }
                    durationDifference = abs(resultDuration - Double(duration))
                    guard durationDifference <= 10 else { return nil }
                } else {
                    durationDifference = 0
                }
                return (result, score, durationDifference)
            }
            guard let best = usable.max(by: {
                $0.1 == $1.1 ? $0.2 > $1.2 : $0.1 < $1.1
            })?.0 else { continue }

            let plain = (best["plainLyrics"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let synced = (best["syncedLyrics"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let result = LyricsLookupResult.found(Lyrics(plain: plain, synced: synced))
            lyricsCache.setObject(LyricsCacheEntry(result: result), forKey: cacheKey)
            return result
        }

        let result: LyricsLookupResult = gotValidResponse ? .notFound : .unavailable
        if gotValidResponse {
            lyricsCache.setObject(LyricsCacheEntry(result: result), forKey: cacheKey)
        }
        return result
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
        let key = thumbnailCacheKey(for: url, maxPixelSize: maxPixelSize)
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
        let key = thumbnailCacheKey(for: url, maxPixelSize: maxPixelSize)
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
    static func prepare(data: Data, square: Bool = false) async -> PreparedCover? {
        await Task.detached(priority: .utility) {
            prepareSynchronously(data: data, square: square)
        }.value
    }

    static func prepare(fileAt url: URL) async -> PreparedCover? {
        await Task.detached(priority: .utility) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return prepareSynchronously(data: data, square: false)
        }.value
    }

    static func removePreparedCover(at path: String) {
        let temporaryDirectory = FileManager.default.temporaryDirectory.standardizedFileURL
        let file = URL(fileURLWithPath: path).standardizedFileURL
        guard file.deletingLastPathComponent() == temporaryDirectory,
              file.lastPathComponent.hasPrefix("spotdl-cover-"),
              file.pathExtension == "jpg"
        else { return }
        try? FileManager.default.removeItem(at: file)
    }

    private static func prepareSynchronously(data: Data, square: Bool) -> PreparedCover? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = thumbnail(from: source, maxPixelSize: 1200)
        else { return nil }

        let width = image.width
        let height = image.height
        let canvasWidth = square ? max(width, height) : width
        let canvasHeight = square ? max(width, height) : height
        guard let context = CGContext(
            data: nil,
            width: canvasWidth,
            height: canvasHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }

        context.setFillColor(CGColor.white)
        context.fill(CGRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight))
        context.draw(
            image,
            in: CGRect(
                x: (canvasWidth - width) / 2,
                y: (canvasHeight - height) / 2,
                width: width,
                height: height
            )
        )
        guard let rendered = context.makeImage() else { return nil }

        let jpeg = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            jpeg,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, rendered, [
            kCGImageDestinationLossyCompressionQuality: 0.92
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }

        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("spotdl-cover-\(UUID().uuidString).jpg")
        do {
            try (jpeg as Data).write(to: file)
        } catch {
            return nil
        }
        return PreparedCover(path: file.path, data: jpeg as Data)
    }

    private static func thumbnailCacheKey(for url: URL, maxPixelSize: Int) -> NSString {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let modified = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let size = values?.fileSize ?? 0
        return "\(url.path)|\(modified)|\(size)|\(maxPixelSize)" as NSString
    }
}
