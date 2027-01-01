import SwiftUI
import AppKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers

// MARK: - Output Card

struct OutputCard: View {
    let outputFolder: URL
    let isDownloading: Bool
    let onChange: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "folder")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Download location")
                        .font(.system(size: 13, weight: .medium))

                    Text(outputFolder.path)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }

                Spacer()

                Button("Change") {
                    onChange()
                }
                .buttonStyle(.borderless)
                .disabled(isDownloading)
            }
        }
        .padding(14)
        .background(
            .thinMaterial,
            in: RoundedRectangle(cornerRadius: 13)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 13)
                .strokeBorder(
                    .primary.opacity(0.07),
                    lineWidth: 1
                )
        }
    }
}

// MARK: - Log View

@MainActor
final class DownloadLogModel: ObservableObject {
    static let maximumCharacters = 120_000

    @Published private(set) var text = "Ready"
    private var latestText = "Ready"
    private var latestTextCharacterCount = 5
    private var publishWorkItem: DispatchWorkItem?

    var fullText: String { latestText }

    func append(_ value: String) {
        latestText.append(contentsOf: value)
        latestTextCharacterCount += value.count
        if latestTextCharacterCount > Self.maximumCharacters * 2 {
            latestText = String(latestText.suffix(Self.maximumCharacters))
            latestTextCharacterCount = Self.maximumCharacters
        }

        guard publishWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.publishWorkItem = nil
            self.text = self.latestText
        }
        publishWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func replace(with value: String) {
        publishWorkItem?.cancel()
        publishWorkItem = nil
        latestTextCharacterCount = value.count
        if latestTextCharacterCount > Self.maximumCharacters {
            latestText = String(value.suffix(Self.maximumCharacters))
            latestTextCharacterCount = Self.maximumCharacters
        } else {
            latestText = value
        }
        text = latestText
    }

    func flush() {
        publishWorkItem?.cancel()
        publishWorkItem = nil
        if text != latestText { text = latestText }
    }
}

struct LogView: View {
    @ObservedObject var log: DownloadLogModel
    @Environment(\.dismiss) private var dismiss

    private var logLines: [String] {
        log.text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.components(separatedBy: "\r").last ?? "" }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Download Log")
                    .font(.system(size: 18, weight: .semibold))

                Spacer()

                Button {
                    log.flush()
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(log.text, forType: .string)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .buttonStyle(.borderless)

                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.escape)
            }
            .padding(18)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(logLines.enumerated()), id: \.offset) { item in
                        Text(item.element)
                            .font(.system(size: 11, design: .monospaced))
                            .fontWeight(logWeight(for: item.element))
                            .foregroundStyle(logColor(for: item.element))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(
                Color.primary.opacity(0.035),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .padding(14)
        }
        .frame(width: 720, height: 480)
    }

    private func logColor(for line: String) -> Color {
        let text = line.lowercased()
        if ["error", "failed", "could not", "not found", "exited with code"]
            .contains(where: { text.contains($0) }) {
            return .red
        }
        if ["finished successfully", "download saved", "saved to:"]
            .contains(where: { text.contains($0) }) {
            return .green
        }
        if ["warning", "trying", "already downloaded"]
            .contains(where: { text.contains($0) }) {
            return .orange
        }
        return .primary
    }

    private func logWeight(for line: String) -> Font.Weight {
        let text = line.lowercased()
        if ["error", "failed", "could not", "finished successfully", "download saved"]
            .contains(where: { text.contains($0) }) {
            return .semibold
        }
        return .regular
    }
}

