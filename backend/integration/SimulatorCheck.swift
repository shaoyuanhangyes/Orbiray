import Foundation
import NetworkClient

@main
struct SimulatorCheck {
    struct Fixture: Decodable {
        let username: String
        let password: String
        let base: URL
        let file: String
    }

    static func main() async throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let fixture = try JSONDecoder().decode(Fixture.self, from: data)
        let client = OrbirayAPIClient(baseURL: fixture.base)
        let session = try await client.login(username: fixture.username, password: fixture.password)
        #if os(iOS)
        let expected = 90.0
        #elseif os(tvOS)
        let expected = 120.0
        #else
        #error("Run this check with an iOS or tvOS simulator.")
        #endif
        let home = try await client.getLibraryHome()
        precondition(home.continueWatching.first?.fileId == fixture.file)
        let progress = try await client.getProgress(itemId: fixture.file)
        precondition(progress.positionSec == expected)
        let next = try await client.putProgress(itemId: fixture.file, request: .init(
            positionSec: expected + 30, durationSec: progress.durationSec, isWatched: false,
            baseRevision: progress.revision
        ))
        precondition(next.revision == progress.revision + 1 && next.positionSec == expected + 30)
        try await client.logout(refreshToken: session.refreshToken)
    }
}
