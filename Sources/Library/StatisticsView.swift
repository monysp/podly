import SwiftUI
import AppKit
import Foundation

struct StatisticsView: View {
    @Environment(\.podlyTheme) private var theme
    @EnvironmentObject private var model: LibraryModel
    @State private var summary = StatisticsSummary(files: [])
    @State private var summaryGeneration = 0

    @AppStorage("customOutputFolderPath")
    private var customOutputPath: String =
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/songs").path

    private var folder: URL {
        URL(fileURLWithPath: customOutputPath)
    }

    private func updateSummary() {
        summaryGeneration &+= 1
        let generation = summaryGeneration
        let files = model.files
        DispatchQueue.global(qos: .userInitiated).async {
            let result = StatisticsSummary(files: files)
            DispatchQueue.main.async {
                guard generation == summaryGeneration else { return }
                summary = result
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Statistics")
                            .font(.system(size: 20, weight: .semibold))
                        Text(folder.path)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    if model.isLoading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Button {
                            model.reload(folder: folder, force: true)
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                    }
                }

                statisticsSection(
                    "Collection",
                    subtitle: "A quick overview of your music library",
                    symbol: "music.note.list"
                ) {
                    LazyVGrid(columns: adaptiveColumns(minimumWidth: 140), spacing: 12) {
                        metricCard("Tracks", "\(summary.trackCount)", "music.note")
                        metricCard("Artists", "\(summary.artistCount)", "person.2")
                        metricCard("Albums", "\(summary.albumCount)", "square.stack")
                        metricCard("Genres", "\(summary.genreCount)", "circle.grid.3x3")
                    }
                }

                statisticsSection(
                    "Storage & Duration",
                    subtitle: "Space used and average track details",
                    symbol: "externaldrive"
                ) {
                    LazyVGrid(columns: adaptiveColumns(minimumWidth: 140), spacing: 12) {
                        metricCard("Storage", formattedBytes(summary.totalBytes), "externaldrive")
                        metricCard("Duration", formattedDuration(summary.totalDuration), "clock")
                        metricCard("Average Track", formattedDuration(summary.averageDuration), "timer")
                        metricCard("Average File", formattedBytes(summary.averageFileSize), "doc")
                    }
                }

                statisticsSection(
                    "Metadata",
                    subtitle: "Artwork, lyrics and tag completeness",
                    symbol: "tag"
                ) {
                    LazyVGrid(columns: adaptiveColumns(minimumWidth: 140), spacing: 12) {
                        metricCard("With Cover", "\(summary.tracksWithCover)", "photo")
                        metricCard("With Lyrics", "\(summary.tracksWithLyrics)", "text.quote")
                        metricCard("Missing Artist", "\(summary.tracksMissingArtist)", "person.badge.minus")
                        metricCard("Missing Album", "\(summary.tracksMissingAlbum)", "rectangle.badge.minus")
                    }
                }

                statisticsSection(
                    "Activity & Timeline",
                    subtitle: "Recent additions, file types and release years",
                    symbol: "calendar"
                ) {
                    LazyVGrid(columns: adaptiveColumns(minimumWidth: 180), spacing: 12) {
                        metricCard("Added This Month", "\(summary.addedThisMonth)", "calendar")
                        metricCard("Year Range", summary.yearRange, "calendar.badge.clock")
                    }

                    LazyVGrid(columns: adaptiveColumns(minimumWidth: 220), spacing: 12) {
                        rankedCard("File Formats", summary.fileFormats)
                        rankedCard("Release Years", summary.releaseYears)
                    }
                }

                statisticsSection(
                    "Most Common",
                    subtitle: "Artists, albums and genres with the most tracks",
                    symbol: "chart.bar"
                ) {
                    LazyVGrid(columns: adaptiveColumns(minimumWidth: 220), spacing: 12) {
                        rankedCard("Top Artists", summary.topArtists)
                        rankedCard("Top Albums", summary.topAlbums)
                        rankedCard("Top Genres", summary.topGenres)
                    }
                }

            }
            .padding(20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.canvas)
        .onAppear {
            model.reload(folder: folder)
            updateSummary()
        }
        .onDisappear { summaryGeneration &+= 1 }
        .onChangeCompat(of: customOutputPath) { _ in
            model.reload(folder: folder)
        }
        .onChangeCompat(of: model.files) { _ in updateSummary() }
    }

    private func adaptiveColumns(minimumWidth: CGFloat) -> [GridItem] {
        [GridItem(.adaptive(minimum: minimumWidth), spacing: 12)]
    }

    private func statisticsSection<Content: View>(
        _ title: String,
        subtitle: String,
        symbol: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 30, height: 30)
                    .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))

                VStack(alignment: .leading, spacing: 2) {
                    Text(LocalizedStringKey(title))
                        .font(.system(size: 14, weight: .semibold))
                    Text(LocalizedStringKey(subtitle))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            content()
        }
    }

    private func metricCard(_ title: String, _ value: String, _ symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: symbol)
                    .foregroundStyle(Color.accentColor)
                Spacer()
            }
            Text(value)
                .font(.system(size: 21, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(LocalizedStringKey(title))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(13)
        .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        }
    }

    private func rankedCard(_ title: String, _ items: [StatisticsItem]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(LocalizedStringKey(title))
                .font(.system(size: 13, weight: .semibold))

            if items.isEmpty {
                Text("No data")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else {
                let maximum = Double(items.map(\.count).max() ?? 1)
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(item.name)
                                .font(.system(size: 11))
                                .lineLimit(1)
                            Spacer()
                            Text("\(item.count)")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        GeometryReader { geometry in
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(Color.primary.opacity(0.06))
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(Color.accentColor.opacity(0.55))
                                    .frame(width: geometry.size.width * Double(item.count) / maximum)
                            }
                        }
                        .frame(height: 4)
                    }
                }
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        }
    }

    private func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func formattedDuration(_ seconds: Int) -> String {
        guard seconds > 0 else { return "0m" }
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m"
    }
}

private struct StatisticsItem: Identifiable {
    let name: String
    let count: Int
    var id: String { name }
}

private struct StatisticsSummary {
    private static let topItemLimit = 5

    let trackCount: Int
    let artistCount: Int
    let albumCount: Int
    let genreCount: Int
    let totalBytes: Int64
    let totalDuration: Int
    let tracksWithCover: Int
    let addedThisMonth: Int
    let averageDuration: Int
    let averageFileSize: Int64
    let tracksWithLyrics: Int
    let tracksMissingArtist: Int
    let tracksMissingAlbum: Int
    let yearRange: String
    let topArtists: [StatisticsItem]
    let topAlbums: [StatisticsItem]
    let topGenres: [StatisticsItem]
    let fileFormats: [StatisticsItem]
    let releaseYears: [StatisticsItem]

    init(files: [MusicFile]) {
        var artistCounts: [String: Int] = [:]
        var albumCounts: [String: Int] = [:]
        var genreCounts: [String: Int] = [:]
        var formatCounts: [String: Int] = [:]
        var yearCounts: [String: Int] = [:]
        var totalBytes: Int64 = 0
        var totalDuration = 0
        var durationForAverage = 0
        var durationCount = 0
        var tracksWithCover = 0
        var addedThisMonth = 0
        var tracksWithLyrics = 0
        var tracksMissingArtist = 0
        var tracksMissingAlbum = 0
        var minimumYear: Int?
        var maximumYear: Int?
        let calendar = Calendar.current
        let now = Date()

        for file in files {
            totalBytes += file.fileSizeBytes
            totalDuration += file.duration
            if file.duration > 0 {
                durationForAverage += file.duration
                durationCount += 1
            }
            if file.hasCover { tracksWithCover += 1 }
            if file.hasLyrics { tracksWithLyrics += 1 }
            if calendar.isDate(file.addedDate, equalTo: now, toGranularity: .month) {
                addedThisMonth += 1
            }

            let artist = file.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            let album = file.album.trimmingCharacters(in: .whitespacesAndNewlines)
            let genre = file.genre.trimmingCharacters(in: .whitespacesAndNewlines)
            if artist.isEmpty {
                tracksMissingArtist += 1
            } else {
                artistCounts[artist, default: 0] += 1
            }
            if album.isEmpty {
                tracksMissingAlbum += 1
            } else {
                albumCounts[album, default: 0] += 1
            }
            if !genre.isEmpty { genreCounts[genre, default: 0] += 1 }

            let format = file.url.pathExtension.uppercased()
            if !format.isEmpty { formatCounts[format, default: 0] += 1 }

            let year = file.year.trimmingCharacters(in: .whitespacesAndNewlines)
            if !year.isEmpty {
                yearCounts[year, default: 0] += 1
                if let numericYear = Int(year) {
                    minimumYear = min(minimumYear ?? numericYear, numericYear)
                    maximumYear = max(maximumYear ?? numericYear, numericYear)
                }
            }
        }

        trackCount = files.count
        artistCount = artistCounts.count
        albumCount = albumCounts.count
        genreCount = genreCounts.count
        self.totalBytes = totalBytes
        self.totalDuration = totalDuration
        self.tracksWithCover = tracksWithCover
        self.addedThisMonth = addedThisMonth
        averageDuration = durationCount == 0 ? 0 : durationForAverage / durationCount
        averageFileSize = files.isEmpty ? 0 : totalBytes / Int64(files.count)
        self.tracksWithLyrics = tracksWithLyrics
        self.tracksMissingArtist = tracksMissingArtist
        self.tracksMissingAlbum = tracksMissingAlbum
        if let minimumYear, let maximumYear {
            yearRange = minimumYear == maximumYear ? "\(minimumYear)" : "\(minimumYear)–\(maximumYear)"
        } else {
            yearRange = "—"
        }
        topArtists = Self.ranked(artistCounts)
        topAlbums = Self.ranked(albumCounts)
        topGenres = Self.ranked(genreCounts)
        fileFormats = Self.ranked(formatCounts)
        releaseYears = Self.ranked(yearCounts)
    }

    private static func ranked(_ counts: [String: Int]) -> [StatisticsItem] {
        var topItems: [StatisticsItem] = []
        topItems.reserveCapacity(min(topItemLimit, counts.count))

        for (name, count) in counts {
            let item = StatisticsItem(name: name, count: count)
            let insertionIndex = topItems.firstIndex { current in
                if current.count == item.count {
                    return item.name.localizedStandardCompare(current.name) == .orderedAscending
                }
                return item.count > current.count
            }
                ?? topItems.endIndex

            guard insertionIndex < topItemLimit else { continue }
            topItems.insert(item, at: insertionIndex)
            if topItems.count > topItemLimit { topItems.removeLast() }
        }

        return topItems
    }
}
