import Foundation

// MARK: - Auth DTOs

public struct AuthCredentialsRequest: Codable, Equatable, Sendable {
    public let username: String
    public let password: String

    public init(username: String, password: String) {
        self.username = username
        self.password = password
    }
}

public struct AuthTokenResponse: Codable, Equatable, Sendable {
    public let accessToken: String
    public let refreshToken: String
    public let expiresIn: Int64
    public let userId: String

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
        case userId = "user_id"
    }

    public init(accessToken: String, refreshToken: String, expiresIn: Int64, userId: String) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresIn = expiresIn
        self.userId = userId
    }
}

// MARK: - Media Sources DTOs (never carries NAS/SMB password)

public struct MediaSourcePayload: Codable, Equatable, Sendable {
    public let name: String
    public let `protocol`: String
    public let host: String
    public let port: Int?
    public let rootPath: String

    enum CodingKeys: String, CodingKey {
        case name
        case `protocol`
        case host
        case port
        case rootPath = "root_path"
    }

    public init(name: String, protocol proto: String, host: String, port: Int? = nil, rootPath: String) {
        self.name = name
        self.protocol = proto
        self.host = host
        self.port = port
        self.rootPath = rootPath
    }
}

public struct MediaSourceDTO: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let `protocol`: String
    public let host: String
    public let port: Int?
    public let rootPath: String
    public let createdAt: Int64

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case `protocol`
        case host
        case port
        case rootPath = "root_path"
        case createdAt = "created_at"
    }

    public init(
        id: String,
        name: String,
        protocol proto: String,
        host: String,
        port: Int? = nil,
        rootPath: String,
        createdAt: Int64
    ) {
        self.id = id
        self.name = name
        self.protocol = proto
        self.host = host
        self.port = port
        self.rootPath = rootPath
        self.createdAt = createdAt
    }
}

// MARK: - Source File Registration DTOs

public struct RegisterSourceFileRequest: Codable, Equatable, Sendable {
    public let relativePath: String

    enum CodingKeys: String, CodingKey {
        case relativePath = "relative_path"
    }

    public init(relativePath: String) {
        self.relativePath = relativePath
    }
}

public struct RegisteredSourceFileDTO: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let sourceId: String
    public let relativePath: String

    enum CodingKeys: String, CodingKey {
        case id
        case sourceId = "source_id"
        case relativePath = "relative_path"
    }

    public init(id: String, sourceId: String, relativePath: String) {
        self.id = id
        self.sourceId = sourceId
        self.relativePath = relativePath
    }
}

public struct HealthResponse: Codable, Equatable, Sendable {
    public let status: String

    public init(status: String) {
        self.status = status
    }
}

public struct RefreshTokenRequest: Codable, Equatable, Sendable {
    public let refreshToken: String

    enum CodingKeys: String, CodingKey {
        case refreshToken = "refresh_token"
    }

    public init(refreshToken: String) {
        self.refreshToken = refreshToken
    }
}

// MARK: - M2 Scan & Library DTOs

public struct ScanFilePayload: Codable, Equatable, Sendable {
    public let relativePath: String
    public let sizeBytes: UInt64?
    public let modifiedAt: Int64?
    public let nfoXML: String?
    public let posterPath: String?

    enum CodingKeys: String, CodingKey {
        case relativePath = "relative_path"
        case sizeBytes = "size_bytes"
        case modifiedAt = "modified_at"
        case nfoXML = "nfo_xml"
        case posterPath = "poster_path"
    }

    public init(
        relativePath: String,
        sizeBytes: UInt64? = nil,
        modifiedAt: Int64? = nil,
        nfoXML: String? = nil,
        posterPath: String? = nil
    ) {
        self.relativePath = relativePath
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
        self.nfoXML = nfoXML
        self.posterPath = posterPath
    }
}

public struct ScanSourceRequest: Codable, Equatable, Sendable {
    public let files: [ScanFilePayload]

    public init(files: [ScanFilePayload]) {
        self.files = files
    }
}

public struct ScanSourceResponse: Codable, Equatable, Sendable {
    public let added: Int
    public let updated: Int
    public let unchanged: Int
    public let skipped: Int
    public let warnings: Int

    public init(added: Int = 0, updated: Int = 0, unchanged: Int = 0, skipped: Int = 0, warnings: Int = 0) {
        self.added = added
        self.updated = updated
        self.unchanged = unchanged
        self.skipped = skipped
        self.warnings = warnings
    }
}

public struct LibraryCardDTO: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let sourceId: String
    public let fileId: String
    public let relativePath: String
    public let mediaType: String
    public let title: String
    public let updatedAt: Int64

    public let metadataSource: String?
    public let originalTitle: String?
    public let tmdbId: Int64?
    public let overview: String?
    public let releaseYear: Int?
    public let posterPath: String?
    public let posterURL: String?
    public let resolution: String?
    public let hdrType: String?
    public let videoCodec: String?
    public let audioCodec: String?
    public let seasonNumber: Int?
    public let episodeNumber: Int?
    public let episodeTitle: String?
    public let episodeOverview: String?
    public let progress: PlaybackProgressDTO?

    enum CodingKeys: String, CodingKey {
        case id
        case sourceId = "source_id"
        case fileId = "file_id"
        case relativePath = "relative_path"
        case mediaType = "media_type"
        case title
        case updatedAt = "updated_at"
        case metadataSource = "metadata_source"
        case originalTitle = "original_title"
        case tmdbId = "tmdb_id"
        case overview
        case releaseYear = "release_year"
        case posterPath = "poster_path"
        case posterURL = "poster_url"
        case resolution
        case hdrType = "hdr_type"
        case videoCodec = "video_codec"
        case audioCodec = "audio_codec"
        case seasonNumber = "season_number"
        case episodeNumber = "episode_number"
        case episodeTitle = "episode_title"
        case episodeOverview = "episode_overview"
        case progress
    }

    public init(
        id: String,
        sourceId: String,
        fileId: String,
        relativePath: String,
        mediaType: String,
        title: String,
        updatedAt: Int64,
        metadataSource: String? = nil,
        originalTitle: String? = nil,
        tmdbId: Int64? = nil,
        overview: String? = nil,
        releaseYear: Int? = nil,
        posterPath: String? = nil,
        posterURL: String? = nil,
        resolution: String? = nil,
        hdrType: String? = nil,
        videoCodec: String? = nil,
        audioCodec: String? = nil,
        seasonNumber: Int? = nil,
        episodeNumber: Int? = nil,
        episodeTitle: String? = nil,
        episodeOverview: String? = nil,
        progress: PlaybackProgressDTO? = nil
    ) {
        self.id = id
        self.sourceId = sourceId
        self.fileId = fileId
        self.relativePath = relativePath
        self.mediaType = mediaType
        self.title = title
        self.updatedAt = updatedAt
        self.metadataSource = metadataSource
        self.originalTitle = originalTitle
        self.tmdbId = tmdbId
        self.overview = overview
        self.releaseYear = releaseYear
        self.posterPath = posterPath
        self.posterURL = posterURL
        self.resolution = resolution
        self.hdrType = hdrType
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.seasonNumber = seasonNumber
        self.episodeNumber = episodeNumber
        self.episodeTitle = episodeTitle
        self.episodeOverview = episodeOverview
        self.progress = progress
    }
}

public struct LibraryHomeResponse: Codable, Equatable, Sendable {
    public let continueWatching: [LibraryCardDTO]
    public let recentlyAdded: [LibraryCardDTO]
    public let movies: [LibraryCardDTO]
    public let tvShows: [LibraryCardDTO]

    enum CodingKeys: String, CodingKey {
        case continueWatching = "continue_watching"
        case recentlyAdded = "recently_added"
        case movies
        case tvShows = "tv_shows"
    }

    public init(
        continueWatching: [LibraryCardDTO] = [],
        recentlyAdded: [LibraryCardDTO] = [],
        movies: [LibraryCardDTO] = [],
        tvShows: [LibraryCardDTO] = []
    ) {
        self.continueWatching = continueWatching
        self.recentlyAdded = recentlyAdded
        self.movies = movies
        self.tvShows = tvShows
    }
}

public struct LibraryItemDetailDTO: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let sourceId: String
    public let fileId: String
    public let relativePath: String
    public let mediaType: String
    public let title: String
    public let updatedAt: Int64

    public let metadataSource: String?
    public let originalTitle: String?
    public let tmdbId: Int64?
    public let overview: String?
    public let releaseYear: Int?
    public let posterPath: String?
    public let posterURL: String?
    public let resolution: String?
    public let hdrType: String?
    public let videoCodec: String?
    public let audioCodec: String?
    public let seasonNumber: Int?
    public let episodeNumber: Int?
    public let episodeTitle: String?
    public let episodeOverview: String?
    public let progress: PlaybackProgressDTO?
    public let files: [LibraryCardDTO]

    enum CodingKeys: String, CodingKey {
        case id
        case sourceId = "source_id"
        case fileId = "file_id"
        case relativePath = "relative_path"
        case mediaType = "media_type"
        case title
        case updatedAt = "updated_at"
        case metadataSource = "metadata_source"
        case originalTitle = "original_title"
        case tmdbId = "tmdb_id"
        case overview
        case releaseYear = "release_year"
        case posterPath = "poster_path"
        case posterURL = "poster_url"
        case resolution
        case hdrType = "hdr_type"
        case videoCodec = "video_codec"
        case audioCodec = "audio_codec"
        case seasonNumber = "season_number"
        case episodeNumber = "episode_number"
        case episodeTitle = "episode_title"
        case episodeOverview = "episode_overview"
        case progress
        case files
    }

    public init(
        id: String,
        sourceId: String,
        fileId: String,
        relativePath: String,
        mediaType: String,
        title: String,
        updatedAt: Int64,
        metadataSource: String? = nil,
        originalTitle: String? = nil,
        tmdbId: Int64? = nil,
        overview: String? = nil,
        releaseYear: Int? = nil,
        posterPath: String? = nil,
        posterURL: String? = nil,
        resolution: String? = nil,
        hdrType: String? = nil,
        videoCodec: String? = nil,
        audioCodec: String? = nil,
        seasonNumber: Int? = nil,
        episodeNumber: Int? = nil,
        episodeTitle: String? = nil,
        episodeOverview: String? = nil,
        progress: PlaybackProgressDTO? = nil,
        files: [LibraryCardDTO] = []
    ) {
        self.id = id
        self.sourceId = sourceId
        self.fileId = fileId
        self.relativePath = relativePath
        self.mediaType = mediaType
        self.title = title
        self.updatedAt = updatedAt
        self.metadataSource = metadataSource
        self.originalTitle = originalTitle
        self.tmdbId = tmdbId
        self.overview = overview
        self.releaseYear = releaseYear
        self.posterPath = posterPath
        self.posterURL = posterURL
        self.resolution = resolution
        self.hdrType = hdrType
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.seasonNumber = seasonNumber
        self.episodeNumber = episodeNumber
        self.episodeTitle = episodeTitle
        self.episodeOverview = episodeOverview
        self.progress = progress
        self.files = files
    }
}

public struct TMDBSearchResultDTO: Codable, Equatable, Sendable {
    public let title: String
    public let tmdbId: Int64
    public let mediaType: String
    public let releaseYear: Int?
    public let originalTitle: String?
    public let overview: String?
    public let posterURL: String?

    enum CodingKeys: String, CodingKey {
        case title
        case tmdbId = "tmdb_id"
        case mediaType = "media_type"
        case releaseYear = "release_year"
        case originalTitle = "original_title"
        case overview
        case posterURL = "poster_url"
    }

    public init(
        title: String,
        tmdbId: Int64,
        mediaType: String,
        releaseYear: Int? = nil,
        originalTitle: String? = nil,
        overview: String? = nil,
        posterURL: String? = nil
    ) {
        self.title = title
        self.tmdbId = tmdbId
        self.mediaType = mediaType
        self.releaseYear = releaseYear
        self.originalTitle = originalTitle
        self.overview = overview
        self.posterURL = posterURL
    }
}

public struct TMDBSearchResponse: Codable, Equatable, Sendable {
    public let cached: Bool
    public let stale: Bool
    public let results: [TMDBSearchResultDTO]

    public init(cached: Bool, stale: Bool, results: [TMDBSearchResultDTO]) {
        self.cached = cached
        self.stale = stale
        self.results = results
    }
}

// MARK: - Playback Progress DTOs

public struct UpdatePlaybackProgressRequest: Codable, Equatable, Sendable {
    public let positionSec: Double
    public let durationSec: Double
    public let isWatched: Bool
    public let selectedAudioTrack: Int?
    public let selectedSubTrack: Int?
    public let baseRevision: Int64
    public let eventId: String

    enum CodingKeys: String, CodingKey {
        case positionSec = "position_sec"
        case durationSec = "duration_sec"
        case isWatched = "is_watched"
        case selectedAudioTrack = "selected_audio_track"
        case selectedSubTrack = "selected_sub_track"
        case baseRevision = "base_revision"
        case eventId = "event_id"
    }

    public init(
        positionSec: Double,
        durationSec: Double,
        isWatched: Bool,
        selectedAudioTrack: Int? = nil,
        selectedSubTrack: Int? = nil,
        baseRevision: Int64 = 0,
        eventId: String = UUID().uuidString.lowercased()
    ) {
        self.positionSec = positionSec
        self.durationSec = durationSec
        self.isWatched = isWatched
        self.selectedAudioTrack = selectedAudioTrack
        self.selectedSubTrack = selectedSubTrack
        self.baseRevision = baseRevision
        self.eventId = eventId
    }
}

public struct PlaybackProgressDTO: Codable, Equatable, Sendable {
    public let itemId: String
    public let positionSec: Double
    public let durationSec: Double
    public let isWatched: Bool
    public let selectedAudioTrack: Int?
    public let selectedSubTrack: Int?
    public let revision: Int64
    public let updatedAt: Int64

    enum CodingKeys: String, CodingKey {
        case itemId = "item_id"
        case positionSec = "position_sec"
        case durationSec = "duration_sec"
        case isWatched = "is_watched"
        case selectedAudioTrack = "selected_audio_track"
        case selectedSubTrack = "selected_sub_track"
        case revision
        case updatedAt = "updated_at"
    }

    public init(
        itemId: String,
        positionSec: Double,
        durationSec: Double,
        isWatched: Bool,
        selectedAudioTrack: Int? = nil,
        selectedSubTrack: Int? = nil,
        revision: Int64,
        updatedAt: Int64
    ) {
        self.itemId = itemId
        self.positionSec = positionSec
        self.durationSec = durationSec
        self.isWatched = isWatched
        self.selectedAudioTrack = selectedAudioTrack
        self.selectedSubTrack = selectedSubTrack
        self.revision = revision
        self.updatedAt = updatedAt
    }
}
