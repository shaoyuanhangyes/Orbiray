import Foundation
import CorePlayer
import AVFoundation
import NetworkClient
import VFSKit

private actor Inbox {
    private var messages: [SyncEventMessage] = []

    func append(_ event: SyncEventMessage) {
        messages.append(event)
    }

    func expect(_ expected: SyncEventMessage) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while messages.isEmpty {
            guard clock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let event = messages.removeFirst()
        precondition(event == expected, "Unexpected WebSocket event or cursor")
    }
}

@main
struct ClientCheck {
    static func main() async throws {
        let base = URL(string: CommandLine.arguments[1])!
        let first = OrbirayAPIClient(baseURL: base)
        let second = OrbirayAPIClient(baseURL: base)
        let password = UUID().uuidString
        let username = UUID().uuidString
        _ = try await first.register(username: username, password: password)
        let login = try await second.login(username: username, password: password)
        let socket = SyncWebSocketClient(baseURL: base)
        let inbox = Inbox()
        let receive: @Sendable (SyncEventMessage) async -> Void = { event in
            await inbox.append(event)
        }
        try await socket.connect(accessToken: login.accessToken, onEvent: receive)
        try await inbox.expect(.init(type: .ready, cursor: 0))

        // Foreign writes must not appear on the active socket or advance its cursor.
        let other = OrbirayAPIClient(baseURL: base)
        _ = try await other.register(username: UUID().uuidString, password: UUID().uuidString)
        let otherSource = try await other.createSource(.init(name: "Other", protocol: "local", host: "", rootPath: "/"))
        _ = try await other.scanSource(id: otherSource.id, files: [.init(relativePath: "Other.mp4")])
        try await other.deleteSource(id: otherSource.id)
        let source = try await first.createSource(.init(name: "NAS", protocol: "smb", host: "nas.local", rootPath: "/Movies"))
        let episode = "剧集/三体.S01E02.mp4"
        let file = try await first.registerSourceFile(sourceId: source.id, relativePath: episode)
        // Use synthetic local directory entries. No NAS credentials, video bytes or real paths.
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("剧集"), withIntermediateDirectories: true)
        let fixtures = [
            "剧集/三体.S01E01.mkv": "first",
            episode: "second",
            "剧集/poster.jpg": "poster",
            "Example.2021.mp4": "movie",
            "Example.2021.nfo": "<movie><title>本地影片</title><year>2022</year></movie>"
        ]
        for (path, body) in fixtures {
            try Data(body.utf8).write(to: root.appendingPathComponent(path))
        }
        if CommandLine.arguments.count > 2 {
            let movie = URL(fileURLWithPath: CommandLine.arguments[2])
            try Data(contentsOf: movie).write(to: root.appendingPathComponent(episode))
        }
        let scanned = try await VFSScanner().scan(fileSystem: LocalVFS(rootURL: root))
        let files = scanned.map {
            ScanFilePayload(relativePath: $0.relativePath, sizeBytes: $0.sizeBytes,
                            modifiedAt: $0.modifiedAt, nfoXML: $0.nfoXML, posterPath: $0.posterPath)
        }
        let added = try await first.scanSourceBatched(id: source.id, files: files,
                                                       maxItemsPerBatch: 2, maxBytesPerBatch: 4096)
        precondition(added.added == 3 && added.warnings == 0)
        for cursor in 1...2 {
            try await inbox.expect(.init(type: .libraryChanged, cursor: Int64(cursor), sourceId: source.id))
        }
        let again = try await first.scanSource(id: source.id, files: files)
        precondition(again.unchanged == 3 && again.added == 0)
        let write = UpdatePlaybackProgressRequest(positionSec: 900, durationSec: 2700, isWatched: false, selectedAudioTrack: 2)
        let saved = try await first.putProgress(itemId: file.id, request: write)
        let progressNotice = SyncEventMessage(type: .progressChanged, cursor: 3, itemId: file.id, revision: 1)
        try await inbox.expect(progressNotice)
        let replayed = try await first.putProgress(itemId: file.id, request: write)
        precondition(replayed == saved)
        await socket.disconnect()
        let resumedSocket = SyncWebSocketClient(baseURL: base)
        try await resumedSocket.connect(accessToken: login.accessToken, since: 2, onEvent: receive)
        try await inbox.expect(progressNotice)
        try await inbox.expect(.init(type: .ready, cursor: 3))
        let sources = try await second.listSources()
        precondition(sources == [source])
        let home = try await second.getLibraryHome()
        precondition(home.movies.first?.title == "本地影片" && home.movies.first?.releaseYear == 2022)
        precondition(home.tvShows.count == 1 && home.recentlyAdded.count == 2)
        guard let card = home.continueWatching.first else { fatalError("Missing resume card") }
        precondition(card.fileId == file.id && card.progress == saved && card.episodeNumber == 2)
        precondition(card.posterPath == "剧集/poster.jpg")
        let detail = try await second.getLibraryItem(id: card.id)
        precondition(detail.files.map { $0.episodeNumber } == [1, 2])
        precondition(detail.files.last?.fileId == file.id)
        print("VFSKit → NetworkClient → Axum OK: batched scan, NFO, poster, dedup, episode details")
        let resumed = try await second.getProgress(itemId: file.id)
        precondition(saved == resumed && resumed.positionSec == 900 && resumed.selectedAudioTrack == 2)
        if CommandLine.arguments.count > 2 {
            let player = AVBackend()
            let url = root.appendingPathComponent(card.relativePath)
            try await player.load(url: url, startPosition: resumed.positionSec)
            let actual = player.avPlayer.currentTime().seconds
            precondition(abs(actual - resumed.positionSec) < 0.1)
            player.play()
            for _ in 0..<50 {
                if player.avPlayer.currentTime().seconds > actual + 0.1 { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            player.pause()
            precondition(player.avPlayer.currentTime().seconds > actual + 0.1)
            player.stop()
            print("macOS AVPlayer OK: resumed synthetic media at \(actual)s and advanced")
        }
        let queue = OfflineProgressQueue()
        await queue.enqueue(.init(itemId: file.id, positionSec: 450, durationSec: 2700, isWatched: false))
        let result = await queue.flush(using: second)
        let conflicts = await queue.allConflicts()
        precondition(result.conflictCount == 1 && conflicts.first?.serverProgress == saved)
        let afterConflict = try await first.getProgress(itemId: file.id)
        precondition(afterConflict == saved)
        try await first.deleteSource(id: source.id)
        try await inbox.expect(.init(type: .sourceDeleted, cursor: 4, sourceId: source.id))
        await resumedSocket.disconnect()
        let resetSocket = SyncWebSocketClient(baseURL: base)
        try await resetSocket.connect(accessToken: login.accessToken, since: 999, onEvent: receive)
        try await inbox.expect(.init(type: .reset, cursor: 4))
        try await inbox.expect(.init(type: .ready, cursor: 4))
        await resetSocket.disconnect()
        print("Swift WebSocket ↔ Axum OK: live updates, replay, dedup, deletion and cursor reset")
        let remaining = try await second.listSources()
        precondition(remaining.isEmpty)
        print("NetworkClient ↔ Axum OK: two sessions, 900s resume, track 2, offline conflict, delete")
    }
}
