import Foundation

public struct PendingProgressEvent: Codable, Equatable, Identifiable, Sendable {
    public var id: String { eventId }
    public let itemId: String
    public let eventId: String
    public let positionSec: Double
    public let durationSec: Double
    public let isWatched: Bool
    public let selectedAudioTrack: Int?
    public let selectedSubTrack: Int?
    public let baseRevision: Int64
    public let recordedAt: Int64

    public init(
        itemId: String,
        eventId: String = UUID().uuidString.lowercased(),
        positionSec: Double,
        durationSec: Double,
        isWatched: Bool,
        selectedAudioTrack: Int? = nil,
        selectedSubTrack: Int? = nil,
        baseRevision: Int64 = 0,
        recordedAt: Int64 = Int64(Date().timeIntervalSince1970)
    ) {
        self.itemId = itemId
        self.eventId = eventId
        self.positionSec = positionSec
        self.durationSec = durationSec
        self.isWatched = isWatched
        self.selectedAudioTrack = selectedAudioTrack
        self.selectedSubTrack = selectedSubTrack
        self.baseRevision = baseRevision
        self.recordedAt = recordedAt
    }

    public func toRequest() -> UpdatePlaybackProgressRequest {
        UpdatePlaybackProgressRequest(
            positionSec: positionSec,
            durationSec: durationSec,
            isWatched: isWatched,
            selectedAudioTrack: selectedAudioTrack,
            selectedSubTrack: selectedSubTrack,
            baseRevision: baseRevision,
            eventId: eventId
        )
    }
}

public struct ProgressConflictRecord: Codable, Equatable, Sendable {
    public let localEvent: PendingProgressEvent
    public let serverProgress: PlaybackProgressDTO?
    public let conflictMessage: String

    public init(localEvent: PendingProgressEvent, serverProgress: PlaybackProgressDTO?, conflictMessage: String) {
        self.localEvent = localEvent
        self.serverProgress = serverProgress
        self.conflictMessage = conflictMessage
    }
}

public struct ProgressSyncSummary: Equatable, Sendable {
    public let syncedCount: Int
    public let conflictCount: Int
    public let deferredCount: Int
    public let encounteredUnauthorized: Bool

    public init(
        syncedCount: Int,
        conflictCount: Int,
        deferredCount: Int,
        encounteredUnauthorized: Bool = false
    ) {
        self.syncedCount = syncedCount
        self.conflictCount = conflictCount
        self.deferredCount = deferredCount
        self.encounteredUnauthorized = encounteredUnauthorized
    }
}

/// 离线播放进度队列：
/// - 断网时持久化本地事件，不阻塞播放
/// - 联网后按 event_id 幂等重放；遇 409 冲突时保留本地记录，防止旧队列覆盖服务端新进度
public actor OfflineProgressQueue {
    private let storageURL: URL?
    private var pendingEvents: [PendingProgressEvent] = []
    private var knownRevisions: [String: Int64] = [:]
    private var conflicts: [ProgressConflictRecord] = []
    private var isFlushing = false

    private struct PersistedState: Codable {
        var pendingEvents: [PendingProgressEvent]
        var knownRevisions: [String: Int64]
        var conflicts: [ProgressConflictRecord]
    }

    public init(storageURL: URL? = nil) {
        self.storageURL = storageURL
        if let storageURL, let data = try? Data(contentsOf: storageURL),
           let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) {
            self.pendingEvents = decoded.pendingEvents
            self.knownRevisions = decoded.knownRevisions
            self.conflicts = decoded.conflicts
        }
    }

    public func enqueue(_ event: PendingProgressEvent) {
        // 相同 event_id 幂等去重
        guard !pendingEvents.contains(where: { $0.eventId == event.eventId }) else { return }
        pendingEvents.append(event)
        persist()
    }

    public func recordKnownRevision(itemId: String, revision: Int64) {
        knownRevisions[itemId] = max(knownRevisions[itemId] ?? 0, revision)
        persist()
    }

    public func knownRevision(for itemId: String) -> Int64 {
        knownRevisions[itemId] ?? 0
    }

    public func allPendingEvents() -> [PendingProgressEvent] {
        pendingEvents
    }

    public func allConflicts() -> [ProgressConflictRecord] {
        conflicts
    }

    public func clearConflict(eventId: String) {
        conflicts.removeAll { $0.localEvent.eventId == eventId }
        persist()
    }

    /// 按快照逐条同步并仅移除已处理（成功或归档冲突）的事件 ID：
    /// 1. 使用 `isFlushing` 防止并发重入导致重复派发；
    /// 2. `await` 期间新入队的事件保留在 `pendingEvents` 中，不会被覆盖丢失。
    public func flush(using client: any OrbirayAPIClientProtocol) async -> ProgressSyncSummary {
        guard !isFlushing else {
            return ProgressSyncSummary(syncedCount: 0, conflictCount: 0, deferredCount: pendingEvents.count)
        }
        isFlushing = true
        defer {
            isFlushing = false
        }

        let snapshot = pendingEvents
        var synced = 0
        var conflictCount = 0
        var encounteredUnauthorized = false
        var resolvedIds = Set<String>()

        for event in snapshot {
            do {
                let updated = try await client.putProgress(itemId: event.itemId, request: event.toRequest())
                knownRevisions[event.itemId] = updated.revision
                resolvedIds.insert(event.eventId)
                synced += 1
            } catch APIClientError.unauthorized {
                // 不吞掉 401：立即中断当前批次，保留未处理事件，通知上层刷新 access_token 后重试
                encounteredUnauthorized = true
                break
            } catch APIClientError.conflict(let serverProgress, let message) {
                conflictCount += 1
                resolvedIds.insert(event.eventId)
                if let serverProgress {
                    knownRevisions[event.itemId] = serverProgress.revision
                }
                if !conflicts.contains(where: { $0.localEvent.eventId == event.eventId }) {
                    conflicts.append(
                        ProgressConflictRecord(
                            localEvent: event,
                            serverProgress: serverProgress,
                            conflictMessage: message
                        )
                    )
                }
            } catch {
                // 网络错误或临时故障：保留在 pendingEvents 中等待下次补传
            }
        }

        if !resolvedIds.isEmpty {
            pendingEvents.removeAll { resolvedIds.contains($0.eventId) }
        }
        persist()
        return ProgressSyncSummary(
            syncedCount: synced,
            conflictCount: conflictCount,
            deferredCount: pendingEvents.count,
            encounteredUnauthorized: encounteredUnauthorized
        )
    }

    private func persist() {
        guard let storageURL else { return }
        let state = PersistedState(
            pendingEvents: pendingEvents,
            knownRevisions: knownRevisions,
            conflicts: conflicts
        )
        if let data = try? JSONEncoder().encode(state) {
            try? FileManager.default.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: storageURL, options: .atomic)
        }
    }
}
