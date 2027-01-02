import SwiftUI
import AppKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers

private final class DownloadOutputStats {
    private(set) var downloaded = 0
    private(set) var skipped = 0
    private(set) var lookupErrors = 0
    private(set) var noResults = 0
    private(set) var indicatesDuplicate = false
    private(set) var indicatesExistingFile = false
    private(set) var indicatesNotFound = false
    private var tail = ""

    func reset() {
        downloaded = 0
        skipped = 0
        lookupErrors = 0
        noResults = 0
        indicatesDuplicate = false
        indicatesExistingFile = false
        indicatesNotFound = false
        tail = ""
    }

    func append(_ text: String) {
        let previousTail = tail
        let combined = (previousTail + text).lowercased()
        let boundary = combined.index(combined.startIndex, offsetBy: previousTail.count)

        downloaded += count("downloaded \"", in: combined, after: boundary)
        skipped += count("skipping", in: combined, after: boundary)
        lookupErrors += count("lookuperror", in: combined, after: boundary)
        noResults += count("no results found", in: combined, after: boundary)
        indicatesExistingFile = indicatesExistingFile ||
            count("already exists", in: combined, after: boundary) > 0 ||
            count("file exists", in: combined, after: boundary) > 0 ||
            count("already downloaded", in: combined, after: boundary) > 0
        indicatesDuplicate = indicatesDuplicate ||
            indicatesExistingFile ||
            count("skipping", in: combined, after: boundary) > 0
        indicatesNotFound = indicatesNotFound ||
            count("no results", in: combined, after: boundary) > 0 ||
            count("could not find", in: combined, after: boundary) > 0 ||
            count("no song", in: combined, after: boundary) > 0 ||
            count("song not found", in: combined, after: boundary) > 0 ||
            count("no matches", in: combined, after: boundary) > 0
        tail = String(combined.suffix(24))
    }

    private func count(_ marker: String, in text: String, after boundary: String.Index) -> Int {
        var matches = 0
        var start = text.startIndex

        while let range = text.range(of: marker, range: start..<text.endIndex) {
            if range.upperBound > boundary { matches += 1 }
            start = range.upperBound
        }

        return matches
    }
}

private final class DownloadLogBuffer {
    var text = ""
    var characterCount = 0
    var flushScheduled = false
}

// MARK: - Home

struct HomeView: View {
    @Environment(\.podlyTheme) private var theme
    @State private var query = ""
    @State private var downloadLog = DownloadLogModel()
    @State private var isDownloading = false
    @State private var showLogs = false
    @State private var appeared = false
    @State private var downloadCount = 0
    @State private var downloadStatus: DownloadStatus = .ready
    @State private var tracks: [TrackInfo] = []
    @State private var completedTracks = 0
    @State private var downloadProgress = DownloadProgressModel()
    @State private var metadataLoaded = false
    @State private var outputStats = DownloadOutputStats()
    @State private var pendingLog = DownloadLogBuffer()
    @State private var recentFiles: [RecentFile] = []
    @State private var recentGeneration = 0
    @State private var hasLoadedRecentFiles = false
    @State private var lookupFailed = false
    @State private var missedCount = 0
    @State private var activeDownloadSource: DownloadSource = .spotDL
    @State private var homeResetTask: Task<Void, Never>?
    @State private var downloadQueue: [DownloadQueueItem] = []
    @State private var queueSummary = DownloadQueueSummary([])
    @State private var queueSummaryGeneration = 0
    @State private var isUpdatingQueueSummary = false
    @State private var queueSaveGeneration = 0
    @AppStorage("downloadQueueData")
    private var downloadQueueData = Data()
    @State private var didRestoreDownloadQueue = false
    @State private var activeQueueID: UUID?
    @State private var activeQueueInput = ""
    @State private var queuePaused = false
    @State private var downloadControl: DownloadJobControl?
    @State private var showQueue = false
    @State private var nextSourceOverride: DownloadSource?

    @AppStorage("customOutputFolderPath")
    private var customOutputPath: String =
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/songs").path

    @AppStorage("primaryDownloadSource")
    private var primaryDownloadSourceRawValue = DownloadSource.spotDL.rawValue

    private var primaryDownloadSource: DownloadSource {
        DownloadSource(rawValue: primaryDownloadSourceRawValue) ?? .spotDL
    }

    private func appendLog(_ text: String) {
        downloadLog.append(text)
    }

    private func replaceLog(with text: String) {
        flushPendingLog()
        downloadLog.replace(with: text)
    }

    private func flushPendingLog() {
        let text = pendingLog.text
        pendingLog.text = ""
        pendingLog.characterCount = 0
        pendingLog.flushScheduled = false
        if !text.isEmpty { appendLog(text) }
    }

    private func showDownloadLog() {
        flushPendingLog()
        downloadLog.flush()
        showLogs = true
    }

    private var outputFolder: URL {
        URL(fileURLWithPath: customOutputPath)
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Spacer()

                Button {
                    NSWorkspace.shared.open(outputFolder)
                } label: {
                    Image(systemName: "folder")
                }
                .help("Open download folder")

                Button {
                    showDownloadLog()
                } label: {
                    Image(systemName: "terminal")
                }
                .help("View logs")

                Button {
                    showQueue.toggle()
                } label: {
                    Label(
                        "\(queueSummary.activeCount)",
                        systemImage: "text.badge.plus"
                    )
                }
                .help("Download queue")
                .popover(isPresented: $showQueue, arrowEdge: .top) {
                    downloadQueuePopover
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 22)
            .padding(.top, 16)

            Spacer(minLength: 0)

            VStack(spacing: 24) {
                if currentTrack == nil {
                    hero
                        .transition(
                            .opacity.combined(with: .scale(scale: 0.9, anchor: .bottom))
                        )
                }

                VStack(spacing: 18) {
                    searchField
                    nowPlayingSlot
                }
            }
            .animation(.spring(response: 0.5, dampingFraction: 0.85), value: currentTrack != nil)
            .frame(maxWidth: 460)
            .padding(.horizontal, 28)
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 8)

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Image(systemName: "folder")

                Text(outputFolder.path)
                    .lineLimit(1)
                    .truncationMode(.head)

                Button("Change") {
                    selectOutputFolder()
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(isDownloading)

                if downloadCount > 0 {
                    Text("·  \(downloadCount) saved this session")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.canvas)
        .onAppear {
            createOutputFolderIfNeeded()
            loadRecent()
            restoreDownloadQueueIfNeeded()

            withAnimation(.easeOut(duration: 0.45).delay(0.05)) {
                appeared = true
            }
        }
        .onChangeCompat(of: downloadQueue) { queue in
            queueSummaryGeneration &+= 1
            let generation = queueSummaryGeneration
            isUpdatingQueueSummary = true
            DispatchQueue.global(qos: .utility).async {
                let summary = DownloadQueueSummary(queue)
                DispatchQueue.main.async {
                    guard generation == queueSummaryGeneration else { return }
                    queueSummary = summary
                    isUpdatingQueueSummary = false
                }
            }
            saveDownloadQueue(queue)
        }
        .onChangeCompat(of: customOutputPath) { _ in loadRecent() }
        .sheet(isPresented: $showLogs) {
            LogView(log: downloadLog)
        }
        .task(id: isDownloading) {
            guard isDownloading else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    return
                }
                tick()
            }
        }
    }

    private func restoreDownloadQueueIfNeeded() {
        guard !didRestoreDownloadQueue else { return }
        didRestoreDownloadQueue = true
        guard !downloadQueueData.isEmpty else { return }

        do {
            downloadQueue = try JSONDecoder()
                .decode([DownloadQueueItem].self, from: downloadQueueData)
                .map { item in
                    var restoredItem = item
                    if restoredItem.status == .downloading {
                        restoredItem.status = .queued
                    }
                    return restoredItem
                }
            startNextQueuedDownload()
        } catch {
            appendLog("\nCould not restore the saved download queue: \(error.localizedDescription)\n")
            downloadQueueData = Data()
        }
    }

    private func saveDownloadQueue(_ queue: [DownloadQueueItem]) {
        queueSaveGeneration &+= 1
        let generation = queueSaveGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            guard generation == queueSaveGeneration else { return }
            DispatchQueue.global(qos: .utility).async {
                do {
                    let data = try JSONEncoder().encode(queue)
                    DispatchQueue.main.async {
                        guard generation == queueSaveGeneration else { return }
                        downloadQueueData = data
                    }
                } catch {
                    let message = error.localizedDescription
                    DispatchQueue.main.async {
                        guard generation == queueSaveGeneration else { return }
                        appendLog("\nCould not save the download queue: \(message)\n")
                    }
                }
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)

            TextField("Song, artist, Spotify, YouTube, or SoundCloud URL", text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .onSubmit { download() }

            if !trimmedQuery.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { query = "" }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Clear")
                .transition(.opacity)

                Button {
                    download()
                } label: {
                    Image(systemName: isDownloading ? "text.badge.plus" : "arrow.down.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help(isDownloading ? "Add to download queue" : "Download")
                .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            .regularMaterial,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
        }
        .animation(.easeInOut(duration: 0.15), value: trimmedQuery.isEmpty)
        .animation(.easeInOut(duration: 0.15), value: isDownloading)
    }

    private var downloadQueuePopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Download Queue")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button {
                    showQueue = false
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .help("Close queue")

                if isDownloading || queuePaused {
                    Button(queuePaused ? "Resume" : "Pause") {
                        toggleQueuePause()
                    }
                    .controlSize(.small)
                }

                if isDownloading {
                    Button("Cancel") {
                        cancelActiveDownload()
                    }
                    .controlSize(.small)
                }

                if queueSummary.hasFinishedItems {
                    Button("Clear finished") {
                        clearFinishedQueueItems()
                    }
                    .controlSize(.small)
                }
            }

            if !downloadQueue.isEmpty {
                HStack(spacing: 10) {
                    Text("Queued: \(queueSummary.queuedCount)")
                    Text("Completed: \(queueSummary.completedCount)")
                    if queueSummary.failedCount > 0 {
                        Text("Failed: \(queueSummary.failedCount)")
                    }
                }
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            }

            if downloadQueue.isEmpty {
                Text("Add songs using the search box.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 12)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(downloadQueue) { item in
                            downloadQueueRow(item)
                        }
                    }
                }
                .frame(maxHeight: 300)
            }
        }
        .padding(14)
        .frame(width: 360)
    }

    private func downloadQueueRow(_ item: DownloadQueueItem) -> some View {
        let queuedPosition = queueSummary.queuedPosition(for: item.id)
        return HStack(spacing: 9) {
            Image(systemName: queueIcon(for: item.status))
                .foregroundStyle(queueTint(for: item.status))
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.input)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                Text(LocalizedStringKey(item.status == .downloading && queuePaused ? "Paused" : item.status.title))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            if item.status == .failed || item.status == .cancelled {
                Button {
                    retryQueueItem(item)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .help("Retry")
            } else if item.status == .downloading {
                Button {
                    cancelActiveDownload()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .help("Cancel this download")
            } else if item.status == .queued {
                HStack(spacing: 8) {
                    Button {
                        moveQueuedItem(item, by: -1)
                    } label: {
                        Image(systemName: "chevron.up")
                    }
                    .disabled(
                        isUpdatingQueueSummary ||
                            queuedPosition == nil ||
                            queuedPosition == 0
                    )
                    .help("Move earlier")

                    Button {
                        moveQueuedItem(item, by: 1)
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .disabled(
                        isUpdatingQueueSummary ||
                            queuedPosition == nil ||
                            queuedPosition == queueSummary.queuedCount - 1
                    )
                    .help("Move later")

                    Button {
                        cancelQueuedItem(item)
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .help("Remove from queue")
                }
                .buttonStyle(.plain)
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
    }

    private func queueIcon(for status: DownloadQueueStatus) -> String {
        switch status {
        case .queued: return "clock"
        case .downloading: return queuePaused ? "pause.circle" : "arrow.down.circle"
        case .failed: return "exclamationmark.circle"
        case .completed: return "checkmark.circle"
        case .cancelled: return "xmark.circle"
        }
    }

    private func queueTint(for status: DownloadQueueStatus) -> Color {
        switch status {
        case .queued: return .secondary
        case .downloading: return .accentColor
        case .failed, .cancelled: return .orange
        case .completed: return .green
        }
    }

    private func clearFinishedQueueItems() {
        downloadQueue.removeAll {
            $0.status == .completed || $0.status == .failed || $0.status == .cancelled
        }
    }

    private func moveQueuedItem(_ item: DownloadQueueItem, by offset: Int) {
        guard !isUpdatingQueueSummary else { return }
        guard let position = queueSummary.queuedPosition(for: item.id) else { return }
        let targetPosition = position + offset
        guard let sourceIndex = queueSummary.queueIndex(atQueuedPosition: position),
              let targetIndex = queueSummary.queueIndex(atQueuedPosition: targetPosition)
        else { return }
        downloadQueue.swapAt(sourceIndex, targetIndex)
    }

    private var nowPlayingSlot: some View {
        VStack(spacing: 10) {
            ZStack(alignment: .top) {
                if let track = currentTrack {
                    NowPlayingCard(
                        track: track,
                        downloadProgress: downloadProgress,
                        status: downloadStatus,
                        position: min(completedTracks + 1, tracks.count),
                        total: tracks.count,
                        metadataLoaded: metadataLoaded,
                        lookupFailed: lookupFailed
                    )
                    .transition(
                        .asymmetric(
                            insertion: .scale(scale: 0.92, anchor: .top)
                                .combined(with: .opacity),
                            removal: .opacity
                        )
                    )
                } else {
                    emptyHint
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: 100, alignment: .top)

            statusLine
                .frame(height: 22)
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: currentTrack != nil)
        .animation(.easeInOut(duration: 0.2), value: downloadStatus)
    }

    // MARK: Friendly status

    private var clipboardLink: String? {
        guard let text = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              text.lowercased().hasPrefix("http"),
              text.lowercased().contains("spotify") ||
                BackupDownloadService.youtubeURL(from: text) != nil ||
                BackupDownloadService.soundCloudURL(from: text) != nil
        else { return nil }
        return text
    }

    private var spotdlMissing: Bool {
        downloadLog.fullText.contains("Could not find spotdl")
    }

    private var hero: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.accentColor, Color.accentColor.opacity(0.65)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 64, height: 64)
                    .shadow(color: Color.accentColor.opacity(0.35), radius: 14, y: 7)

                Image(systemName: "music.note")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(spacing: 4) {
                Text("Download music")
                    .font(.system(size: 24, weight: .semibold))

                Text("Search for a song, or paste a Spotify, YouTube, or SoundCloud link.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var emptyHint: some View {
        VStack(spacing: 16) {
            if query.isEmpty, let link = clipboardLink {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { query = link }
                } label: {
                    Label("Paste link", systemImage: "doc.on.clipboard")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if !recentFiles.isEmpty {
                recentSection
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 2)
    }

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Recent")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                ForEach(Array(recentFiles.enumerated()), id: \.element.id) { index, file in
                    if index > 0 {
                        Divider().padding(.leading, 40)
                    }

                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([file.url])
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "music.note")
                                .foregroundStyle(.secondary)
                                .frame(width: 18)

                            Text(file.name)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer(minLength: 8)

                            Text(Self.relativeFormatter.localizedString(for: file.date, relativeTo: Date()))
                                .foregroundStyle(.tertiary)
                        }
                        .font(.system(size: 12))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Show in Finder")
                }
            }
            .background(
                .thinMaterial,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.primary.opacity(0.06), lineWidth: 1)
            }
        }
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f
    }()

    private func loadRecent() {
        hasLoadedRecentFiles = false
        recentGeneration &+= 1
        let generation = recentGeneration
        let folder = outputFolder

        DispatchQueue.global(qos: .utility).async {
            let keys: [URLResourceKey] = [.contentModificationDateKey]
            let audio: Set<String> = ["mp3", "m4a", "flac", "ogg", "opus", "wav"]

            let urls = (try? FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            )) ?? []
            let keySet = Set(keys)
            var recent: [RecentFile] = []

            for url in urls where audio.contains(url.pathExtension.lowercased()) {
                guard let date = try? url.resourceValues(forKeys: keySet)
                    .contentModificationDate
                else { continue }
                let file = RecentFile(url: url, date: date)
                let index = recent.firstIndex { $0.date < date } ?? recent.endIndex
                recent.insert(file, at: index)
                if recent.count > 3 {
                    recent.removeLast()
                }
            }

            DispatchQueue.main.async {
                guard generation == recentGeneration else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    recentFiles = recent
                }
                hasLoadedRecentFiles = true
            }
        }
    }

    private func addRecentFile(_ url: URL) {
        guard hasLoadedRecentFiles else {
            loadRecent()
            return
        }
        recentGeneration &+= 1
        let generation = recentGeneration

        DispatchQueue.global(qos: .utility).async {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? Date()
            let item = RecentFile(url: url, date: date)

            DispatchQueue.main.async {
                guard generation == recentGeneration else { return }
                var updated = recentFiles.filter { $0.url != url }
                updated.append(item)
                updated.sort { $0.date > $1.date }
                withAnimation(.easeInOut(duration: 0.2)) {
                    recentFiles = Array(updated.prefix(3))
                }
            }
        }
    }

    private var statusMessage: LocalizedStringKey {
        let folder = outputFolder.lastPathComponent

        switch downloadStatus {
        case .success:
            if missedCount > 0 {
                return "Saved to “\(folder)” · \(missedCount) not found"
            }
            return lookupFailed
                ? "Saved to “\(folder)” · no song info found"
                : "Saved to “\(folder)”"
        case .duplicate: return "Already in “\(folder)”"
        case .notFound: return "No results found. Try another spelling or a music link."
        case .failed:
            return spotdlMissing
                ? "spotDL isn’t installed. The log has the install steps."
                : (lookupFailed
                    ? "No song info found. Try artist + title or a music link."
                    : "Something went wrong.")
        case .ready, .downloading: return ""
        }
    }

    @ViewBuilder
    private var statusLine: some View {
        switch downloadStatus {
        case .ready, .downloading:
            EmptyView()

        case .success, .duplicate, .notFound, .failed:
            HStack(spacing: 8) {
                Image(systemName: downloadStatus.icon)
                    .foregroundStyle(downloadStatus.tint)

                Text(statusMessage)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                switch downloadStatus {
                case .success, .duplicate:
                    statusAction("Show in Finder") {
                        NSWorkspace.shared.open(outputFolder)
                    }
                case .failed, .notFound:
                    if !spotdlMissing {
                        statusAction("Try again") { retryLastFailed() }
                    }
                    if downloadStatus == .notFound {
                        statusAction("Try backup") { backupDownload() }
                    }
                    statusAction("View log") { showDownloadLog() }
                default:
                    EmptyView()
                }
            }
            .font(.system(size: 12))
            .transition(.opacity)
        }
    }

    private func statusAction(_ title: String, action: @escaping () -> Void) -> some View {
        Button(LocalizedStringKey(title), action: action)
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Color.accentColor)
    }

    private func selectOutputFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Download Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = outputFolder

        if panel.runModal() == .OK, let url = panel.url {
            withAnimation(.easeInOut(duration: 0.2)) {
                customOutputPath = url.path
            }

            createOutputFolderIfNeeded()
            flushPendingLog()
            replaceLog(with: "Output folder changed to:\n\(url.path)\n\n" + downloadLog.fullText)
        }
    }

    private func createOutputFolderIfNeeded() {
        try? FileManager.default.createDirectory(
            at: outputFolder,
            withIntermediateDirectories: true
        )
    }

    // MARK: Now Playing state

    private var currentTrack: TrackInfo? {
        guard !tracks.isEmpty, downloadStatus != .ready else { return nil }
        return tracks[min(completedTracks, tracks.count - 1)]
    }

    private func tick() {
        guard isDownloading, completedTracks < tracks.count else { return }
        let cap = metadataLoaded ? 0.93 : 0.08
        downloadProgress.value += (cap - downloadProgress.value) * 0.035
    }

    private func handleOutput(_ text: String) {
        outputStats.append(text)
        pendingLog.text.append(contentsOf: text)
        pendingLog.characterCount += text.count
        if pendingLog.characterCount > DownloadLogModel.maximumCharacters * 2 {
            pendingLog.text = String(pendingLog.text.suffix(DownloadLogModel.maximumCharacters))
            pendingLog.characterCount = DownloadLogModel.maximumCharacters
        }
        if !pendingLog.flushScheduled {
            pendingLog.flushScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                flushPendingLog()
            }
        }

        updateCompletedTrackCount()
    }

    private func updateCompletedTrackCount() {
        let finished = min(outputStats.downloaded + outputStats.skipped, tracks.count)
        if finished > completedTracks {
            withAnimation(.easeInOut(duration: 0.3)) {
                completedTracks = finished
                downloadProgress.value = 0
            }
        }
    }

    // MARK: Download flow

    private func download() {
        let input = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        downloadQueue.append(DownloadQueueItem(input: input))
        query = ""
        startNextQueuedDownload()
    }

    private func startNextQueuedDownload() {
        guard !isDownloading, !queuePaused,
              activeQueueID == nil,
              let index = downloadQueue.firstIndex(where: { $0.status == .queued })
        else { return }

        let item = downloadQueue[index]
        activeQueueID = item.id
        activeQueueInput = item.input
        downloadQueue[index].status = .downloading
        downloadControl = DownloadJobControl()
        startDownload(input: item.input)
    }

    private func startDownload(input: String) {
        cancelHomeReset()
        let sourceOverride = nextSourceOverride
        let youtubeURL = BackupDownloadService.youtubeURL(from: input)
        let soundCloudURL = BackupDownloadService.soundCloudURL(from: input)
        activeDownloadSource = youtubeURL == nil && soundCloudURL == nil
            ? (nextSourceOverride ?? primaryDownloadSource)
            : .ytDlp
        nextSourceOverride = nil

        createOutputFolderIfNeeded()

        outputStats.reset()
        completedTracks = 0
        downloadProgress.value = 0
        metadataLoaded = false
        lookupFailed = false
        missedCount = 0

        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
            tracks = [TrackInfo.placeholder(for: input)]
            isDownloading = true
            downloadStatus = .downloading
        }

        replaceLog(
            with: "Starting download with \(activeDownloadSource.title)…\n" +
                "Input: \(input)\n" +
                "Destination: \(outputFolder.path)\n\n"
        )

        if youtubeURL != nil || soundCloudURL != nil || activeDownloadSource == .ytDlp {
            runBackupDownload(
                input: input,
                metadataQuery: input,
                fallbackToSpotDL: sourceOverride == nil && youtubeURL == nil && soundCloudURL == nil
            )
        } else {
            startSpotDL(input: input, fallbackToYtDlp: true)
        }
    }

    private func toggleQueuePause() {
        queuePaused.toggle()
        if queuePaused {
            downloadControl?.pause()
        } else {
            downloadControl?.resume()
            startNextQueuedDownload()
        }
    }

    private func cancelActiveDownload() {
        guard isDownloading else { return }
        downloadControl?.cancel()
    }

    private func cancelQueuedItem(_ item: DownloadQueueItem) {
        guard let index = downloadQueue.firstIndex(where: { $0.id == item.id }),
              downloadQueue[index].status == .queued
        else { return }
        downloadQueue[index].status = .cancelled
    }

    private func retryQueueItem(_ item: DownloadQueueItem) {
        guard let index = downloadQueue.firstIndex(where: { $0.id == item.id }),
              (downloadQueue[index].status == .failed ||
                downloadQueue[index].status == .cancelled)
        else { return }
        downloadQueue[index].status = .queued
        startNextQueuedDownload()
    }

    private func retryLastFailed() {
        guard let item = downloadQueue.last(where: { $0.status == .failed }) else {
            download()
            return
        }
        retryQueueItem(item)
    }

    private func finishActiveQueueItem(_ status: DownloadQueueStatus) {
        guard let queueID = activeQueueID,
              let index = downloadQueue.firstIndex(where: { $0.id == queueID })
        else { return }
        downloadQueue[index].status = status
        activeQueueID = nil
        activeQueueInput = ""
        downloadControl = nil
        isDownloading = false
        if status != .failed,
           !downloadQueue.contains(where: { $0.status == .queued || $0.status == .downloading }),
           !downloadQueue.contains(where: { $0.status == .failed }) {
            showQueue = false
        }
        startNextQueuedDownload()
    }

    private func finishCancelledDownload() {
        flushPendingLog()
        appendLog("\n\nDownload cancelled.")
        withAnimation(.easeInOut(duration: 0.2)) {
            tracks = []
            completedTracks = 0
            downloadProgress.value = 0
            downloadStatus = .ready
            isDownloading = false
        }
        finishActiveQueueItem(.cancelled)
    }

    private func startSpotDL(input: String, fallbackToYtDlp: Bool) {
        outputStats.reset()
        completedTracks = 0
        downloadProgress.value = 0
        metadataLoaded = false
        lookupFailed = false

        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
            tracks = [TrackInfo.placeholder(for: input)]
            isDownloading = true
            downloadStatus = .downloading
        }
        appendLog("\nStarting spotDL…\n")
        let control = downloadControl

        DispatchQueue.global(qos: .userInitiated).async {
            guard let executable = SpotDLService.findExecutable() else {
                DispatchQueue.main.async {
                    if control?.isCancelled == true {
                        finishCancelledDownload()
                        return
                    }

                    if fallbackToYtDlp {
                        appendLog("\nCould not find spotdl. Trying yt-dlp instead…\n")
                        runBackupDownload(
                            input: input,
                            metadataQuery: input,
                            fallbackToSpotDL: false
                        )
                        return
                    }

                    appendLog("""

                    Could not find spotdl.

                    Install it with:
                    python3 -m pip install spotdl

                    Make sure spotdl is available in your PATH.
                    """)

                    withAnimation(.easeInOut(duration: 0.2)) {
                        isDownloading = false
                        downloadStatus = .failed
                    }
                    finishActiveQueueItem(.failed)
                    scheduleHomeReset()
                }
                return
            }

            let metadata = SpotDLService.fetchMetadata(
                executable: executable,
                query: input,
                control: control
            )

            DispatchQueue.main.async {
                guard control?.isCancelled != true else {
                    if let fileURL = metadata.fileURL {
                        try? FileManager.default.removeItem(at: fileURL)
                    }
                    finishCancelledDownload()
                    return
                }

                if let diagnostic = metadata.diagnostic {
                    appendLog("\nMetadata lookup issue: \(diagnostic)\n")
                }
                if !metadata.tracks.isEmpty {
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
                        tracks = metadata.tracks
                    }
                    updateCompletedTrackCount()
                    appendLog("Found \(metadata.tracks.count) track(s).\n\n")
                } else {
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
                        lookupFailed = true
                        tracks = [TrackInfo.unknown(for: input)]
                    }
                    appendLog("No song info found for this search. Trying to download anyway…\n\n")
                }

                metadataLoaded = true

                runDownload(
                    executable: executable,
                    saveFile: metadata.fileURL,
                    input: input
                )
            }
        }
    }

    private func backupDownload() {
        guard !isDownloading else { return }
        if let index = downloadQueue.lastIndex(where: { $0.status == .failed }) {
            downloadQueue[index].status = .queued
            nextSourceOverride = .ytDlp
            startNextQueuedDownload()
        } else {
            let input = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !input.isEmpty else { return }
            downloadQueue.append(DownloadQueueItem(input: input))
            query = ""
            nextSourceOverride = .ytDlp
            startNextQueuedDownload()
        }
    }

    private func runBackupDownload(
        input: String,
        metadataQuery: String,
        fallbackToSpotDL: Bool
    ) {
        outputStats.reset()
        completedTracks = 0
        downloadProgress.value = 0
        metadataLoaded = false
        lookupFailed = false
        missedCount = 0
        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
            tracks = [TrackInfo.placeholder(for: input)]
            isDownloading = true
            downloadStatus = .downloading
        }
        appendLog("\nStarting yt-dlp…\n")
        let control = downloadControl

        Task {
            do {
                let metadata = try await BackupDownloadService.lookupMetadata(
                    query: metadataQuery,
                    control: control
                )
                guard control?.isCancelled != true else {
                    finishCancelledDownload()
                    return
                }
                withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
                    tracks = [metadata.trackInfo]
                    metadataLoaded = true
                }
                updateCompletedTrackCount()
                appendLog("Found complete track metadata and cover art.\n")

                let destinationFolder = outputFolder
                let searchQuery = "\(metadata.artist) - \(metadata.title)"
                let sourceURL = BackupDownloadService.youtubeURL(from: input)
                    ?? BackupDownloadService.soundCloudURL(from: input)
                let (savedURL, output) = try await Task.detached(priority: .userInitiated) {
                    try await BackupDownloadService.download(
                        metadata: metadata,
                        destinationFolder: destinationFolder,
                        searchQuery: searchQuery,
                        sourceURL: sourceURL,
                        control: control,
                        onOutput: { text in
                            DispatchQueue.main.async {
                                handleOutput(text)
                            }
                        }
                    )
                }.value

                guard control?.isCancelled != true else {
                    finishCancelledDownload()
                    return
                }
                appendLog(output)
                appendLog("\nBackup download saved to: \(savedURL.path)\n")
                addRecentFile(savedURL)
                downloadCount += 1
                if query == activeQueueInput { query = "" }
                withAnimation(.easeInOut(duration: 0.3)) {
                    completedTracks = tracks.count
                    downloadProgress.value = 0
                    isDownloading = false
                    downloadStatus = .success
                }
                finishActiveQueueItem(.completed)
                scheduleHomeReset()
            } catch {
                if control?.isCancelled == true {
                    finishCancelledDownload()
                    return
                }

                if let backupError = error as? BackupDownloadService.BackupError,
                   case .alreadyDownloaded(let existingURL) = backupError {
                    appendLog("\nAlready in Library: \(existingURL.path)\n")
                    withAnimation(.easeInOut(duration: 0.2)) {
                        completedTracks = tracks.count
                        downloadProgress.value = 0
                        isDownloading = false
                        downloadStatus = .duplicate
                    }
                    finishActiveQueueItem(.completed)
                    scheduleHomeReset()
                    return
                }

                appendLog("\nBackup download failed: \(error.localizedDescription)\n")
                let duplicateCheckFailed: Bool
                if let backupError = error as? BackupDownloadService.BackupError,
                   case .duplicateCheckFailed = backupError {
                    duplicateCheckFailed = true
                } else {
                    duplicateCheckFailed = false
                }
                if fallbackToSpotDL && !duplicateCheckFailed {
                    appendLog("Trying spotDL instead…\n")
                    startSpotDL(input: input, fallbackToYtDlp: false)
                    return
                }

                withAnimation(.easeInOut(duration: 0.2)) {
                    isDownloading = false
                    downloadStatus = .failed
                }
                finishActiveQueueItem(.failed)
                scheduleHomeReset()
            }
        }
    }

    private func cancelHomeReset() {
        homeResetTask?.cancel()
        homeResetTask = nil
    }

    private func scheduleHomeReset() {
        cancelHomeReset()
        homeResetTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                return
            }

            guard !isDownloading,
                  downloadStatus != .ready,
                  downloadStatus != .notFound
            else {
                homeResetTask = nil
                return
            }

            withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) {
                tracks = []
                completedTracks = 0
                downloadProgress.value = 0
                metadataLoaded = false
                lookupFailed = false
                missedCount = 0
                downloadStatus = .ready
            }
            homeResetTask = nil
        }
    }

    private func runDownload(executable: String, saveFile: URL?, input: String) {
        let control = downloadControl
        var environment: [String: String] = [:]
        if let ffmpeg = BackupDownloadService.findExecutable(named: "ffmpeg") {
            let ffmpegDirectory = URL(fileURLWithPath: ffmpeg)
                .deletingLastPathComponent()
                .path
            var pathEntries = (ProcessInfo.processInfo.environment["PATH"] ?? "")
                .split(separator: ":")
                .map(String.init)
            if !pathEntries.contains(ffmpegDirectory) {
                pathEntries.insert(ffmpegDirectory, at: 0)
            }
            environment["PATH"] = pathEntries.joined(separator: ":")
        }

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let result = try ExternalProcessRunner.run(
                    executable: executable,
                    arguments: saveFile.map {
                        ["download", "--only-verified-results", $0.path]
                    } ?? ["--only-verified-results", input],
                    control: control,
                    timeout: 6 * 60 * 60,
                    environmentOverrides: environment,
                    currentDirectoryURL: outputFolder
                ) { text in
                    DispatchQueue.main.async {
                        handleOutput(text)
                    }
                }
                DispatchQueue.main.async {
                    finishDownload(status: result.terminationStatus, saveFile: saveFile)
                }
            } catch {
                DispatchQueue.main.async {
                    if control?.isCancelled == true {
                        if let saveFile {
                            try? FileManager.default.removeItem(at: saveFile)
                        }
                        finishCancelledDownload()
                        return
                    }

                    appendLog("\nspotDL process failed: \(error.localizedDescription)\n")
                    finishDownload(status: 1, saveFile: saveFile)
                }
            }
        }
    }

    private func finishDownload(status: Int32, saveFile: URL?) {
        if let saveFile {
            try? FileManager.default.removeItem(at: saveFile)
        }

        if downloadControl?.isCancelled == true {
            finishCancelledDownload()
            return
        }

        flushPendingLog()
        let downloaded = outputStats.downloaded
        let skipped = outputStats.skipped
        let missed = max(outputStats.lookupErrors, outputStats.noResults)
        missedCount = missed

        let hasLookupError = outputStats.lookupErrors > 0 || outputStats.noResults > 0

        let detectedStatus: DownloadStatus

        if (status == 0 && missed > 0 && downloaded == 0 && skipped == 0) || (hasLookupError && downloaded == 0 && skipped == 0) {
            detectedStatus = .notFound
            appendLog("\n\nSong not found. Try another title, artist, or music URL.")
        } else if status == 0 {
            if outputStats.indicatesDuplicate {
                detectedStatus = .duplicate
                appendLog("\n\nAlready downloaded. The existing file was kept.")
            } else {
                detectedStatus = .success
                appendLog("\n\nFinished successfully.")
                downloadCount += max(downloaded, 1)
            }
        } else if hasLookupError || outputStats.indicatesNotFound {
            detectedStatus = .notFound
            appendLog("\n\nSong not found. Try another title, artist, or music URL.")
        } else if outputStats.indicatesExistingFile {
            detectedStatus = .duplicate
            appendLog("\n\nAlready downloaded. The existing file was kept.")
        } else {
            detectedStatus = .failed
            appendLog("\n\nspotDL exited with code \(status).")
        }

        var startedFallback = false
        withAnimation(.easeInOut(duration: 0.3)) {
            if activeDownloadSource == .spotDL,
               (detectedStatus == .notFound || detectedStatus == .failed) {
                startedFallback = true
                let input = activeQueueInput
                let metadataQuery: String
                if let track = tracks.first, track.artist != "No song info found" {
                    metadataQuery = "\(track.artist) \(track.title)"
                } else {
                    metadataQuery = input
                }
                appendLog("Trying yt-dlp as the backup source…\n")
                runBackupDownload(
                    input: input,
                    metadataQuery: metadataQuery,
                    fallbackToSpotDL: false
                )
                return
            }

            downloadStatus = detectedStatus
            isDownloading = false
            if detectedStatus == .success {
                loadRecent()
            }

            if detectedStatus == .success || detectedStatus == .duplicate {
                completedTracks = tracks.count
                downloadProgress.value = 0
            }

            if detectedStatus == .success, query == activeQueueInput {
                query = ""
            }
        }

        if !startedFallback, detectedStatus != .notFound {
            finishActiveQueueItem(
                detectedStatus == .success || detectedStatus == .duplicate
                    ? .completed
                    : .failed
            )
            scheduleHomeReset()
        } else if !startedFallback {
            finishActiveQueueItem(.failed)
        }
    }
}
