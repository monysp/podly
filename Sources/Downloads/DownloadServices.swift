import SwiftUI
import AppKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers

// MARK: - spotDL Service

enum SpotDLService {
    private static let maximumMetadataFileSize = 50 * 1024 * 1024

    struct Metadata {
        var tracks: [TrackInfo]
        var fileURL: URL?
        var diagnostic: String?
    }

    /// Runs `spotdl save` to get title / artist / cover without downloading.
    static func fetchMetadata(
        executable: String,
        query: String,
        control: DownloadJobControl? = nil
    ) -> Metadata {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("spotdl-\(UUID().uuidString).spotdl")

        let result: ExternalProcessResult
        do {
            result = try ExternalProcessRunner.run(
                executable: executable,
                arguments: ["save", query, "--save-file", file.path],
                control: control,
                timeout: 120
            )
        } catch {
            try? FileManager.default.removeItem(at: file)
            return Metadata(tracks: [], fileURL: nil, diagnostic: error.localizedDescription)
        }

        guard control?.isCancelled != true else {
            try? FileManager.default.removeItem(at: file)
            return Metadata(tracks: [], fileURL: nil, diagnostic: nil)
        }

        guard result.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: file)
            return Metadata(
                tracks: [],
                fileURL: nil,
                diagnostic: "spotDL metadata lookup exited with code \(result.terminationStatus).\n\(result.output)"
            )
        }
        let data: Data
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            let fileSize = (attributes[.size] as? NSNumber)?.intValue ?? 0
            guard fileSize <= maximumMetadataFileSize else {
                throw CocoaError(.fileReadTooLarge)
            }
            data = try Data(contentsOf: file, options: .mappedIfSafe)
        } catch {
            try? FileManager.default.removeItem(at: file)
            return Metadata(tracks: [], fileURL: nil, diagnostic: error.localizedDescription)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data),
              let array = json as? [[String: Any]],
              !array.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return Metadata(
                tracks: [],
                fileURL: nil,
                diagnostic: "spotDL returned no usable track metadata."
            )
        }

        return Metadata(
            tracks: array.map(TrackInfo.init(spotdl:)),
            fileURL: file,
            diagnostic: nil
        )
    }

    static func findExecutable() -> String? {
        ExecutableLocator.spotDL()
    }
}

// MARK: - Backup Download Service

enum BackupDownloadService {
    private struct MusicSearchQuery {
        let text: String
        let expectedTitle: String?
        let expectedArtist: String?
    }

    struct TrackMetadata: Sendable {
        let title: String
        let artist: String
        let album: String
        let artworkURL: URL
        let year: String
        let trackNumber: String
        let trackCount: String?
        let genre: String?

        var trackInfo: TrackInfo {
            TrackInfo(title: title, artist: artist, album: album, coverURL: artworkURL)
        }
    }

    enum BackupError: LocalizedError {
        case missingTool(String)
        case incompleteMetadata
        case lookupUnavailable
        case alreadyDownloaded(URL)
        case duplicateCheckFailed(String)
        case invalidArtwork
        case commandFailed(String)
        case cancelled

        var errorDescription: String? {
            switch self {
            case .missingTool(let name): return "Could not find \(name). Install it and try again."
            case .incompleteMetadata: return "Could not find complete track metadata and cover art. No file was saved."
            case .lookupUnavailable: return "Could not reach Apple Music to look up this track. Try again later."
            case .alreadyDownloaded(let url): return "Already downloaded: \(url.lastPathComponent)"
            case .duplicateCheckFailed(let message): return "Could not check for an existing track: \(message)"
            case .invalidArtwork: return "The artwork response was not a valid image."
            case .commandFailed(let output): return output.isEmpty ? "The backup download failed." : output
            case .cancelled: return "Download cancelled."
            }
        }
    }

    private struct AudioFileSignature: Equatable {
        let path: String
        let modificationDate: Date?
        let fileSize: Int
    }

    private struct CachedLibrary {
        let signature: [AudioFileSignature]
        let tracks: [String: URL]
    }

    private static let duplicateCacheLock = NSLock()
    private static var duplicateCache: [String: CachedLibrary] = [:]

    static func youtubeURL(from input: String) -> URL? {
        guard let components = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(),
              components.port == nil,
              components.user == nil,
              components.password == nil
        else { return nil }

        let path = components.path.split(separator: "/").map(String.init)
        let videoID: String?
        if host == "youtu.be" || host == "www.youtu.be" {
            videoID = path.first
        } else if ["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com"].contains(host) {
            if path.first == "watch" {
                videoID = components.queryItems?.first(where: { $0.name == "v" })?.value
            } else if ["shorts", "live", "embed"].contains(path.first ?? "") {
                videoID = path.dropFirst().first
            } else {
                videoID = nil
            }
        } else {
            return nil
        }

        guard let videoID,
              videoID.count == 11,
              videoID.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
        else { return nil }
        return components.url
    }

    static func soundCloudURL(from input: String) -> URL? {
        guard let components = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(),
              components.port == nil,
              components.user == nil,
              components.password == nil,
              [
                  "soundcloud.com",
                  "www.soundcloud.com",
                  "m.soundcloud.com",
                  "on.soundcloud.com",
                  "snd.sc",
                  "soundcloud.app.link"
              ].contains(host),
              !components.path.split(separator: "/").isEmpty
        else { return nil }
        return components.url
    }

    static func lookupMetadata(
        query: String,
        control: DownloadJobControl? = nil
    ) async throws -> TrackMetadata {
        if let soundCloudURL = soundCloudURL(from: query) {
            return try await Task.detached(priority: .userInitiated) {
                try directMetadata(
                    from: soundCloudURL,
                    sourceName: "SoundCloud",
                    control: control
                )
            }.value
        }

        if let videoURL = youtubeURL(from: query) {
            return try await Task.detached(priority: .userInitiated) {
                try directMetadata(
                    from: videoURL,
                    sourceName: "YouTube",
                    control: control
                )
            }.value
        }

        let searchQuery = try await musicSearchQuery(for: query, control: control)
        let matches: [OnlineMatch]
        switch await OnlineLookup.searchSongs(searchQuery.text, control: control) {
        case .matches(let results):
            matches = results
        case .cancelled:
            throw BackupError.cancelled
        case .noResults:
            throw BackupError.incompleteMetadata
        case .unavailable:
            throw BackupError.lookupUnavailable
        }
        if control?.isCancelled == true { throw BackupError.cancelled }

        guard let match = bestMetadataMatch(matches, query: searchQuery),
              let artworkURL = match.artworkURL else {
            throw BackupError.incompleteMetadata
        }

        let trackParts = match.track.split(separator: "/", omittingEmptySubsequences: true)
        return TrackMetadata(
            title: match.title,
            artist: match.artist,
            album: match.album,
            artworkURL: artworkURL,
            year: match.year,
            trackNumber: trackParts.first.map(String.init) ?? "",
            trackCount: trackParts.dropFirst().first.map(String.init),
            genre: match.genre.isEmpty ? nil : match.genre
        )
    }

    private static func directMetadata(
        from url: URL,
        sourceName: String,
        control: DownloadJobControl?
    ) throws -> TrackMetadata {
        guard let executable = findExecutable(named: "yt-dlp") else {
            throw BackupError.missingTool("yt-dlp")
        }
        let output = try run(
            executable: executable,
            arguments: [
                "--no-playlist",
                "--dump-single-json",
                "--skip-download",
                "--no-warnings",
                url.absoluteString
            ],
            control: control,
            timeout: 90
        )
        guard let data = output.data(using: .utf8),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw BackupError.incompleteMetadata
        }

        guard
              let title = (info["track"] as? String ?? info["title"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty
        else {
            throw BackupError.incompleteMetadata
        }

        let thumbnail = info["thumbnail"] as? String
            ?? (info["thumbnails"] as? [[String: Any]])?
                .compactMap { $0["url"] as? String }
                .last
        guard let thumbnail,
              let artworkURL = URL(string: thumbnail),
              artworkURL.scheme == "https"
        else {
            throw BackupError.incompleteMetadata
        }

        let year = (info["release_year"] as? NSNumber)?.stringValue
            ?? (info["upload_date"] as? String).map { String($0.prefix(4)) }
            ?? ""
        let trackNumber = (info["track_number"] as? NSNumber)?.stringValue
            ?? info["track_number"] as? String
            ?? ""
        let artist = ["artist", "creator", "channel", "uploader"]
            .compactMap { info[$0] as? String }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            ?? sourceName
        return TrackMetadata(
            title: title,
            artist: artist,
            album: info["album"] as? String ?? "",
            artworkURL: artworkURL,
            year: year,
            trackNumber: trackNumber,
            trackCount: nil,
            genre: info["genre"] as? String
        )
    }

    private static func musicSearchQuery(
        for query: String,
        control: DownloadJobControl?
    ) async throws -> MusicSearchQuery {
        guard let inputURL = URLComponents(
            string: query.trimmingCharacters(in: .whitespacesAndNewlines)
        ),
        let scheme = inputURL.scheme?.lowercased(),
        ["http", "https"].contains(scheme),
        let host = inputURL.host?.lowercased(),
        ["open.spotify.com", "spotify.link", "www.spotify.com"].contains(host),
        inputURL.port == nil,
        inputURL.user == nil,
        inputURL.password == nil
        else {
            return MusicSearchQuery(text: query, expectedTitle: nil, expectedArtist: nil)
        }

        guard var components = URLComponents(string: "https://open.spotify.com/oembed") else {
            throw BackupError.incompleteMetadata
        }
        components.queryItems = [URLQueryItem(name: "url", value: query)]
        guard let url = components.url else { throw BackupError.incompleteMetadata }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await DownloadHTTPClient.data(
                for: request,
                maximumBytes: 1024 * 1024,
                control: control
            )
        } catch is CancellationError {
            throw BackupError.cancelled
        } catch {
            throw BackupError.commandFailed("Spotify metadata lookup failed: \(error.localizedDescription)")
        }
        guard response.statusCode == 200 else {
            throw BackupError.commandFailed("Spotify metadata lookup returned HTTP \(response.statusCode).")
        }
        guard let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let title = response["title"] as? String,
              let artist = response["author_name"] as? String
        else {
            throw BackupError.incompleteMetadata
        }
        return MusicSearchQuery(
            text: "\(artist) \(title)",
            expectedTitle: title,
            expectedArtist: artist
        )
    }

    static func download(
        metadata: TrackMetadata,
        destinationFolder: URL,
        searchQuery: String,
        sourceURL: URL? = nil,
        control: DownloadJobControl? = nil,
        onOutput: ((String) -> Void)? = nil
    ) async throws -> (URL, String) {
        if control?.isCancelled == true { throw BackupError.cancelled }
        do {
            try FileManager.default.createDirectory(
                at: destinationFolder,
                withIntermediateDirectories: true
            )
        } catch {
            throw BackupError.commandFailed("Could not create the music folder: \(error.localizedDescription)")
        }
        if let existingURL = try existingTrack(
            matching: metadata,
            in: destinationFolder,
            control: control
        ) {
            throw BackupError.alreadyDownloaded(existingURL)
        }

        guard let ytDlp = findExecutable(named: "yt-dlp") else {
            throw BackupError.missingTool("yt-dlp")
        }
        guard let ffmpeg = findExecutable(named: "ffmpeg") else {
            throw BackupError.missingTool("FFmpeg")
        }

        let temporaryFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("podly-backup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporaryFolder,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: temporaryFolder) }

        var artworkRequest = URLRequest(url: metadata.artworkURL, timeoutInterval: 20)
        artworkRequest.setValue("image/*", forHTTPHeaderField: "Accept")
        let (artworkData, artworkResponse): (Data, HTTPURLResponse)
        do {
            (artworkData, artworkResponse) = try await DownloadHTTPClient.data(
                for: artworkRequest,
                maximumBytes: 20 * 1024 * 1024,
                control: control
            )
        } catch is CancellationError {
            throw BackupError.cancelled
        } catch {
            throw BackupError.commandFailed("Could not download cover art: \(error.localizedDescription)")
        }
        guard artworkResponse.statusCode == 200,
              artworkResponse.url?.scheme?.lowercased() == "https",
              artworkResponse.value(forHTTPHeaderField: "Content-Type")?
                .lowercased().hasPrefix("image/") == true
        else {
            throw BackupError.invalidArtwork
        }
        guard !artworkData.isEmpty else { throw BackupError.incompleteMetadata }
        let artworkFile = temporaryFolder.appendingPathComponent("cover.jpg")
        if sourceURL != nil {
            guard let prepared = await CoverTool.prepare(data: artworkData, square: true) else {
                throw BackupError.incompleteMetadata
            }
            defer { CoverTool.removePreparedCover(at: prepared.path) }
            try prepared.data.write(to: artworkFile)
        } else {
            try artworkData.write(to: artworkFile)
        }

        let source: URL
        let selectedTitle: String
        if let sourceURL {
            let isSupportedDirectURL =
                youtubeURL(from: sourceURL.absoluteString) != nil ||
                soundCloudURL(from: sourceURL.absoluteString) != nil
            guard isSupportedDirectURL else {
                throw BackupError.commandFailed("The provided music URL is not supported.")
            }
            source = sourceURL
            selectedTitle = metadata.title
        } else {
            let searchOutput = try run(
                executable: ytDlp,
                arguments: [
                    "--flat-playlist",
                    "--dump-single-json",
                    "--no-warnings",
                    "ytsearch10:\(searchQuery)"
                ],
                control: control,
                timeout: 90
            )
            let match = try bestSearchResult(
                from: searchOutput,
                metadata: metadata
            )
            source = match.url
            selectedTitle = match.title
        }

        let audioTemplate = temporaryFolder.appendingPathComponent("audio.%(ext)s").path
        var downloadArguments = ["--no-playlist"]
        if soundCloudURL(from: source.absoluteString) != nil {
            downloadArguments += ["--format", "download/bestaudio/best"]
        }
        downloadArguments += [
            "--extract-audio",
            "--audio-format", "mp3",
            "--ffmpeg-location",
            URL(fileURLWithPath: ffmpeg).deletingLastPathComponent().path,
            "--output", audioTemplate,
            source.absoluteString
        ]
        let downloadOutput = try run(
            executable: ytDlp,
            arguments: downloadArguments,
            control: control,
            timeout: 2 * 60 * 60,
            onOutput: onOutput
        )
        guard let audioFile = try FileManager.default.contentsOfDirectory(
            at: temporaryFolder,
            includingPropertiesForKeys: nil
        ).first(where: { $0.pathExtension.lowercased() == "mp3" }) else {
            throw BackupError.commandFailed(downloadOutput)
        }

        let stem = "\(metadata.title) - \(metadata.artist)"
        let target = try uniqueURL(for: stem, in: destinationFolder)

        var tagArguments = [
            "-i", audioFile.path,
            "-i", artworkFile.path,
            "-map", "0:a:0",
            "-map", "1:v:0",
            "-c:a", "copy",
            "-c:v", "mjpeg",
            "-disposition:v:0", "attached_pic",
            "-metadata:s:v", "title=Album cover",
            "-metadata:s:v", "comment=Cover (front)",
            "-metadata", "title=\(metadata.title)",
            "-metadata", "artist=\(metadata.artist)",
            "-metadata", "album=\(metadata.album)",
            "-metadata", "album_artist=\(metadata.artist)",
            "-metadata", "date=\(metadata.year)",
            "-metadata", "track=\(metadata.trackNumber)\(metadata.trackCount.map { "/\($0)" } ?? "")",
            "-id3v2_version", "3",
            "-write_id3v1", "1"
        ]
        if let genre = metadata.genre {
            tagArguments += ["-metadata", "genre=\(genre)"]
        }
        tagArguments += ["-y", target.path]

        do {
            let tagOutput = try run(
                executable: ffmpeg,
                arguments: tagArguments,
                control: control,
                timeout: 180,
                onOutput: onOutput
            )
            let capturedOutput = onOutput == nil ? downloadOutput + tagOutput : ""
            return (target, "Selected match: \(selectedTitle)\n" + capturedOutput)
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
    }

    private static let titleNoiseTokens: Set<String> = [
        "official", "video", "audio", "lyrics", "lyric",
        "visualizer", "hd", "hq", "4k", "topic"
    ]

    private static func bestSearchResult(
        from output: String,
        metadata: TrackMetadata
    ) throws -> (url: URL, title: String) {
        guard let data = output.data(using: .utf8),
              let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = result["entries"] as? [[String: Any]]
        else {
            throw BackupError.commandFailed("yt-dlp did not return usable search results.")
        }

        let titleTokens = matchingTitleTokens(metadata.title)
        guard !titleTokens.isEmpty else {
            throw BackupError.commandFailed("Track title is empty; refusing to download an unverified result.")
        }
        let artistTokens = tokens(metadata.artist)
        var bestMatch: (url: URL, title: String, score: Double)?

        for entry in entries {
            guard let title = entry["title"] as? String, !title.isEmpty else { continue }
            let candidateTitleTokens = matchingTitleTokens(title)
            let titleCoverage = coverage(of: titleTokens, in: candidateTitleTokens)
            guard titleCoverage >= 0.6 else { continue }

            let artistText = [
                entry["channel"] as? String ?? "",
                entry["uploader"] as? String ?? ""
            ].joined(separator: " ")
            let artistCoverage = max(
                coverage(of: artistTokens, in: tokens(artistText)),
                coverage(of: artistTokens, in: candidateTitleTokens)
            )
            guard artistTokens.isEmpty || artistCoverage >= 0.5 else { continue }

            let url: URL?
            if let webpageURL = entry["webpage_url"] as? String,
               let parsedURL = youtubeURL(from: webpageURL) {
                url = parsedURL
            } else if let videoID = entry["id"] as? String,
                      videoID.count == 11,
                      videoID.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil {
                url = URL(string: "https://www.youtube.com/watch?v=\(videoID)")
            } else {
                url = nil
            }
            guard let url else { continue }

            let score = titleCoverage * 6 + artistCoverage * 4
            if let currentMatch = bestMatch {
                let titleOrder = title.localizedStandardCompare(currentMatch.title)
                if score < currentMatch.score ||
                    (score == currentMatch.score && titleOrder == .orderedDescending) ||
                    (score == currentMatch.score && titleOrder == .orderedSame &&
                     url.absoluteString >= currentMatch.url.absoluteString) {
                    continue
                }
            }
            bestMatch = (url, title, score)
        }

        guard let bestMatch else {
            let suggestions = entries.prefix(5).compactMap { entry -> String? in
                guard let title = entry["title"] as? String else { return nil }
                let channel = entry["channel"] as? String
                return channel.map { "\(title) — \($0)" } ?? title
            }
            throw BackupError.commandFailed(
                "No close matching result was found. No audio was downloaded." +
                (suggestions.isEmpty ? "" : "\nyt-dlp results: " + suggestions.joined(separator: " | "))
            )
        }
        return (bestMatch.url, bestMatch.title)
    }

    private static func matchingTitleTokens(_ value: String) -> Set<String> {
        tokens(value).subtracting(titleNoiseTokens)
    }

    private static func bestMetadataMatch(
        _ matches: [OnlineMatch],
        query: MusicSearchQuery
    ) -> OnlineMatch? {
        let expectedTitleTokens = query.expectedTitle.map(matchingTitleTokens)
        let expectedArtistTokens = query.expectedArtist.map(tokens)
        let queryTokens = matchingTitleTokens(query.text)
        guard !queryTokens.isEmpty || expectedTitleTokens?.isEmpty == false else { return nil }
        var best: (match: OnlineMatch, score: Double)?

        for match in matches where match.artworkURL != nil {
            let titleCoverage: Double
            let artistCoverage: Double
            var combinedCoverage = 0.0
            if let expectedTitleTokens, !expectedTitleTokens.isEmpty {
                titleCoverage = coverage(
                    of: expectedTitleTokens,
                    in: matchingTitleTokens(match.title)
                )
                artistCoverage = coverage(
                    of: expectedArtistTokens ?? [],
                    in: tokens(match.artist)
                )
                let requiresArtistMatch = expectedArtistTokens?.isEmpty == false
                guard titleCoverage >= 0.6,
                      !requiresArtistMatch || artistCoverage >= 0.5
                else { continue }
            } else {
                titleCoverage = coverage(of: queryTokens, in: matchingTitleTokens(match.title))
                artistCoverage = coverage(of: queryTokens, in: matchingTitleTokens(match.artist))
                combinedCoverage = coverage(
                    of: queryTokens,
                    in: matchingTitleTokens("\(match.title) \(match.artist)")
                )
                guard combinedCoverage >= 0.5 || titleCoverage >= 0.75 else { continue }
            }

            let score = titleCoverage * 6 + artistCoverage * 4 + combinedCoverage * 6
            if let current = best {
                if score < current.score ||
                    (score == current.score &&
                     match.title.localizedStandardCompare(current.match.title) == .orderedDescending) ||
                    (score == current.score &&
                     match.title.localizedStandardCompare(current.match.title) == .orderedSame &&
                     match.artist >= current.match.artist) {
                    continue
                }
            }
            best = (match, score)
        }
        return best?.match
    }

    private static func tokens(_ value: String) -> Set<String> {
        Set(tokenList(value))
    }

    private static func tokenList(_ value: String) -> [String] {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    private static func coverage(of expected: Set<String>, in actual: Set<String>) -> Double {
        guard !expected.isEmpty else { return 1 }
        return Double(expected.intersection(actual).count) / Double(expected.count)
    }

    private static func existingTrack(
        matching metadata: TrackMetadata,
        in folder: URL,
        control: DownloadJobControl?
    ) throws -> URL? {
        let audioExtensions: Set<String> = ["mp3", "m4a", "flac", "ogg", "opus", "wav"]
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw BackupError.duplicateCheckFailed(error.localizedDescription)
        }

        let audioFiles = files.filter { audioExtensions.contains($0.pathExtension.lowercased()) }
        let titleArtist = normalized(metadata.title) + normalized(metadata.artist)
        let artistTitle = normalized(metadata.artist) + normalized(metadata.title)
        if let filenameMatch = audioFiles.first(where: { url in
            let stem = url.deletingPathExtension().lastPathComponent
                .replacingOccurrences(of: #"\s+\(\d+\)$"#, with: "", options: .regularExpression)
            let normalizedStem = normalized(stem)
            return normalizedStem == titleArtist || normalizedStem == artistTitle
        }) {
            return filenameMatch
        }

        let signature: [AudioFileSignature]
        do {
            signature = try audioFiles.map { url in
                let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                guard let fileSize = values.fileSize else {
                    throw CocoaError(.fileReadUnknown)
                }
                return AudioFileSignature(
                    path: url.path,
                    modificationDate: values.contentModificationDate,
                    fileSize: fileSize
                )
            }.sorted { $0.path < $1.path }
        } catch {
            throw BackupError.duplicateCheckFailed("Could not inspect library files: \(error.localizedDescription)")
        }

        let folderKey = folder.standardizedFileURL.path
        let cached: CachedLibrary?
        duplicateCacheLock.lock()
        cached = duplicateCache[folderKey].flatMap {
            $0.signature == signature ? $0 : nil
        }
        duplicateCacheLock.unlock()

        let tracksByName: [String: URL]
        if let cached {
            tracksByName = cached.tracks
        } else {
            let result = TagService.run(
                ["action": "scan", "folder": folder.path],
                control: control
            )
            if let error = result["error"] as? String {
                throw BackupError.duplicateCheckFailed(error)
            }
            guard let tracks = result["files"] as? [[String: Any]] else {
                throw BackupError.duplicateCheckFailed("The music library could not be scanned.")
            }
            var indexedTracks: [String: URL] = [:]
            for track in tracks {
                guard let title = track["title"] as? String,
                      let artist = track["artist"] as? String,
                      let path = track["path"] as? String
                else { continue }
                let key = normalized(title) + "\u{1f}" + normalized(artist)
                indexedTracks[key] = URL(fileURLWithPath: path)
            }
            tracksByName = indexedTracks

            duplicateCacheLock.lock()
            if duplicateCache.count >= 8 {
                if let evictedFolder = duplicateCache.keys.first(where: { $0 != folderKey }) {
                    duplicateCache.removeValue(forKey: evictedFolder)
                }
            }
            duplicateCache[folderKey] = CachedLibrary(signature: signature, tracks: indexedTracks)
            duplicateCacheLock.unlock()
        }

        let metadataKey = normalized(metadata.title) + "\u{1f}" + normalized(metadata.artist)
        return tracksByName[metadataKey]
    }

    private static func normalized(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }

    private static func run(
        executable: String,
        arguments: [String],
        control: DownloadJobControl?,
        timeout: TimeInterval,
        onOutput: ((String) -> Void)? = nil
    ) throws -> String {
        let result = try ExternalProcessRunner.run(
            executable: executable,
            arguments: arguments,
            control: control,
            timeout: timeout,
            onOutput: onOutput
        )
        if control?.isCancelled == true { throw BackupError.cancelled }
        guard result.terminationStatus == 0 else {
            let output = result.output.isEmpty
                ? "The command exited with code \(result.terminationStatus)."
                : "\(result.output)\nCommand exited with code \(result.terminationStatus)."
            throw BackupError.commandFailed(output)
        }
        return result.output
    }

    static func findExecutable(named name: String) -> String? {
        ExecutableLocator.backupTool(name)
    }

    private static func uniqueURL(for stem: String, in folder: URL) throws -> URL {
        var sanitizedStem = stem
            .components(separatedBy: CharacterSet(charactersIn: "/:").union(.controlCharacters))
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if sanitizedStem.isEmpty { sanitizedStem = "Unknown track" }
        while sanitizedStem.utf8.count > 200 {
            sanitizedStem.removeLast()
        }
        let safeStem = sanitizedStem
        var url = folder.appendingPathComponent(safeStem).appendingPathExtension("mp3")
        var suffix = 2
        while true {
            if FileManager.default.createFile(atPath: url.path, contents: Data()) {
                return url
            }
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw BackupError.commandFailed("Could not create the output file in \(folder.path).")
            }
            url = folder.appendingPathComponent("\(safeStem) (\(suffix))").appendingPathExtension("mp3")
            suffix += 1
        }
    }
}
