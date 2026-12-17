import SwiftUI
import AppKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers

// MARK: - Library Models

struct MusicFile: Identifiable, Equatable {
    var url: URL
    var kind: String
    var title: String
    var artist: String
    var album: String
    var albumArtist: String
    var year: String
    var track: String
    var genre: String
    var lyrics: String
    var coverPath: String
    var hasCover: Bool
    var hasLyrics: Bool
    var duration: Int
    var bitrate: Int
    var fileSizeBytes: Int64
    var addedDate: Date
    var editable: Bool

    var id: URL { url }
    var fileName: String { url.deletingPathExtension().lastPathComponent }
    var displayTitle: String { title.isEmpty ? fileName : title }
    var formattedFileSize: String {
        ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }

    var subtitle: String {
        let parts = [artist, album].filter { !$0.isEmpty }
        return parts.isEmpty ? "No tags" : parts.joined(separator: " — ")
    }

    var formatLabel: String {
        let ext = url.pathExtension.uppercased()
        return bitrate > 0 ? "\(ext) · \(bitrate)k" : ext
    }

    /// Title / artist to search online with; falls back to "Artist - Title" in the file name.
    var searchTerms: (title: String, artist: String) {
        if !title.isEmpty { return (title, artist) }

        let parts = fileName.components(separatedBy: " - ")
        if parts.count >= 2 {
            return (parts.dropFirst().joined(separator: " - "), parts[0])
        }
        return (fileName, artist)
    }

    init(json d: [String: Any]) {
        url = URL(fileURLWithPath: d["path"] as? String ?? "")
        kind = d["kind"] as? String ?? ""
        title = d["title"] as? String ?? ""
        artist = d["artist"] as? String ?? ""
        album = d["album"] as? String ?? ""
        albumArtist = d["albumartist"] as? String ?? ""
        year = d["year"] as? String ?? ""
        track = d["track"] as? String ?? ""
        genre = d["genre"] as? String ?? ""
        lyrics = d["lyrics"] as? String ?? ""
        coverPath = d["cover"] as? String ?? ""
        hasCover = d["hasCover"] as? Bool ?? false
        hasLyrics = d["hasLyrics"] as? Bool ?? false
        duration = d["duration"] as? Int ?? 0
        bitrate = d["bitrate"] as? Int ?? 0
        fileSizeBytes = Self.fileSize(of: url)
        addedDate = Self.addedDate(of: url, timestamp: d["added"] as? Double)
        editable = d["editable"] as? Bool ?? false
    }

    /// Used when tags can’t be read (for example, mutagen is missing).
    init(plain url: URL) {
        self.url = url
        kind = ""
        title = ""
        artist = ""
        album = ""
        albumArtist = ""
        year = ""
        track = ""
        genre = ""
        lyrics = ""
        coverPath = ""
        hasCover = false
        hasLyrics = false
        duration = 0
        bitrate = 0
        fileSizeBytes = Self.fileSize(of: url)
        addedDate = Self.addedDate(of: url, timestamp: nil)
        editable = false
    }

    private static func addedDate(of url: URL, timestamp: Double?) -> Date {
        if let timestamp, timestamp.isFinite {
            return Date(timeIntervalSince1970: timestamp)
        }
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return values?.creationDate ?? values?.contentModificationDate ?? .distantPast
    }

    private static func fileSize(of url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
}

enum DuplicateTrackMatcher {
    private struct Candidate {
        let url: URL
        let strictTitle: String
        let baseTitle: String
        let artistKeys: Set<String>
        let album: String
        let duration: Int

        var titleKeys: Set<String> {
            Set([strictTitle, baseTitle].filter { !$0.isEmpty })
        }
    }

    private struct IndexPair: Hashable {
        let first: Int
        let second: Int

        init(_ lhs: Int, _ rhs: Int) {
            first = min(lhs, rhs)
            second = max(lhs, rhs)
        }
    }

    private struct ArtistDurationBucket: Hashable {
        let artist: String
        let bucket: Int
    }

    static func duplicateURLs(in files: [MusicFile]) -> Set<URL> {
        let candidates = files.compactMap(makeCandidate)
        var titleGroups: [String: Set<Int>] = [:]
        var artistDurationGroups: [ArtistDurationBucket: [Int]] = [:]

        for (index, candidate) in candidates.enumerated() {
            for key in candidate.titleKeys {
                titleGroups[key, default: []].insert(index)
            }

            guard candidate.duration > 0 else { continue }
            for artist in candidate.artistKeys {
                let bucket = ArtistDurationBucket(
                    artist: artist,
                    bucket: candidate.duration / 4
                )
                artistDurationGroups[bucket, default: []].append(index)
            }
        }

        var pairs: Set<IndexPair> = []
        for indices in titleGroups.values {
            addPairs(Array(indices), to: &pairs)
        }

        for (bucket, indices) in artistDurationGroups {
            addPairs(indices, to: &pairs)

            let nextBucket = ArtistDurationBucket(
                artist: bucket.artist,
                bucket: bucket.bucket + 1
            )
            guard let nextIndices = artistDurationGroups[nextBucket] else { continue }
            for first in indices {
                for second in nextIndices {
                    pairs.insert(IndexPair(first, second))
                }
            }
        }

        var duplicates: Set<URL> = []
        for pair in pairs {
            let first = candidates[pair.first]
            let second = candidates[pair.second]
            if isDuplicateCandidate(first, second) {
                duplicates.insert(first.url)
                duplicates.insert(second.url)
            }
        }
        return duplicates
    }

    private static func addPairs(_ indices: [Int], to pairs: inout Set<IndexPair>) {
        guard indices.count > 1 else { return }
        for first in 0..<(indices.count - 1) {
            for second in (first + 1)..<indices.count {
                pairs.insert(IndexPair(indices[first], indices[second]))
            }
        }
    }

    private static func makeCandidate(_ file: MusicFile) -> Candidate? {
        let terms = file.searchTerms
        let strictTitle = normalizedText(terms.title)
        guard !strictTitle.isEmpty else { return nil }

        let artistValues = [
            file.artist,
            file.albumArtist,
            filenameArtist(file.fileName)
        ]
        let artistKeys = artistValues
            .lazy
            .map(normalizedArtists)
            .first(where: { !$0.isEmpty }) ?? []

        return Candidate(
            url: file.url,
            strictTitle: strictTitle,
            baseTitle: normalizedText(baseTitle(terms.title)),
            artistKeys: artistKeys,
            album: normalizedText(file.album),
            duration: file.duration
        )
    }

    private static func filenameArtist(_ fileName: String) -> String {
        let parts = fileName.components(separatedBy: " - ")
        return parts.count > 1 ? parts[0] : ""
    }

    private static func isDuplicateCandidate(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
        let exactTitle = lhs.strictTitle == rhs.strictTitle
        let sameBaseTitle = lhs.baseTitle == rhs.baseTitle
        let artistsKnown = !lhs.artistKeys.isEmpty && !rhs.artistKeys.isEmpty
        let bothArtistsMissing = lhs.artistKeys.isEmpty && rhs.artistKeys.isEmpty
        let sameArtist = !lhs.artistKeys.isDisjoint(with: rhs.artistKeys)
        let sameAlbum = !lhs.album.isEmpty && lhs.album == rhs.album
        let durationsCompatible = durationIsCompatible(lhs.duration, rhs.duration)
        let durationsClose = durationIsClose(lhs.duration, rhs.duration)

        if artistsKnown {
            if exactTitle && !sameArtist { return true }
            guard sameArtist else { return false }
            if exactTitle { return true }
            if sameBaseTitle {
                return durationsCompatible &&
                    (durationsClose || sameAlbum || (lhs.duration == 0 && rhs.duration == 0))
            }
            return titlesAreSimilar(lhs, rhs) && durationsClose
        }

        guard exactTitle || sameBaseTitle else { return false }
        return durationsCompatible &&
            (sameAlbum || durationsClose ||
                (bothArtistsMissing && lhs.duration == 0 && rhs.duration == 0))
    }

    private static func titlesAreSimilar(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
        for left in lhs.titleKeys {
            for right in rhs.titleKeys where left != right {
                let leftCharacters = Array(left)
                let rightCharacters = Array(right)
                let longest = max(leftCharacters.count, rightCharacters.count)
                guard longest >= 8 else { continue }
                let maximumDistance = max(1, longest / 10)
                if editDistance(leftCharacters, rightCharacters, limit: maximumDistance) <= maximumDistance {
                    return true
                }
            }
        }
        return false
    }

    private static func editDistance(
        _ lhs: [Character],
        _ rhs: [Character],
        limit: Int
    ) -> Int {
        var previous = Array(0...rhs.count)
        for (leftIndex, leftCharacter) in lhs.enumerated() {
            var current = [leftIndex + 1] + Array(repeating: 0, count: rhs.count)
            var rowMinimum = current[0]

            for (rightIndex, rightCharacter) in rhs.enumerated() {
                let substitutionCost = leftCharacter == rightCharacter ? 0 : 1
                current[rightIndex + 1] = min(
                    previous[rightIndex + 1] + 1,
                    current[rightIndex] + 1,
                    previous[rightIndex] + substitutionCost
                )
                rowMinimum = min(rowMinimum, current[rightIndex + 1])
            }

            if rowMinimum > limit { return limit + 1 }
            previous = current
        }
        return previous[rhs.count]
    }

    private static func durationIsClose(_ lhs: Int, _ rhs: Int) -> Bool {
        guard lhs > 0, rhs > 0 else { return false }
        let tolerance = max(3, Int(Double(max(lhs, rhs)) * 0.03))
        return abs(lhs - rhs) <= tolerance
    }

    private static func durationIsCompatible(_ lhs: Int, _ rhs: Int) -> Bool {
        guard lhs > 0, rhs > 0 else { return true }
        let tolerance = max(3, Int(Double(max(lhs, rhs)) * 0.02))
        return abs(lhs - rhs) <= tolerance
    }

    private static func normalizedArtists(_ value: String) -> Set<String> {
        let primaryArtist = removingFeaturedCredits(from: value)
        let separatedArtists = primaryArtist
            .replacingOccurrences(
                of: #"\s+(?:and|x)\s+"#,
                with: "|",
                options: [.regularExpression, .caseInsensitive]
            )
            .replacingOccurrences(of: "&", with: "|")
        let ignored = Set(["unknown", "unknownartist", "variousartists", "none", "na"])
        let names = separatedArtists
            .components(separatedBy: CharacterSet(charactersIn: ",;/|"))
            .map(normalizedText)
            .filter { !$0.isEmpty && !ignored.contains($0) }
        guard !names.isEmpty else { return [] }

        let canonical = names.sorted().joined()
        var keys: Set<String> = [canonical]
        if canonical.hasPrefix("the"), canonical.count > 3 {
            keys.insert(String(canonical.dropFirst(3)))
        }
        return keys
    }

    private static func baseTitle(_ value: String) -> String {
        var title = removingFeaturedCredits(from: value)
        let suffixPatterns = [
            #"(?i)\s*[-–—]\s*(?:official(?:\s+music)?\s+video|official\s+audio|lyrics?(?:\s+video)?|audio|visuali[sz]er|hd|4k)\s*$"#,
            #"(?i)\s*[\(\[]\s*(?:official(?:\s+music)?\s+video|official\s+audio|lyrics?(?:\s+video)?|audio|visuali[sz]er|hd|4k)\s*[\)\]]\s*$"#,
            #"(?i)\s*[\(\[]?\s*remaster(?:ed)?(?:\s+\d{4})?\s*[\)\]]?\s*$"#,
            #"(?i)\s*[\(\[]\s*(?:\d+|copy(?:\s+\d+)?)\s*[\)\]]\s*$"#,
            #"(?i)\s+-\s+copy(?:\s+\d+)?\s*$"#
        ]
        for pattern in suffixPatterns {
            title = title.replacingOccurrences(
                of: pattern,
                with: "",
                options: .regularExpression
            )
        }
        return title
    }

    private static func removingFeaturedCredits(from value: String) -> String {
        value.replacingOccurrences(
            of: #"(?i)\s*(?:\(|\[)?\s*(?:feat(?:uring)?|ft)\.?\s+.*$"#,
            with: "",
            options: .regularExpression
        )
    }

    private static func normalizedText(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
    }
}

enum CoverChange: Equatable {
    case keep
    case remove
    case set(String)
}

struct TagEdit: Equatable {
    var title = ""
    var artist = ""
    var album = ""
    var albumArtist = ""
    var year = ""
    var track = ""
    var genre = ""
    var lyrics = ""

    init() {}

    init(_ f: MusicFile) {
        title = f.title
        artist = f.artist
        album = f.album
        albumArtist = f.albumArtist
        year = f.year
        track = f.track
        genre = f.genre
        lyrics = f.lyrics
    }

    /// Only the fields that changed are sent, so untouched tags are never rewritten.
    func payload(changedFrom old: TagEdit, cover: CoverChange) -> [String: Any] {
        var d: [String: Any] = [:]

        if title != old.title { d["title"] = title }
        if artist != old.artist { d["artist"] = artist }
        if album != old.album { d["album"] = album }
        if albumArtist != old.albumArtist { d["albumartist"] = albumArtist }
        if year != old.year { d["year"] = year }
        if track != old.track { d["track"] = track }
        if genre != old.genre { d["genre"] = genre }
        if lyrics != old.lyrics { d["lyrics"] = lyrics }

        switch cover {
        case .keep:
            d["coverAction"] = "keep"
        case .remove:
            d["coverAction"] = "remove"
        case .set(let path):
            d["coverAction"] = "set"
            d["coverPath"] = path
        }

        return d
    }
}

