import SwiftUI
import AppKit
import Foundation

struct StatisticsView: View {
    @Environment(\.podlyTheme) private var theme
    @StateObject private var model = LibraryModel()

    @AppStorage("customOutputFolderPath")
    private var customOutputPath: String =
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/songs").path

    private var folder: URL {
        URL(fileURLWithPath: customOutputPath)
    }

    private var totalBytes: Int64 {
        model.files.reduce(Int64(0)) { $0 + $1.fileSizeBytes }
    }

    private var totalDuration: Int {
        model.files.reduce(0) { $0 + $1.duration }
    }

    private var uniqueArtists: Int {
        Set(model.files.map(normalizedArtist).filter { !$0.isEmpty }).count
    }

    private var uniqueAlbums: Int {
        Set(model.files.map(normalizedAlbum).filter { !$0.isEmpty }).count
    }

    private var uniqueGenres: Int {
        Set(model.files.map(normalizedGenre).filter { !$0.isEmpty }).count
    }

    private var topArtists: [StatisticsItem] {
        ranked(model.files.compactMap { file -> String? in
            let value = file.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        })
    }

    private var topAlbums: [StatisticsItem] {
        ranked(model.files.compactMap { file -> String? in
            let value = file.album.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        })
    }

    private var topGenres: [StatisticsItem] {
        ranked(model.files.compactMap { file -> String? in
            let value = file.genre.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        })
    }

    private var formatCounts: [StatisticsItem] {
        ranked(model.files.map { $0.url.pathExtension.uppercased() }
            .filter { !$0.isEmpty })
    }

    private var addedThisMonth: Int {
        let calendar = Calendar.current
        return model.files.filter {
            calendar.isDate($0.addedDate, equalTo: Date(), toGranularity: .month)
        }.count
    }

    private var averageDuration: Int {
        let durations = model.files.map(\.duration).filter { $0 > 0 }
        guard !durations.isEmpty else { return 0 }
        return durations.reduce(0, +) / durations.count
    }

    private var averageFileSize: Int64 {
        guard !model.files.isEmpty else { return 0 }
        return totalBytes / Int64(model.files.count)
    }

    private var tracksWithLyrics: Int {
        model.files.filter(\.hasLyrics).count
    }

    private var tracksMissingArtist: Int {
        model.files.filter { $0.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
    }

    private var tracksMissingAlbum: Int {
        model.files.filter { $0.album.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
    }

    private var yearRange: String {
        let years = model.files.compactMap { Int($0.year.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard let minimum = years.min(), let maximum = years.max() else { return "—" }
        return minimum == maximum ? "\(minimum)" : "\(minimum)–\(maximum)"
    }

    private var topYears: [StatisticsItem] {
        ranked(model.files.compactMap { file -> String? in
            let value = file.year.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        })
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
                            model.reload(folder: folder)
                        } label: {
                            Label("Refresh", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                    }
                }

                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
                    metricCard("Tracks", "\(model.files.count)", "music.note")
                    metricCard("Artists", "\(uniqueArtists)", "person.2")
                    metricCard("Albums", "\(uniqueAlbums)", "square.stack")
                    metricCard("Genres", "\(uniqueGenres)", "circle.grid.3x3")
                    metricCard("Storage", formattedBytes(totalBytes), "externaldrive")
                    metricCard("Duration", formattedDuration(totalDuration), "clock")
                    metricCard("With Cover", "\(model.files.filter(\.hasCover).count)", "photo")
                    metricCard("Added This Month", "\(addedThisMonth)", "calendar")
                    metricCard("Average Track", formattedDuration(averageDuration), "timer")
                    metricCard("Average File", formattedBytes(averageFileSize), "doc")
                    metricCard("With Lyrics", "\(tracksWithLyrics)", "text.quote")
                    metricCard("Missing Artist", "\(tracksMissingArtist)", "person.badge.minus")
                    metricCard("Missing Album", "\(tracksMissingAlbum)", "rectangle.badge.minus")
                    metricCard("Year Range", yearRange, "calendar.badge.clock")
                }

                HStack(alignment: .top, spacing: 12) {
                    rankedCard("Top Artists", topArtists)
                    rankedCard("Top Albums", topAlbums)
                    rankedCard("Top Genres", topGenres)
                }

                HStack(alignment: .top, spacing: 12) {
                    rankedCard("File Formats", formatCounts)
                    rankedCard("Release Years", topYears)
                }

            }
            .padding(20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.canvas)
        .onAppear {
            model.reload(folder: folder)
        }
        .onChangeCompat(of: customOutputPath) { _ in
            model.reload(folder: folder)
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
            Text(title)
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
            Text(title)
                .font(.system(size: 13, weight: .semibold))

            if items.isEmpty {
                Text("No data")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else {
                let maximum = Double(items.map(\.count).max() ?? 1)
                ForEach(items.prefix(5)) { item in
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

    private func ranked(_ values: [String]) -> [StatisticsItem] {
        var counts: [String: Int] = [:]
        for value in values {
            let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            counts[name, default: 0] += 1
        }
        return counts.map { StatisticsItem(name: $0.key, count: $0.value) }
            .sorted {
                if $0.count == $1.count {
                    return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
                return $0.count > $1.count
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

    private func normalizedArtist(_ file: MusicFile) -> String {
        file.artist.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalizedAlbum(_ file: MusicFile) -> String {
        file.album.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalizedGenre(_ file: MusicFile) -> String {
        file.genre.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct StatisticsItem: Identifiable {
    let name: String
    let count: Int
    var id: String { name }
}
