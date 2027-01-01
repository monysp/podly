import SwiftUI
import AppKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers

// MARK: - Library View

struct LibraryRow: View {
    let file: MusicFile
    let lyricsNotFound: Bool
    let isBusy: Bool
    let isCurrentTrack: Bool
    let isPlaying: Bool
    let onPlay: () -> Void
    let onEdit: () -> Void

    @State private var artwork: NSImage?

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onPlay) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.07))

                    if let artwork {
                        Image(nsImage: artwork)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: "music.note")
                            .foregroundStyle(.secondary)
                    }

                    Image(systemName: isCurrentTrack && isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 25, height: 25)
                        .background(.black.opacity(0.5), in: Circle())
                }
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(isCurrentTrack && isPlaying ? "Pause" : "Play")

            VStack(alignment: .leading, spacing: 2) {
                Text(file.displayTitle)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)

                Text(file.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            HStack(spacing: 10) {
                badge("photo", isOn: file.hasCover, on: "Has cover art", off: "No cover art")
                badge(
                    "text.quote",
                    isOn: file.hasLyrics,
                    on: "Has lyrics",
                    off: "No lyrics",
                    failed: lyricsNotFound
                )
            }

            VStack(alignment: .trailing, spacing: 2) {
                Text(file.formattedFileSize)
                    .font(.system(size: 11, weight: .medium))

                Text(file.formatLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
            }
            .frame(width: 100, alignment: .trailing)

            Button(action: onEdit) {
                Group {
                    if isBusy {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "pencil")
                            .font(.system(size: 12, weight: .medium))
                    }
                }
                .frame(width: 32, height: 32)
                .background(
                    Color.primary.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Edit tags")
            .accessibilityLabel("Edit tags")
            .disabled(!file.editable || isBusy)
        }
        .padding(.vertical, 4)
        .opacity(file.editable ? 1 : 0.6)
        .contentShape(Rectangle())
        .task(id: file.coverPath) {
            artwork = nil
            guard file.hasCover else { return }
            let path = file.coverPath
            let cgImage = await CoverTool.thumbnailCGImageAsync(
                at: URL(fileURLWithPath: path),
                maxPixelSize: 72
            )
            guard !Task.isCancelled, let cgImage else { return }
            artwork = CoverTool.image(from: cgImage)
        }
        .onTapGesture(count: 2) {
            if file.editable && !isBusy { onEdit() }
        }
    }

    private func badge(
        _ symbol: String,
        isOn: Bool,
        on: String,
        off: String,
        failed: Bool = false
    ) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 12))
            .foregroundStyle(
                isOn ? Color.accentColor : (failed ? Color.red : Color.primary.opacity(0.18))
            )
            .help(isOn ? on : (failed ? "Lyrics not found" : off))
    }
}

struct LibraryView: View {
    private static let filteringQueue = DispatchQueue(
        label: "Podly.LibraryFiltering",
        qos: .userInitiated
    )

    @Environment(\.podlyTheme) private var theme
    @EnvironmentObject private var model: LibraryModel
    @EnvironmentObject private var player: AudioPlayerModel

    @AppStorage("customOutputFolderPath")
    private var customOutputPath: String =
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/songs").path

    @State private var search = ""
    @State private var filteredFiles: [MusicFile] = []
    @State private var totalStorageUsed = ""
    @State private var isFiltering = false
    @State private var filterGeneration = 0
    @State private var pendingFilterWork: DispatchWorkItem?
    @State private var summaryGeneration = 0
    @State private var editing: MusicFile?
    @State private var pendingTrash: MusicFile?
    @AppStorage("librarySortOrder")
    private var sortOrderRawValue = LibrarySortOrder.dateAdded.rawValue

    private var folder: URL {
        URL(fileURLWithPath: customOutputPath)
    }

    private var sortOrder: LibrarySortOrder {
        LibrarySortOrder(rawValue: sortOrderRawValue) ?? .dateAdded
    }

    private func updateFilteredFiles(
        from files: [MusicFile]? = nil,
        debounce: Bool = false
    ) {
        filterGeneration &+= 1
        let generation = filterGeneration
        let files = files ?? model.files
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        let order = sortOrder
        isFiltering = true
        pendingFilterWork?.cancel()

        let work = DispatchWorkItem {
            guard generation == filterGeneration else { return }
            Self.filteringQueue.async {
                let result = Self.filteredAndSorted(files, query: query, order: order)
                DispatchQueue.main.async {
                    guard generation == filterGeneration else { return }
                    filteredFiles = result
                    isFiltering = false
                }
            }
        }
        pendingFilterWork = work
        if debounce {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private static func filteredAndSorted(
        _ files: [MusicFile],
        query: String,
        order: LibrarySortOrder
    ) -> [MusicFile] {
        let matches = files.filter { file in
            query.isEmpty ||
                [file.title, file.artist, file.album, file.fileName]
                    .joined(separator: " ")
                    .lowercased()
                    .contains(query)
        }

        switch order {
        case .title:
            return matches.sorted {
                let result = $0.displayTitle.localizedStandardCompare($1.displayTitle)
                if result == .orderedSame {
                    return $0.artist.localizedStandardCompare($1.artist) == .orderedAscending
                }
                return result == .orderedAscending
            }
        case .dateAdded:
            return matches.sorted {
                if $0.addedDate == $1.addedDate {
                    return $0.displayTitle.localizedStandardCompare($1.displayTitle) == .orderedAscending
                }
                return $0.addedDate > $1.addedDate
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()

            if model.toolsMissing {
                toolsBanner
            }

            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.canvas)
        .overlay(alignment: .bottom) { toastView }
        .onAppear {
            model.reload(folder: folder)
            updateLibrarySummaries()
        }
        .onDisappear {
            filterGeneration &+= 1
            pendingFilterWork?.cancel()
            pendingFilterWork = nil
            summaryGeneration &+= 1
        }
        .onChangeCompat(of: customOutputPath) { _ in model.reload(folder: folder) }
        .onChangeCompat(of: model.files) { _ in updateLibrarySummaries() }
        .onChangeCompat(of: search) { _ in updateFilteredFiles(debounce: true) }
        .onChangeCompat(of: sortOrderRawValue) { _ in updateFilteredFiles() }
        .sheet(item: $editing) { file in
            TrackEditorView(file: file, model: model)
        }
        .confirmationDialog(
            "Move to Trash?",
            isPresented: Binding(
                get: { pendingTrash != nil },
                set: { if !$0 { pendingTrash = nil } }
            ),
            presenting: pendingTrash
        ) { file in
            Button("Move “\(file.displayTitle)” to Trash", role: .destructive) {
                model.trash(file)
            }
        } message: { _ in
            Text("You can restore it from the Trash.")
        }
    }

    // MARK: Pieces

    private func updateLibrarySummaries() {
        let files = model.files
        updateFilteredFiles(from: files)

        summaryGeneration &+= 1
        let generation = summaryGeneration
        DispatchQueue.global(qos: .utility).async {
            let bytes = files.reduce(Int64(0)) { $0 + $1.fileSizeBytes }
            let storageUsed = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            DispatchQueue.main.async {
                guard generation == summaryGeneration else { return }
                totalStorageUsed = storageUsed
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Text("Library")
                .font(.system(size: 20, weight: .semibold))

            if !model.files.isEmpty {
                Text("\(model.files.count)")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)

                Text("\(totalStorageUsed) used")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if let status = model.batchStatus {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)

                    Text(status)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)

                        Button {
                            model.stopBatch()
                        } label: {
                            Label("Stop", systemImage: "xmark")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(.red)
                }
            } else {
                HStack(spacing: 4) {
                    Menu {
                        Button("Add missing lyrics") { model.startBatch(.lyrics) }
                        Button("Add missing covers") { model.startBatch(.covers) }
                    } label: {
                        Label("Complete", systemImage: "wand.and.stars")
                    }
                    .menuStyle(.borderlessButton)
                    .controlSize(.small)
                    .help("Fill in missing lyrics or covers for the whole library")
                    .disabled(model.toolsMissing || model.files.isEmpty || model.isLoading)
                    .padding(.horizontal, 9)
                    .frame(height: 30)

                    Menu {
                        ForEach(LibrarySortOrder.allCases) { option in
                            Button {
                                sortOrderRawValue = option.rawValue
                            } label: {
                                if sortOrder == option {
                                    Label(option.title, systemImage: "checkmark")
                                } else {
                                    Text(LocalizedStringKey(option.title))
                                }
                            }
                        }
                    } label: {
                        Label("Sort", systemImage: sortOrder.icon)
                    }
                    .menuStyle(.borderlessButton)
                    .controlSize(.small)
                    .help(LocalizedStringKey("Sort songs by \(sortOrder.title.lowercased())"))
                    .disabled(model.files.isEmpty || model.isLoading)
                    .padding(.horizontal, 9)
                    .frame(height: 30)

                    Button {
                        model.reload(folder: folder, force: true)
                    } label: {
                        if model.isLoading {
                            ProgressView()
                                .controlSize(.small)
                                .frame(width: 30, height: 30)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12, weight: .medium))
                                .frame(width: 30, height: 30)
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Refresh")
                    .help("Refresh")
                    .disabled(model.isLoading || model.isBatching)
                }
                .padding(4)
                .background(Color.primary.opacity(0.035), in: Capsule())
                .overlay {
                    Capsule().strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
                }
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)

                TextField("Search", text: $search)
                    .textFieldStyle(.plain)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                Color.primary.opacity(0.06),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .frame(width: 170)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var toolsBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)

            VStack(alignment: .leading, spacing: 2) {
                Text("Editing tags needs Python with the mutagen package.")
                    .font(.system(size: 12, weight: .medium))

                Text(TagService.installCommand)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(TagService.installCommand, forType: .string)
            }
            .controlSize(.small)

            Button("Recheck") {
                model.reload(folder: folder, force: true)
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(Color.orange.opacity(0.1))
    }

    @ViewBuilder
    private var content: some View {
        if model.isLoading && model.files.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.files.isEmpty {
            emptyState
        } else if isFiltering && filteredFiles.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredFiles.isEmpty {
            Text(emptyFilterMessage)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(filteredFiles) { file in
                LibraryRow(
                    file: file,
                    lyricsNotFound: model.lyricsNotFoundPaths.contains(file.url.path),
                    isBusy: model.busy.contains(file.url),
                    isCurrentTrack: player.currentTrack?.url == file.url,
                    isPlaying: player.isPlaying,
                    onPlay: { player.play(file, from: filteredFiles) }
                ) {
                    editing = file
                }
                .contextMenu { rowMenu(file) }
            }
            .listStyle(.inset)
        }
    }

    private var emptyFilterMessage: LocalizedStringKey {
        "No songs match “\(search)”."
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "music.note.list")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)

            Text("No songs yet")
                .font(.system(size: 15, weight: .medium))

            Text("Songs you download appear here, ready to tag.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            Text(folder.path)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .truncationMode(.head)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func rowMenu(_ file: MusicFile) -> some View {
        Button("Edit Tags…") { editing = file }
            .disabled(!file.editable || model.busy.contains(file.url))

        Button("Re-tag with spotDL") { model.retag(file) }
            .disabled(!file.editable || model.busy.contains(file.url))

        Button("Rename from Tags") { model.rename(file) }
            .disabled(file.title.isEmpty || model.busy.contains(file.url))

        Divider()

        Button("Show in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([file.url])
        }

        Button("Move to Trash…", role: .destructive) {
            pendingTrash = file
        }
        .disabled(model.busy.contains(file.url))
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast = model.toast {
            Label(
                toast.text,
                systemImage: toast.isError
                    ? "exclamationmark.triangle.fill"
                    : "checkmark.circle.fill"
            )
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: Capsule())
            .overlay {
                Capsule().strokeBorder(.primary.opacity(0.08), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
            .padding(.bottom, 18)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
