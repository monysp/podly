import SwiftUI
import AppKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers

// MARK: - Library Model

final class LibraryModel: ObservableObject {
    struct Toast: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let isError: Bool
    }

    struct SaveResult {
        var file: MusicFile?
        var error: String?
        var warning: String?
    }

    enum BatchKind {
        case lyrics
        case covers

        var label: String { self == .lyrics ? "lyrics" : "covers" }
    }

    @Published var files: [MusicFile] = []
    @Published var isLoading = false
    @Published var toolsMissing = false
    @Published var toast: Toast?
    @Published var busy: Set<URL> = []
    @Published var batchStatus: String?
    @Published private(set) var lyricsNotFoundPaths: Set<String>

    private var cancelBatch = false
    private var batchControl: DownloadJobControl?
    private var batchTask: Task<Void, Never>?
    private let lyricsNotFoundDefaultsKey = "lyricsNotFoundPaths"
    private var loadedFolderPath: String?
    private var loadedFolderModificationDate: Date?
    private var scanningFolderPath: String?
    private var pendingReload: (folder: URL, force: Bool)?

    let coverDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("spotdl-covers").path

    init() {
        lyricsNotFoundPaths = Set(
            UserDefaults.standard.stringArray(forKey: lyricsNotFoundDefaultsKey) ?? []
        )
    }

    var isBatching: Bool { batchStatus != nil }

    func markLyricsNotFound(for file: MusicFile) {
        lyricsNotFoundPaths.insert(file.url.path)
        persistLyricsNotFoundPaths()
    }

    func clearLyricsNotFound(for file: MusicFile) {
        lyricsNotFoundPaths.remove(file.url.path)
        persistLyricsNotFoundPaths()
    }

    private func persistLyricsNotFoundPaths() {
        UserDefaults.standard.set(Array(lyricsNotFoundPaths), forKey: lyricsNotFoundDefaultsKey)
    }

    // MARK: Feedback

    func showToast(_ text: String, error: Bool = false) {
        let item = Toast(text: text, isError: error)

        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
            toast = item
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
            guard let self, self.toast?.id == item.id else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                self.toast = nil
            }
        }
    }

    // MARK: Loading

    func reload(folder: URL, force: Bool = false) {
        let folderModificationDate = Self.modificationDate(of: folder)
        if !force,
           loadedFolderPath == folder.path,
           loadedFolderModificationDate == folderModificationDate {
            return
        }

        if isLoading {
            if scanningFolderPath == folder.path && !force {
                pendingReload = nil
                return
            }
            pendingReload = (folder, force)
            return
        }

        isLoading = true
        scanningFolderPath = folder.path
        let cachedFiles = files

        DispatchQueue.global(qos: .userInitiated).async {
            let fileCache = Dictionary(uniqueKeysWithValues: cachedFiles.map { file in
                (
                    file.url.path,
                    [
                        "mtime": file.modifiedDate.timeIntervalSince1970,
                        "size": file.fileSizeBytes
                    ]
                )
            })
            let result = TagService.run([
                "action": "scan",
                "folder": folder.path,
                "coverDir": self.coverDir,
                "cache": fileCache
            ])

            var list: [MusicFile] = []
            var unchangedPaths: [String] = []
            var missing = false

            if let items = result["files"] as? [[String: Any]] {
                list = items.map { MusicFile(json: $0) }
                unchangedPaths = result["unchanged"] as? [String] ?? []
            } else {
                missing = true
                list = LibraryModel.plainListing(folder)
            }

            if !missing, !unchangedPaths.isEmpty {
                let cachedFilesByPath = Dictionary(uniqueKeysWithValues: cachedFiles.map {
                    ($0.url.path, $0)
                })
                list += unchangedPaths.compactMap { cachedFilesByPath[$0] }
                list.sort { $0.modifiedDate > $1.modifiedDate }
            }

            DispatchQueue.main.async {
                self.isLoading = false
                self.scanningFolderPath = nil
                if let pendingReload = self.pendingReload {
                    self.pendingReload = nil
                    self.reload(folder: pendingReload.folder, force: pendingReload.force)
                    return
                }

                self.files = list
                self.toolsMissing = missing
                self.loadedFolderPath = folder.path
                self.loadedFolderModificationDate = Self.modificationDate(of: folder)
            }
        }
    }

    private static func modificationDate(of folder: URL) -> Date? {
        try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    /// File names only — used when tags can’t be read.
    private static func plainListing(_ folder: URL) -> [MusicFile] {
        let audio: Set<String> = ["mp3", "m4a", "flac", "ogg", "opus", "wav"]

        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        return urls
            .filter { audio.contains($0.pathExtension.lowercased()) }
            .map { MusicFile(plain: $0) }
            .sorted { $0.modifiedDate > $1.modifiedDate }
    }

    func replace(_ updated: MusicFile) {
        if let index = files.firstIndex(where: { $0.url == updated.url }) {
            files[index] = updated
        }
        if updated.hasLyrics {
            clearLyricsNotFound(for: updated)
        }
    }

    /// Full read of one file: all tags, lyrics and a preview of the cover.
    func readDetail(_ file: MusicFile, completion: @escaping (MusicFile?, String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = TagService.run([
                "action": "read",
                "path": file.url.path,
                "coverDir": self.coverDir
            ])

            DispatchQueue.main.async {
                if let dict = result["file"] as? [String: Any] {
                    completion(MusicFile(json: dict), nil)
                } else {
                    completion(nil, result["error"] as? String ?? "Couldn’t read this file.")
                }
            }
        }
    }

    // MARK: Saving

    func save(_ file: MusicFile, edits: [String: Any], completion: @escaping (SaveResult) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = TagService.run([
                "action": "write",
                "path": file.url.path,
                "edits": edits
            ])

            if let error = result["error"] as? String {
                DispatchQueue.main.async {
                    completion(SaveResult(file: nil, error: error, warning: nil))
                }
                return
            }

            let fresh = TagService.run([
                "action": "read",
                "path": file.url.path,
                "coverDir": self.coverDir
            ])
            let updated = (fresh["file"] as? [String: Any]).map { MusicFile(json: $0) }

            DispatchQueue.main.async {
                if let updated { self.replace(updated) }
                completion(SaveResult(
                    file: updated,
                    error: nil,
                    warning: result["warning"] as? String
                ))
            }
        }
    }

    // MARK: File actions

    func rename(_ file: MusicFile) {
        let name = [file.artist, file.title]
            .filter { !$0.isEmpty }
            .joined(separator: " - ")

        guard !file.title.isEmpty, !name.isEmpty else {
            showToast("Add a title first, then rename.", error: true)
            return
        }

        let safe = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespaces)

        let destination = file.url
            .deletingLastPathComponent()
            .appendingPathComponent(safe)
            .appendingPathExtension(file.url.pathExtension)

        if destination == file.url {
            showToast("Already named that way.")
            return
        }

        if FileManager.default.fileExists(atPath: destination.path) {
            showToast("A file with that name already exists.", error: true)
            return
        }

        do {
            try FileManager.default.moveItem(at: file.url, to: destination)

            if let index = files.firstIndex(where: { $0.url == file.url }) {
                files[index].url = destination
            }
            showToast("Renamed to “\(destination.lastPathComponent)”")
        } catch {
            showToast("Couldn’t rename: \(error.localizedDescription)", error: true)
        }
    }

    func trash(_ file: MusicFile) {
        do {
            try FileManager.default.trashItem(at: file.url, resultingItemURL: nil)
            files.removeAll { $0.url == file.url }
            showToast("Moved to Trash")
        } catch {
            showToast("Couldn’t move to Trash: \(error.localizedDescription)", error: true)
        }
    }

    /// Lets spotDL match the song on Spotify and rewrite its tags, cover and lyrics.
    func retag(_ file: MusicFile) {
        guard !busy.contains(file.url) else { return }
        busy.insert(file.url)

        DispatchQueue.global(qos: .userInitiated).async {
            var succeeded = false

            if let executable = SpotDLService.findExecutable() {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = ["meta", file.url.path]
                process.currentDirectoryURL = file.url.deletingLastPathComponent()
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice

                if (try? process.run()) != nil {
                    process.waitUntilExit()
                    succeeded = process.terminationStatus == 0
                }
            }

            let fresh = succeeded
                ? TagService.run(["action": "read", "path": file.url.path])
                : [:]

            DispatchQueue.main.async {
                self.busy.remove(file.url)

                if succeeded {
                    if let dict = fresh["file"] as? [String: Any] {
                        self.replace(MusicFile(json: dict))
                    }
                    self.showToast("Updated from Spotify")
                } else {
                    self.showToast("spotDL couldn’t update this file.", error: true)
                }
            }
        }
    }

    // MARK: Batch

    func stopBatch() {
        cancelBatch = true
        batchControl?.cancel()
        batchTask?.cancel()
    }

    /// Adds lyrics or covers to every song that is missing them.
    func startBatch(_ kind: BatchKind) {
        guard !isBatching else { return }

        let targets = files.filter {
            $0.editable &&
            (kind == .lyrics
                ? (!$0.hasLyrics && !lyricsNotFoundPaths.contains($0.url.path))
                : !$0.hasCover)
        }

        guard !targets.isEmpty else {
            showToast("Every song already has \(kind.label), or previous lyric searches found no match.")
            return
        }

        cancelBatch = false
        let control = DownloadJobControl()
        batchControl = control
        batchStatus = "Adding \(kind.label) · 0 of \(targets.count)"

        batchTask = Task { @MainActor in
            var added = 0
            var notFound = 0
            var lookupErrors = 0

            for (index, file) in targets.enumerated() {
                if cancelBatch || Task.isCancelled || control.isCancelled { break }

                batchStatus = "Adding \(kind.label) · \(index + 1) of \(targets.count)"

                let terms = file.searchTerms
                var edits: [String: Any]?
                var preparedCover: PreparedCover?
                defer {
                    if let preparedCover {
                        CoverTool.removePreparedCover(at: preparedCover.path)
                    }
                }

                switch kind {
                case .lyrics:
                    let result = await OnlineLookup.lyrics(
                        title: terms.title,
                        artist: terms.artist,
                        duration: file.duration,
                        control: control
                    )
                    switch result {
                    case .found(let found):
                        let text = found.plain.flatMap { $0.isEmpty ? nil : $0 }
                            ?? found.synced.map(OnlineLookup.stripTimestamps)
                        if let text, !text.isEmpty {
                            edits = ["lyrics": text]
                            clearLyricsNotFound(for: file)
                        } else {
                            markLyricsNotFound(for: file)
                            notFound += 1
                        }
                    case .notFound:
                        markLyricsNotFound(for: file)
                        notFound += 1
                    case .unavailable:
                        lookupErrors += 1
                    case .cancelled:
                        break
                    }

                case .covers:
                    switch await OnlineLookup.cover(
                        title: terms.title,
                        artist: terms.artist,
                        control: control
                    ) {
                    case .found(let cover):
                        preparedCover = cover
                        edits = ["coverAction": "set", "coverPath": cover.path]
                    case .notFound:
                        notFound += 1
                    case .unavailable:
                        lookupErrors += 1
                    case .cancelled:
                        break
                    }
                }

                if cancelBatch || Task.isCancelled || control.isCancelled { break }
                if let edits {
                    let result = await TagService.runAsync([
                        "action": "write",
                        "path": file.url.path,
                        "edits": edits
                    ], control: control)

                    if control.isCancelled || Task.isCancelled { break }
                    if result["error"] == nil,
                       let i = files.firstIndex(where: { $0.url == file.url }) {
                        if kind == .lyrics {
                            files[i].hasLyrics = true
                            clearLyricsNotFound(for: files[i])
                        } else {
                            files[i].hasCover = true
                        }
                        added += 1
                    }
                }

                if index + 1 < targets.count && !control.isCancelled {
                    let delay: UInt64 = kind == .lyrics ? 400_000_000 : 3_000_000_000
                    try? await Task.sleep(nanoseconds: delay)
                }
            }

            let stopped = cancelBatch || Task.isCancelled || control.isCancelled
            batchStatus = nil
            batchControl = nil
            batchTask = nil
            let summary: String
            if stopped {
                summary = "Stopped · added \(kind.label) to \(added) songs"
            } else if kind == .lyrics && notFound > 0 {
                let errors = lookupErrors > 0 ? " · \(lookupErrors) lookup errors" : ""
                summary = "Added lyrics to \(added) · \(notFound) not found and skipped next time\(errors)"
            } else if lookupErrors > 0 {
                summary = "Added \(kind.label) to \(added) · couldn’t check \(lookupErrors) songs; they can be retried"
            } else if notFound > 0 {
                summary = "Added covers to \(added) · \(notFound) not found"
            } else {
                summary = "Added \(kind.label) to \(added) of \(targets.count) songs"
            }
            showToast(summary, error: !stopped && lookupErrors > 0)
        }
    }
}

struct PlaybackProgress: Equatable {
    var currentTime = 0.0
    var duration = 0.0
    var volume = 1.0
}

@MainActor
final class PlaybackProgressModel: ObservableObject {
    @Published private(set) var value = PlaybackProgress()

    func update(
        currentTime: Double? = nil,
        duration: Double? = nil,
        volume: Double? = nil
    ) {
        var next = value
        if let currentTime { next.currentTime = currentTime }
        if let duration { next.duration = duration }
        if let volume { next.volume = volume }
        if next != value { value = next }
    }
}

@MainActor
final class AudioPlayerModel: ObservableObject {
    @Published private(set) var queue: [MusicFile] = []
    @Published private(set) var currentIndex: Int?
    @Published private(set) var isPlaying = false
    @Published private(set) var playbackError: String?

    let progress = PlaybackProgressModel()
    private let player = AVPlayer()
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var itemStatusObservation: NSKeyValueObservation?

    var currentTrack: MusicFile? {
        guard let currentIndex, queue.indices.contains(currentIndex) else { return nil }
        return queue[currentIndex]
    }

    init() {
        player.volume = Float(progress.value.volume)
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if time.seconds.isFinite {
                    let nextTime = max(0, time.seconds)
                    if abs(progress.value.currentTime - nextTime) >= 0.05 {
                        progress.update(currentTime: nextTime)
                    }
                }
                if let seconds = player.currentItem?.duration.seconds, seconds.isFinite {
                    let nextDuration = max(0, seconds)
                    if abs(progress.value.duration - nextDuration) >= 0.1 {
                        progress.update(duration: nextDuration)
                    }
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let currentIndex, currentIndex + 1 < queue.count {
                    startTrack(at: currentIndex + 1)
                } else {
                    isPlaying = false
                    progress.update(currentTime: progress.value.duration)
                }
            }
        }
    }

    func play(_ file: MusicFile, from files: [MusicFile]) {
        let currentURL = currentTrack?.url
        queue = files
        guard let index = queue.firstIndex(where: { $0.url == file.url }) else { return }

        if currentURL == file.url, player.currentItem != nil {
            togglePlayback()
        } else {
            startTrack(at: index)
        }
    }

    func togglePlayback() {
        guard player.currentItem != nil else {
            if let currentIndex { startTrack(at: currentIndex) }
            return
        }

        if player.timeControlStatus == .playing {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            isPlaying = true
        }
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        itemStatusObservation = nil
        queue = []
        currentIndex = nil
        isPlaying = false
        progress.update(currentTime: 0, duration: 0)
        playbackError = nil
    }

    func previous() {
        guard let currentIndex else { return }
        if progress.value.currentTime > 3 {
            seek(to: 0)
        } else if currentIndex > 0 {
            startTrack(at: currentIndex - 1)
        }
    }

    func next() {
        guard let currentIndex, currentIndex + 1 < queue.count else { return }
        startTrack(at: currentIndex + 1)
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        player.seek(to: CMTime(seconds: max(0, seconds), preferredTimescale: 600))
        progress.update(currentTime: max(0, seconds))
    }

    func setVolume(_ value: Double) {
        guard value.isFinite else { return }
        let nextVolume = min(max(value, 0), 1)
        progress.update(volume: nextVolume)
        player.volume = Float(nextVolume)
    }

    private func startTrack(at index: Int) {
        guard queue.indices.contains(index) else { return }
        currentIndex = index
        progress.update(currentTime: 0, duration: 0)
        playbackError = nil
        let item = AVPlayerItem(url: queue[index].url)
        itemStatusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let message = item.error?.localizedDescription ?? "This audio format could not be played."
            Task { @MainActor [weak self] in
                self?.playbackError = message
                self?.isPlaying = false
            }
        }
        player.replaceCurrentItem(with: item)
        player.play()
        isPlaying = true
    }
}

struct MiniPlayerView: View {
    @ObservedObject var player: AudioPlayerModel
    @ObservedObject var progress: PlaybackProgressModel
    @State private var artwork: NSImage?

    var body: some View {
        HStack(spacing: 14) {
            playerArtwork
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 3) {
                Text(player.currentTrack?.displayTitle ?? "")
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Text(player.playbackError ?? player.currentTrack?.subtitle ?? "")
                    .font(.system(size: 11))
                    .foregroundStyle(player.playbackError == nil ? Color.secondary : Color.red)
                    .lineLimit(1)
            }
            .frame(width: 180, alignment: .leading)

            Spacer(minLength: 4)

            HStack(spacing: 18) {
                Button { player.previous() } label: {
                    Image(systemName: "backward.end.fill")
                }
                .help("Previous track")
                .disabled(player.queue.count < 2)

                Button { player.togglePlayback() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .help(player.isPlaying ? "Pause" : "Play")

                Button { player.next() } label: {
                    Image(systemName: "forward.end.fill")
                }
                .help("Next track")
                .disabled(player.queue.count < 2)
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            HStack(spacing: 7) {
                Image(systemName: progress.value.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                Slider(
                    value: Binding(
                        get: { progress.value.volume },
                        set: { player.setVolume($0) }
                    ),
                    in: 0...1
                )
                .frame(width: 84)
                .accessibilityLabel("Preview volume")
                .help("Preview volume")
            }

            Spacer(minLength: 4)

            VStack(spacing: 1) {
                Slider(
                    value: Binding(
                        get: { progress.value.currentTime },
                        set: { player.seek(to: $0) }
                    ),
                    in: 0...max(progress.value.duration, 1)
                )
                HStack {
                    Text(Self.time(progress.value.currentTime))
                    Spacer()
                    Text(Self.time(progress.value.duration))
                }
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: 300)
            .disabled(progress.value.duration <= 0)

            Button { player.stop() } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Stop and close player")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .task(id: player.currentTrack?.coverPath) {
            artwork = nil
            guard let track = player.currentTrack,
                  track.hasCover
            else { return }
            let path = track.coverPath
            let cgImage = await CoverTool.thumbnailCGImageAsync(
                at: URL(fileURLWithPath: path),
                maxPixelSize: 96
            )
            guard !Task.isCancelled else { return }
            artwork = cgImage.map(CoverTool.image(from:))
        }
    }

    @ViewBuilder
    private var playerArtwork: some View {
        if let artwork {
            Image(nsImage: artwork)
                .resizable()
                .scaledToFill()
        } else {
            ZStack {
                Color.primary.opacity(0.07)
                Image(systemName: "music.note")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private static func time(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0:00" }
        let value = max(0, Int(seconds))
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}

