import SwiftUI
import AppKit
import AVFoundation
import Darwin
import Foundation
import UniformTypeIdentifiers

// MARK: - Recent Files

struct RecentFile: Identifiable, Equatable {
    let url: URL
    let date: Date

    var id: URL { url }
    var name: String { url.deletingPathExtension().lastPathComponent }
}

enum DownloadQueueStatus: String, Codable {
    case queued
    case downloading
    case failed
    case completed
    case cancelled

    var title: String {
        switch self {
        case .queued: return "Queued"
        case .downloading: return "Downloading"
        case .failed: return "Failed"
        case .completed: return "Completed"
        case .cancelled: return "Cancelled"
        }
    }
}

enum LibrarySortOrder: String, CaseIterable, Identifiable {
    case title
    case dateAdded

    var id: String { rawValue }

    var title: String {
        switch self {
        case .title: return "Title"
        case .dateAdded: return "Date Added"
        }
    }

    var icon: String {
        switch self {
        case .title: return "textformat"
        case .dateAdded: return "calendar"
        }
    }
}

struct DownloadQueueItem: Identifiable, Codable, Equatable {
    let id: UUID
    let input: String
    var status: DownloadQueueStatus

    init(input: String, status: DownloadQueueStatus = .queued) {
        id = UUID()
        self.input = input
        self.status = status
    }
}

struct DownloadQueueSummary {
    let queuedCount: Int
    let activeCount: Int
    let completedCount: Int
    let failedCount: Int
    let hasFinishedItems: Bool
    private let queuedPositions: [UUID: Int]
    private let queuedQueueIndexes: [Int]

    init(_ queue: [DownloadQueueItem]) {
        var queuedQueueIndexes: [Int] = []
        var queuedPositions: [UUID: Int] = [:]
        var activeCount = 0
        var completedCount = 0
        var failedCount = 0
        var hasFinishedItems = false

        for (index, item) in queue.enumerated() {
            switch item.status {
            case .queued:
                activeCount += 1
                queuedPositions[item.id] = queuedQueueIndexes.count
                queuedQueueIndexes.append(index)
            case .downloading:
                activeCount += 1
            case .completed:
                completedCount += 1
                hasFinishedItems = true
            case .failed:
                failedCount += 1
                hasFinishedItems = true
            case .cancelled:
                hasFinishedItems = true
            }
        }

        self.queuedQueueIndexes = queuedQueueIndexes
        self.queuedPositions = queuedPositions
        self.queuedCount = queuedQueueIndexes.count
        self.activeCount = activeCount
        self.completedCount = completedCount
        self.failedCount = failedCount
        self.hasFinishedItems = hasFinishedItems
    }

    func queuedPosition(for id: UUID) -> Int? {
        queuedPositions[id]
    }

    func queueIndex(atQueuedPosition position: Int) -> Int? {
        guard queuedQueueIndexes.indices.contains(position) else { return nil }
        return queuedQueueIndexes[position]
    }
}

final class DownloadJobControl: @unchecked Sendable {
    private let lock = NSLock()
    private var processGroupID: pid_t?
    private var paused = false
    private var cancelled = false
    private var cancellationHandlers: [UUID: () -> Void] = [:]

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    var isPaused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return paused
    }

    func attach(processGroupID: pid_t) {
        lock.lock()
        self.processGroupID = processGroupID
        if cancelled {
            _ = kill(-processGroupID, SIGTERM)
        } else if paused {
            _ = kill(-processGroupID, SIGSTOP)
        }
        lock.unlock()
    }

    func detach(processGroupID: pid_t) {
        lock.lock()
        if self.processGroupID == processGroupID {
            self.processGroupID = nil
        }
        lock.unlock()
    }

    func addCancellationHandler(_ handler: @escaping () -> Void) -> UUID? {
        let id = UUID()
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            handler()
            return nil
        }
        cancellationHandlers[id] = handler
        lock.unlock()
        return id
    }

    func removeCancellationHandler(_ id: UUID) {
        lock.lock()
        cancellationHandlers.removeValue(forKey: id)
        lock.unlock()
    }

    func pause() {
        lock.lock()
        if !paused && !cancelled {
            paused = true
            if let processGroupID { _ = kill(-processGroupID, SIGSTOP) }
        }
        lock.unlock()
    }

    func resume() {
        lock.lock()
        if paused {
            paused = false
            if let processGroupID { _ = kill(-processGroupID, SIGCONT) }
        }
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        if paused {
            if let processGroupID { _ = kill(-processGroupID, SIGCONT) }
            paused = false
        }
        if let processGroupID { _ = kill(-processGroupID, SIGTERM) }
        let handlers = Array(cancellationHandlers.values)
        cancellationHandlers.removeAll()
        lock.unlock()
        handlers.forEach { $0() }
    }
}

