import Foundation
import VFSKit
import XCTest
@testable import SharedUI

private final class TMDBStubProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let h = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        do {
            let (resp, data) = try h(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}

final class SharedUITests: XCTestCase {
    func testMissingMovieDoesNotPickSimilarlyNamedSeries() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); TMDBStubProtocol.handler = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TMDBStubProtocol.self]
        TMDBStubProtocol.handler = { request in
            let url = request.url!
            XCTAssertFalse(url.path.contains("/series/"))
            let body = url.path.contains("/catalog/movie/") ? #"{"metas":[]}"# : #"{"metas":[{"id":"tt123","name":"Interstellar Ella"}]}"#
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let service = TMDBMetadataCacheService(cacheDirectory: root, urlSession: URLSession(configuration: config))
        let result = await service.resolveMetadata(for: "Interstellar.2014.mkv", apiKey: nil)
        XCTAssertNil(result)
    }

    func testUnmatchedFilesAndFullRescanAcrossSources() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = TMDBMetadataCacheService(cacheDirectory: root)
        let video = VFSEntry(name: "Orbit.2025.mkv", relativePath: "Orbit.2025.mkv", isDirectory: false, size: 100)
        let kinds: [VFSProtocolKind] = [.local, .smb, .webdav, .http, .emby, .jellyfin, .plex]
        let sources = kinds.map { NetworkMediaSourceConfig(name: "Fixture", protocolKind: $0, host: "media.invalid") }
        for source in sources {
            try await cache.rememberGallery(source: source, files: [video, video], replaceAll: true)
        }
        let initial = await cache.gallery(sources: sources)
        XCTAssertEqual(initial.count, sources.count)
        XCTAssertTrue(initial.allSatisfy { $0.poster == nil && $0.seasons[-1]?.count == 1 })
        try await cache.rememberGallery(source: sources[0], files: [], replaceAll: true)
        let next = await cache.gallery(sources: sources)
        XCTAssertEqual(next.count, sources.count - 1)
    }

    func testBitmapPairIsOneSubtitleAndSMIMatches() {
        func file(_ name: String) -> VFSEntry {
            VFSEntry(name: name, relativePath: name, isDirectory: false, size: 1)
        }
        func chosen(_ names: [String]) -> [String] {
            VideoFilenameMetadataParser.findSubtitleEntries(for: file("Example.mkv"), in: names.map(file)).map(\.name)
        }
        XCTAssertEqual(chosen(["Example.sub","Example.idx"]), ["Example.idx"])
        XCTAssertEqual(chosen(["Example.idx"]), [])
        let variants = ["Example.en.srt", "Example.zh.ass", "Other.en.srt"]
        XCTAssertEqual(chosen(variants), ["Example.zh.ass"])
        XCTAssertEqual(VideoFilenameMetadataParser.subtitleChoices(for: file("Example.mkv"), in: variants.map(file)).map(\.name),
                       ["Example.zh.ass", "Example.en.srt"])
        XCTAssertEqual(chosen(["Example.smi"]), ["Example.smi"])
        XCTAssertEqual(chosen(["Example.sub"]), ["Example.sub"])
    }

    func testMediaSpecBadgesFormatting() {
        let badges = MediaSpecBadges(
            resolution: "4k",
            hdrType: "dolby_vision",
            videoCodec: "hevc",
            audioCodec: "atmos"
        )
        XCTAssertEqual(badges.badgeLabels, ["4K", "Dolby Vision", "HEVC", "Dolby Atmos"])
    }

    func testTMDBQueryCleaningAndPersistentUserDataDiskCache() async throws {
        let q = TMDBMetadataCacheService.extractSearchQuery(
            from: "Avengers.Endgame.2019.2160p.IMAX.WEB-DL.DV.HDR10+.HEVC.Atmos.mkv"
        )
        XCTAssertEqual(q.title, "Avengers Endgame")
        XCTAssertEqual(q.year, "2019")
        XCTAssertFalse(q.isTV)

        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-tmdb-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [TMDBStubProtocol.self]
        let session = URLSession(configuration: cfg)
        defer { TMDBStubProtocol.handler = nil }

        let fakeBackdrop = Data("BACKDROP_JPG".utf8)
        let fakePoster = Data("POSTER_JPG".utf8)

        TMDBStubProtocol.handler = { req in
            let url = req.url!
            if url.path.contains("/search/movie") {
                let json = #"{"results":[{"id":299534}]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            if url.path.contains("/movie/299534") {
                let json = """
                {
                  "title": "复仇者联盟4：终局之战",
                  "overview": "灭霸的行动导致宇宙半数生命消逝。",
                  "release_date": "2019-04-24",
                  "runtime": 181,
                  "vote_average": 8.24,
                  "genres": [{"name": "冒险"}, {"name": "科幻"}],
                  "backdrop_path": "/bd.jpg",
                  "poster_path": "/ps.jpg",
                  "credits": {
                    "cast": [{"name": "小罗伯特·唐尼", "character": "Tony Stark / Iron Man"}],
                    "crew": [{"name": "安东尼·罗素", "job": "Director"}]
                  },
                  "release_dates": {
                    "results": [{"iso_3166_1": "US", "release_dates": [{"certification": "PG-13"}]}]
                  }
                }
                """
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
            }
            if url.path.hasSuffix("/bd.jpg") {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, fakeBackdrop)
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, fakePoster)
        }

        let service = TMDBMetadataCacheService(cacheDirectory: cacheDir, urlSession: session)
        let fetched = await service.resolveMetadata(
            for: "Avengers.Endgame.2019.2160p.DV.HEVC.mkv",
            apiKey: "test-tmdb-v3-key"
        )
        XCTAssertEqual(fetched?.displayTitle, "复仇者联盟4：终局之战")
        XCTAssertEqual(fetched?.year, "2019")
        XCTAssertEqual(fetched?.runtimeText, "3小时1分钟")
        XCTAssertEqual(fetched?.contentRating, "PG-13")
        XCTAssertEqual(fetched?.rating, "8.2")
        XCTAssertEqual(fetched?.cast.count, 2)
        XCTAssertEqual(fetched?.backdropData, fakeBackdrop)
        XCTAssertEqual(fetched?.posterData, fakePoster)

        // Second cold instance with NO network and NO API key must load instantly from persistent user-data disk cache
        TMDBStubProtocol.handler = nil
        let coldService = TMDBMetadataCacheService(cacheDirectory: cacheDir, urlSession: session)
        let fromDisk = await coldService.resolveMetadata(
            for: "Avengers.Endgame.2019.2160p.DV.HEVC.mkv",
            apiKey: nil
        )
        XCTAssertEqual(fromDisk?.displayTitle, "复仇者联盟4：终局之战")
        XCTAssertEqual(fromDisk?.backdropData, fakeBackdrop)
        XCTAssertEqual(fromDisk?.posterData, fakePoster)

        let stats = await coldService.cacheStats()
        XCTAssertEqual(stats.itemCount, 1)
        XCTAssertGreaterThan(stats.totalBytes, 0)
    }

    func testConanTVRemasteredSubfolderUsesSeriesDirectoryTitle() {
        let entry = VFSEntry(
            name: "1071 工藤优作的推理秀（上集）.mkv",
            relativePath: "Anime/名侦探柯南/柯南TV 修复版/1071 工藤优作的推理秀（上集）.mkv",
            isDirectory: false,
            size: 100,
            modifiedAt: nil
        )
        let se = VideoFilenameMetadataParser.extractSeasonEpisode(from: entry)
        XCTAssertEqual(se?.season, 1)
        XCTAssertEqual(se?.episode, 1071)
        XCTAssertEqual(
            VideoFilenameMetadataParser.metadataFilename(for: entry),
            "名侦探柯南.S01E1071.mkv"
        )

        let entry619 = VFSEntry(
            name: "619集 福尔摩斯默示录 code break.mkv",
            relativePath: "Anime/名侦探柯南/柯南TV 修复版/619集 福尔摩斯默示录 code break.mkv",
            isDirectory: false,
            size: 100,
            modifiedAt: nil
        )
        XCTAssertEqual(VideoFilenameMetadataParser.extractSeasonEpisode(from: entry619)?.episode, 619)
        XCTAssertEqual(
            VideoFilenameMetadataParser.metadataFilename(for: entry619),
            "名侦探柯南.S01E619.mkv"
        )

        let coldWar1994 = VFSEntry(
            name: "1994.Cold.War.mkv",
            relativePath: "Movies/Cold War 1994/1994.Cold.War.mkv",
            isDirectory: false,
            size: 100,
            modifiedAt: nil
        )
        XCTAssertNil(VideoFilenameMetadataParser.extractSeasonEpisode(from: coldWar1994))
    }

    func testSeasonEpisodeParsingAndAirDateFormatting() {
        let se1 = VideoFilenameMetadataParser.extractSeasonEpisode(
            from: "Agatha.All.Along.S01E03.Through.Many.Miles.Of.Tricks.And.Trials.2160p.DSNP.WEB-DL.mkv"
        )
        XCTAssertEqual(se1?.season, 1)
        XCTAssertEqual(se1?.episode, 3)

        let fallbackTitle = VideoFilenameMetadataParser.extractEpisodeTitleFallback(
            from: "Agatha.All.Along.S01E01.Seekest.Thou.The.Road.2160p.10bit.DSNP.WEB-DL.mkv"
        )
        XCTAssertEqual(fallbackTitle, "Seekest Thou The Road")

        let seCN = VideoFilenameMetadataParser.extractSeasonEpisode(from: "七王国的骑士 第1季 第2集 硬邦邦的咸牛肉.mkv")
        XCTAssertEqual(seCN?.season, 1)
        XCTAssertEqual(seCN?.episode, 2)

        XCTAssertEqual(VideoFilenameMetadataParser.formatAirDate("2026-01-18T00:00:00.000Z"), "2026年1月18日")
        XCTAssertEqual(VideoFilenameMetadataParser.formatAirDate("2024-09-18"), "2024年9月18日")
    }

    func testMatchScorePrefersExactTitleAndSequelNumber() {
        // 查询第一部《银河护卫队》（即便目录未写年份）不应误匹配 Vol. 3
        let firstScore = TMDBMetadataCacheService.matchScore(
            queryTitle: "Guardians of the Galaxy",
            queryYear: nil,
            candidateTitle: "Guardians of the Galaxy",
            candidateYear: "2014"
        )
        let vol3Score = TMDBMetadataCacheService.matchScore(
            queryTitle: "Guardians of the Galaxy",
            queryYear: nil,
            candidateTitle: "Guardians of the Galaxy Vol. 3",
            candidateYear: "2023"
        )
        XCTAssertGreaterThan(firstScore, vol3Score)

        // 查询 Vol 2 应精确胜过第一部与 Vol 3
        let q2Match2 = TMDBMetadataCacheService.matchScore(
            queryTitle: "Guardians of the Galaxy Vol 2",
            queryYear: "2017",
            candidateTitle: "Guardians of the Galaxy Vol. 2",
            candidateYear: "2017"
        )
        let q2Match3 = TMDBMetadataCacheService.matchScore(
            queryTitle: "Guardians of the Galaxy Vol 2",
            queryYear: "2017",
            candidateTitle: "Guardians of the Galaxy Vol. 3",
            candidateYear: "2023"
        )
        XCTAssertGreaterThan(q2Match2, q2Match3)
    }

    func testFolderSubtitleShowsScrapedYearWhenFolderNameHasNoYear() {
        let antManDir = VFSEntry(name: "Ant-Man", relativePath: "MCU/Ant-Man", isDirectory: true, size: 0, modifiedAt: nil)
        XCTAssertEqual(FolderPosterGridHelper.subtitleLabel(for: antManDir, scrapedYear: "2015"), "2015")
        XCTAssertEqual(FolderPosterGridHelper.subtitleLabel(for: antManDir, scrapedYear: nil), "文件夹")
    }

    func testEpisodeStillPersistenceCache() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-still-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TMDBStubProtocol.self]
        let session = URLSession(configuration: config)
        let fakeStill = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x55, 0x66])

        TMDBStubProtocol.handler = { req in
            let url = req.url!
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, fakeStill)
        }
        defer { TMDBStubProtocol.handler = nil }

        let service = TMDBMetadataCacheService(cacheDirectory: tempRoot, urlSession: session)
        let fetched = await service.resolveEpisodeStillData(
            forShowFilename: "Agatha.All.Along.S01E01.mkv",
            season: 1,
            episode: 1,
            stillURLString: "https://example.test/still-s1e1.jpg"
        )
        XCTAssertEqual(fetched, fakeStill)

        // 断网二次冷启动从磁盘秒读
        TMDBStubProtocol.handler = nil
        let cold = TMDBMetadataCacheService(cacheDirectory: tempRoot, urlSession: session)
        let cached = await cold.resolveEpisodeStillData(
            forShowFilename: "Agatha.All.Along.S01E01.mkv",
            season: 1,
            episode: 1,
            stillURLString: nil
        )
        XCTAssertNil(cached)
        func read(_ cache: TMDBMetadataCacheService) async -> Data? {
            await cache.resolveEpisodeStillData(forShowFilename: "Agatha.All.Along.S01E01.mkv",
                season: 1, episode: 1, stillURLString: "https://example.test/still-s1e1.jpg")
        }
        let offline = await read(cold)
        XCTAssertEqual(offline, fakeStill)
        await cold.invalidateCache(for: "Agatha.All.Along.S01E01.mkv")
        let memory = await read(cold)
        let disk = await read(TMDBMetadataCacheService(cacheDirectory: tempRoot, urlSession: session))
        XCTAssertNil(memory)
        XCTAssertNil(disk)
    }

    func testMetadataTitleCleaningAndNumberOnlyFiles() {
        XCTAssertEqual(TMDBMetadataCacheService.explicitSeason(in: "星海第二季"), 2)
        XCTAssertEqual(TMDBMetadataCacheService.explicitSeason(in: "星海第十二季"), 12)
        XCTAssertEqual(TMDBMetadataCacheService.extractSearchQuery(from: "星海第二季.mkv").title, "星海")
        let file = VFSEntry(name: "03.mkv", relativePath: "Show (2016)/Season 2/03.mkv", isDirectory: false, size: 1)
        XCTAssertEqual(VideoFilenameMetadataParser.metadataFilename(for: file), "Show (2016).S02E03.mkv")
        let query = TMDBMetadataCacheService.extractSearchQuery(from: "[Group] 星海.Star.Sea.S02E03.WEB-DL.10bit.HEVC.mkv")
        XCTAssertEqual(TMDBMetadataCacheService.titleVariants(query.title), ["星海 Star Sea", "星海", "Star Sea"])
        XCTAssertEqual(TMDBMetadataCacheService.extractSearchQuery(from: "Example.Blu-Ray.10bit.AV1.mkv").title, "Example")
        XCTAssertEqual(TMDBMetadataCacheService.extractSearchQuery(from: "[字幕组][星海][1080p].mkv").title, "星海")
    }

    func testManualSearchFallbackAndOfflineEdit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { TMDBStubProtocol.handler = nil; try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TMDBStubProtocol.self]
        let cache = root.appendingPathComponent("cache")
        let service = TMDBMetadataCacheService(cacheDirectory: cache, urlSession: URLSession(configuration: config))
        let variants = TMDBMetadataCacheService.manualKeywords("權力的遊戲 第三季 4K.mkv")
        XCTAssertTrue(variants.contains("权力的游戏"), "\(variants)")
        XCTAssertTrue(TMDBMetadataCacheService.manualKeywords("星海.Star.Sea.2020.1080p.mkv").contains("Star Sea"))
        TMDBStubProtocol.handler = { req in
            let url = req.url!
            let code = url.host == "api.themoviedb.org" ? 401 : 200
            let body = url.path.contains("/meta/series/tt1234567") ?
                #"{"meta":{"name":"Orbit","type":"series"}}"# :
                #"{"metas":[{"id":"tt1234567","name":"Orbit"}]}"#
            return (HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let id = await service.manualSearch(keyword: "imdb:tt1234567", mediaTypeFilter: "tv", apiKey: nil)
        XCTAssertEqual(id.items.first?.title, "Orbit")
        let match = await service.manualSearch(keyword: "Orbit", mediaTypeFilter: "tv", apiKey: "invalid")
        XCTAssertTrue(match.message.contains("授权失败"))
        XCTAssertEqual(match.items.first?.provider, .cinemeta)
        let missing = await service.manualSearch(keyword: "tmdb:9", mediaTypeFilter: "all", apiKey: nil)
        XCTAssertTrue(missing.message.contains("密钥"))
        let filename = "Orbit.S01E01.mkv"
        let custom = MetadataSearchCandidate(provider: .manual, remoteId: UUID().uuidString, mediaType: "tv",
                                             title: "星轨", year: "2026", overview: "简介")
        let saved = await service.applyCandidate(custom, forFilename: filename, apiKey: nil)
        XCTAssertEqual(saved?.displayTitle, "星轨")
        await service.clearCache()
        let cold = TMDBMetadataCacheService(cacheDirectory: cache, urlSession: URLSession(configuration: config))
        let restored = await cold.resolveCardInfo(for: filename, apiKey: nil)
        XCTAssertEqual(restored.displayTitle, "星轨")
    }

    func testBilingualRetryReviewAndPersistentID() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = root.appendingPathComponent("metadata-cache", isDirectory: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TMDBStubProtocol.self]
        let session = URLSession(configuration: config)
        defer {
            TMDBStubProtocol.handler = nil
            try? FileManager.default.removeItem(at: root)
        }
        TMDBStubProtocol.handler = { req in
            let url = req.url!
            func ok(_ body: String) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
            }
            if url.path.contains("/search/movie") {
                let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "query" }?.value
                return ok(name == "Star Sea" ? #"{"results":[{"id":7,"title":"星海","original_title":"Star Sea"}]}"# : #"{"results":[{"id":8,"title":"Other"}]}"#)
            }
            if url.path.hasSuffix("/movie/7") { return ok(#"{"title":"星海","original_title":"Star Sea"}"#) }
            if url.path.hasSuffix("/movie/8") { return ok(#"{"title":"Other"}"#) }
            throw URLError(.badURL)
        }
        let service = TMDBMetadataCacheService(cacheDirectory: cache, urlSession: session)
        let hit = await service.resolveCardInfo(for: "星海.Star.Sea.mkv", apiKey: "test")
        XCTAssertEqual(hit.displayTitle, "星海")
        XCTAssertFalse(hit.needsReview)
        let name = "Sample.mkv"
        let uncertain = await service.resolveCardInfo(for: name, apiKey: "test")
        XCTAssertTrue(uncertain.needsReview)
        let options = await service.searchCandidates(keyword: "tmdb:7", mediaTypeFilter: "movie", apiKey: "test")
        let choice = try XCTUnwrap(options.first)
        XCTAssertEqual(choice.remoteId, "7")
        let applied = await service.applyCandidate(choice, forFilename: name, apiKey: "test")
        XCTAssertEqual(applied?.displayTitle, "星海")
        await service.clearCache()
        let cold = TMDBMetadataCacheService(cacheDirectory: cache, urlSession: session)
        let restored = await cold.resolveCardInfo(for: name, apiKey: "test")
        XCTAssertEqual(restored.displayTitle, "星海")
        XCTAssertFalse(restored.needsReview)
        TMDBStubProtocol.handler = nil
        let offline = TMDBMetadataCacheService(cacheDirectory: cache, urlSession: session)
        let cached = await offline.resolveCardInfo(for: name, apiKey: nil)
        XCTAssertEqual(cached.displayTitle, "星海")
    }

    func testRepairMissingPosterByID() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { TMDBStubProtocol.handler = nil; try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TMDBStubProtocol.self]
        let session = URLSession(configuration: config)
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        TMDBStubProtocol.handler = { req in
            let url = req.url!
            let data: Data
            switch url.path {
            case "/3/search/movie": data = Data(#"{"results":[{"id":7,"title":"Orbit"}]}"#.utf8)
            case "/3/movie/7": data = Data(#"{"title":"Orbit","poster_path":"/broken.jpg"}"#.utf8)
            case "/3/movie/7/images": data = Data(#"{"posters":[{"file_path":"/alternate.jpg"}]}"#.utf8)
            case "/t/p/w342/alternate.jpg": data = png
            default: throw URLError(.cannotConnectToHost)
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
        }
        let service = TMDBMetadataCacheService(cacheDirectory: root, urlSession: session)
        let first = await service.resolveMetadata(for: "Orbit.mkv", apiKey: "test")
        XCTAssertEqual(first?.posterData, png)
        let key = TMDBMetadataCacheService.cacheKey(for: TMDBMetadataCacheService.extractSearchQuery(from: "Orbit.mkv"))
        try FileManager.default.removeItem(at: root.appendingPathComponent(key + "/poster.jpg"))
        let cold = TMDBMetadataCacheService(cacheDirectory: root, urlSession: session)
        let repaired = await cold.resolveMetadata(for: "Orbit.mkv", apiKey: "test")
        XCTAssertEqual(repaired?.posterData, png)
        TMDBStubProtocol.handler = nil
        let offline = TMDBMetadataCacheService(cacheDirectory: root, urlSession: session)
        let cached = await offline.resolveMetadata(for: "Orbit.mkv", apiKey: nil)
        XCTAssertEqual(cached?.posterData, png)
    }

    func testCachedMetadataKeepsOriginalLanguageAndOverview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { TMDBStubProtocol.handler = nil; try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TMDBStubProtocol.self]
        let session = URLSession(configuration: config)
        TMDBStubProtocol.handler = { req in
            let url = req.url!
            let body: String
            if url.path.contains("search/movie") {
                body = #"{"results":[{"id":7,"title":"星海"}]}"#
            } else if url.path.hasSuffix("movie/7") {
                body = url.query?.contains("en-US") == true ? #"{"title":"Star Sea","overview":"A voyage","genres":[{"id":1,"name":"Drama"}],"poster_path":"/english.jpg"}"# :
                    #"{"title":"星海","original_title":"星の海","overview":"一段旅程","poster_path":"/test.jpg"}"#
            } else if url.path.hasSuffix("/english.jpg") { body = "english" }
            else { body = "test" }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let cache = TMDBMetadataCacheService(cacheDirectory: root, urlSession: session)
        let info = await cache.resolveMetadata(for: "星海.mkv", apiKey: "test")
        XCTAssertEqual(info?.originalTitle, "星の海")
        XCTAssertEqual(info?.displayTitle, "星海")
        XCTAssertEqual(info?.overview, "一段旅程")
        let defaults = UserDefaults.standard
        let key = "orbiray.mediaLanguage.metadata"
        let art = "orbiray.mediaLanguage.artwork"
        let old = defaults.string(forKey: key)
        let oldArt = defaults.string(forKey: art)
        defer { defaults.set(old, forKey: key); defaults.set(oldArt, forKey: art) }
        await cache.configureTranslations(apiKey: "test") {}
        await cache.waitForTranslations()
        TMDBStubProtocol.handler = { _ in
            XCTFail("Language switch must use disk cache")
            throw URLError(.notConnectedToInternet)
        }
        defaults.set("en-US", forKey: key)
        let english = await cache.resolveMetadata(for: "星海.mkv", apiKey: "test")
        XCTAssertEqual(english?.displayTitle, "Star Sea")
        XCTAssertEqual(english?.overview, "A voyage")
        XCTAssertEqual(english?.posterData, info?.posterData)
        let offline = TMDBMetadataCacheService(cacheDirectory: root, urlSession: session)
        defaults.set("en-CN", forKey: art)
        let both = await offline.resolveMetadata(for: "星海.mkv", apiKey: "test")
        XCTAssertEqual(both?.displayTitle, "Star Sea")
        XCTAssertEqual(both?.genres, ["Drama"])
        XCTAssertEqual(both?.posterData, Data("english".utf8))
        defaults.set("zh-CN", forKey: key)
        defaults.set("zh-CN", forKey: art)
        let chinese = await offline.resolveMetadata(for: "星海.mkv", apiKey: "test")
        XCTAssertEqual(chinese?.displayTitle, "星海")
        XCTAssertEqual(chinese?.posterData, Data("test".utf8))
        defaults.set("original", forKey: key)
        let original = await cache.resolveMetadata(for: "星海.mkv", apiKey: nil)
        XCTAssertEqual(original?.displayTitle, "星の海")
        defaults.set("auto", forKey: key)
        TMDBStubProtocol.handler = nil
        let cold = TMDBMetadataCacheService(cacheDirectory: root, urlSession: session)
        let restored = await cold.resolveMetadata(for: "星海.mkv", apiKey: nil)
        XCTAssertEqual(restored?.overview, "一段旅程")
        XCTAssertEqual(restored?.originalTitle, "星の海")
    }

    func testNestedSeasonRecognition() {
        let file = VFSEntry(name: "01.mkv", relativePath: "星海/第二季/4K/01.mkv", isDirectory: false, size: 1)
        XCTAssertEqual(VideoFilenameMetadataParser.metadataFilename(for: file), "星海.S02E01.mkv")
        XCTAssertEqual(VideoFilenameMetadataParser.extractSeasonEpisode(from: "星海S03E05.mkv")?.season, 3)
        XCTAssertEqual(TMDBMetadataCacheService.extractSearchQuery(from: "星海S03E05.mkv").title, "星海")
        XCTAssertEqual(VideoFilenameMetadataParser.extractSeasonEpisode(from: "Show.S00E01.mkv")?.season, 0)
    }

    func testFolderSeasonOverridesMislabelledEpisode() {
        for season in [2, 3] {
            for n in 1...10 {
                let name = String(format: "Show.S01E%02d.mkv", n)
                let file = VFSEntry(name: name, relativePath: "Show.S0\(season)/\(name)", isDirectory: false, size: 1)
                let parsed = VideoFilenameMetadataParser.extractSeasonEpisode(from: file)
                XCTAssertEqual(parsed?.season, season)
                XCTAssertEqual(parsed?.episode, n)
            }
        }
        let file = VFSEntry(name: "E04.mkv", relativePath: "Show/Season 3/E04.mkv", isDirectory: false, size: 1)
        XCTAssertEqual(VideoFilenameMetadataParser.metadataFilename(for: file), "Show.S03E04.mkv")
        XCTAssertEqual(VideoFilenameMetadataParser.extractSeasonEpisode(from: "Show.S02.EP03.mkv")?.season, 2)
    }

    func testEachSeasonGetsOwnPosterYearAndEpisodes() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-season-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TMDBStubProtocol.self]
        let session = URLSession(configuration: config)

        let seasonTwo = Progress(totalUnitCount: 1)
        TMDBStubProtocol.handler = { req in
            let url = req.url!
            let path = url.path
            func ok(_ s: String) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(s.utf8))
            }
            if path.hasSuffix("/search/tv"), url.query?.contains("first_air_date_year=2012") == true {
                return ok(#"{"results":[]}"#)
            }
            if path.hasSuffix("/search/tv") { return ok(#"{"results":[{"id":1399,"name":"权力的游戏","first_air_date":"2011-04-17"}]}"#) }
            if path.hasSuffix("/tv/1399") { return ok(#"{"name":"权力的游戏","first_air_date":"2011-04-17","poster_path":"/show.jpg","seasons":[{"season_number":2,"episode_count":10},{"season_number":3,"episode_count":9,"air_date":"2013-04-01","poster_path":"/s3.jpg"}]}"#) }
            if let r = path.range(of: "/season/") {
                let n = path[r.upperBound...]
                if n == "2" { seasonTwo.completedUnitCount += 1 }
                return ok(#"{"air_date":"\#(2010 + Int(n)!)-04-01","poster_path":"/s\#(n).jpg","episodes":[{"episode_number":1,"name":"S\#(n) 第一集"}]}"#)
            }
            if path.hasSuffix("/show.jpg") { return ok("SHOW") }
            if path.hasSuffix("/s2.jpg") { return ok("SEASON2") }
            if path.hasSuffix("/s3.jpg") { return ok("SEASON3") }
            if path.hasSuffix("/s5.jpg") { return ok("SEASON5") }
            return ok("X")
        }
        defer { TMDBStubProtocol.handler = nil }

        let service = TMDBMetadataCacheService(cacheDirectory: tempRoot, urlSession: session)
        let s2 = await service.resolveMetadata(for: "Game.of.Thrones.S02E01.1080p.mkv", apiKey: "k")
        let s5 = await service.resolveMetadata(for: "Game.of.Thrones.S05E01.1080p.mkv", apiKey: "k")
        XCTAssertEqual(seasonTwo.completedUnitCount, 1, "Initial scrape shares the season request")
        let source = NetworkMediaSourceConfig(id: "fixture", name: "Test", protocolKind: .smb, host: "test.invalid")
        let videos = [2, 5, 2].map { number in
            let name = "Game.of.Thrones.S0\(number)E01.1080p.mkv"
            return VFSEntry(name: name, relativePath: name, isDirectory: false, size: 42)
        }
        try await service.rememberGallery(source: source, files: videos)
        let offline = TMDBMetadataCacheService(cacheDirectory: tempRoot)
        let titles = await offline.gallery(sources: [source])
        XCTAssertEqual(titles.count, 1)
        XCTAssertEqual(titles.first?.seasonNumbers, [2, 5])
        XCTAssertEqual(titles.first?.seasons[2]?.count, 1)
        XCTAssertNotNil(titles.first?.poster)
        var changed = source
        changed.rootPath = "elsewhere"
        let other = await offline.gallery(sources: [changed])
        XCTAssertTrue(other.isEmpty)

        XCTAssertEqual(s2?.posterData, Data("SEASON2".utf8))
        XCTAssertEqual(s5?.posterData, Data("SEASON5".utf8))
        XCTAssertEqual(s2?.year, "2012")
        XCTAssertEqual(s5?.year, "2015")
        XCTAssertEqual(s2?.episodes.first { $0.season == 2 }?.title, "S2 第一集")
        XCTAssertEqual(s5?.episodes.first { $0.season == 5 }?.title, "S5 第一集")

        XCTAssertEqual(TMDBMetadataCacheService.explicitSeason(in: "Game.of.Thrones.2012.S02"), 2)
        XCTAssertEqual(TMDBMetadataCacheService.explicitSeason(in: "Game of Thrones Season 3"), 3)
        let folder = await service.resolveCardInfo(for: "Game.of.Thrones.S01E01.mkv", apiKey: "k", folderSeason: 3)
        XCTAssertEqual(folder.posterData, Data("SEASON3".utf8))
        let yearMatch = await service.resolveMetadata(for: "Game.of.Thrones.2012.S01E01.mkv", apiKey: "k", folderSeason: 2)
        XCTAssertEqual(yearMatch?.episodes.first?.title, "S2 第一集")
        XCTAssertEqual(yearMatch?.posterData, Data("SEASON2".utf8))
        let query = TMDBMetadataCacheService.extractSearchQuery(from: "Game.of.Thrones.S02E02.mkv")
        let poster = tempRoot.appendingPathComponent(TMDBMetadataCacheService.cacheKey(for: query))
            .appendingPathComponent("seasons/s2/poster.jpg")
        try FileManager.default.removeItem(at: poster)
        let retry = TMDBMetadataCacheService(cacheDirectory: tempRoot, urlSession: session)
        let repaired = await retry.resolveCardInfo(for: "Game.of.Thrones.S02E02.mkv", apiKey: "k")
        XCTAssertEqual(repaired.posterData, Data("SEASON2".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: poster.path))

        let report = await service.manualSearch(keyword: "tmdb:1399", mediaTypeFilter: "tv", apiKey: "k")
        let show = try XCTUnwrap(report.items.first)
        let seasons = await report.seasons?(show)
        XCTAssertEqual(seasons?.compactMap(\.season), [2, 3])
        let third = try XCTUnwrap(seasons?.last)
        XCTAssertEqual(third.year, "2013")
        XCTAssertEqual(third.overview, "9 集")
        let rebound = await service.applyCandidate(third, forFilename: videos[0].name, apiKey: "k")
        XCTAssertEqual(rebound?.posterData, Data("SEASON3".utf8))
        XCTAssertEqual(rebound?.matchedSeason, 3)
        XCTAssertEqual(rebound?.episodes.first?.title, "S3 第一集")
        let remapped = await service.gallery(sources: [source])
        XCTAssertEqual(remapped.first?.seasonNumbers, [3, 5])
        TMDBStubProtocol.handler = { req in
            let url = req.url!
            let text = url.path.contains("/season/") ?
                #"{"overview":"Season summary","poster_path":"/season.jpg","episodes":[{"episode_number":1,"name":"Opening"}]}"# :
                url.path.hasSuffix(".jpg") ? "ENGLISH" : #"{"name":"Game of Thrones"}"#
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(text.utf8))
        }
        await service.configureTranslations(apiKey: "test") {}
        await service.waitForTranslations()
        // 断网冷启动仍能读到各季独立海报
        TMDBStubProtocol.handler = nil
        let cold = TMDBMetadataCacheService(cacheDirectory: tempRoot, urlSession: session)
        let coldS3 = await cold.resolveMetadata(for: "Game.of.Thrones.S02E04.mkv", apiKey: nil)
        XCTAssertEqual(coldS3?.matchedSeason, 3)
        XCTAssertEqual(coldS3?.posterData, Data("SEASON3".utf8))
        let coldS5 = await cold.resolveMetadata(for: "Game.of.Thrones.S05E03.mkv", apiKey: nil)
        XCTAssertEqual(coldS5?.posterData, Data("SEASON5".utf8))
        let defaults = UserDefaults.standard
        let keys = ["orbiray.mediaLanguage.metadata", "orbiray.mediaLanguage.artwork"]
        let original = keys.map { defaults.string(forKey: $0) }
        defer { for (key, value) in zip(keys, original) { defaults.set(value, forKey: key) } }
        for key in keys { defaults.set("en-US", forKey: key) }
        let english = await cold.resolveMetadata(for: "Game.of.Thrones.S02E04.mkv", apiKey: nil)
        XCTAssertEqual(english?.matchedSeason, 3)
        XCTAssertEqual(english?.episodes.first?.title, "Opening")
        XCTAssertEqual(english?.overview, "Season summary")
        XCTAssertEqual(english?.posterData, Data("ENGLISH".utf8))
    }

    func testCollectionFolderWithMultipleMoviesOrSubdirsIsNotScraped() {
        // 1. 多个独立电影放在同一文件夹 -> 属于收纳合集文件夹，返回 nil（不触发刮削）
        let multiMovies = [
            VFSEntry(name: "Ant-Man.2015.mkv", relativePath: "MCU/Ant-Man.2015.mkv", isDirectory: false, size: 100, modifiedAt: nil),
            VFSEntry(name: "Iron.Man.2008.mkv", relativePath: "MCU/Iron.Man.2008.mkv", isDirectory: false, size: 100, modifiedAt: nil)
        ]
        XCTAssertNil(FolderPosterGridHelper.autoDetailPrimaryVideo(in: multiMovies))

        // 2. 包含多个影片子目录（如 MCU/ 下有多个电影文件夹）-> 返回 nil（不触发刮削）
        let subDirs = [
            VFSEntry(name: "Ant-Man", relativePath: "MCU/Ant-Man", isDirectory: true, size: 0, modifiedAt: nil),
            VFSEntry(name: "Iron Man", relativePath: "MCU/Iron Man", isDirectory: true, size: 0, modifiedAt: nil)
        ]
        XCTAssertNil(FolderPosterGridHelper.autoDetailPrimaryVideo(in: subDirs))

        // 3. 单片电影 + 附属 Subs/ 字幕文件夹 -> 仍正确识别为单片电影目录
        let singleMovieWithSubs = [
            VFSEntry(name: "Ant-Man.2015.2160p.mkv", relativePath: "MCU/Ant-Man/Ant-Man.2015.2160p.mkv", isDirectory: false, size: 100, modifiedAt: nil),
            VFSEntry(name: "Subs", relativePath: "MCU/Ant-Man/Subs", isDirectory: true, size: 0, modifiedAt: nil)
        ]
        XCTAssertEqual(
            FolderPosterGridHelper.autoDetailPrimaryVideo(in: singleMovieWithSubs)?.name,
            "Ant-Man.2015.2160p.mkv"
        )

        // 4. 一整季电视剧（乱序输入）-> 正确识别并返回第 1 集
        let seasonEntries = [
            VFSEntry(name: "Agatha.All.Along.S01E02.mkv", relativePath: "TV/Agatha/S01E02.mkv", isDirectory: false, size: 100, modifiedAt: nil),
            VFSEntry(name: "Agatha.All.Along.S01E01.mkv", relativePath: "TV/Agatha/S01E01.mkv", isDirectory: false, size: 100, modifiedAt: nil)
        ]
        XCTAssertEqual(
            FolderPosterGridHelper.autoDetailPrimaryVideo(in: seasonEntries)?.name,
            "Agatha.All.Along.S01E01.mkv"
        )
    }
}

extension SharedUITests {
    func testOnlyOneExternalSubtitleMatchesCurrentEpisode() {
        func file(_ name: String) -> VFSEntry {
            VFSEntry(name: name, relativePath: name, isDirectory: false, size: 10)
        }
        let video = file("Person.of.Interest.S03E04.1080p.mkv")
        let subs = (1...8).map { file("person.of.interest.s03e0\($0).720p.bluray.ass") }
        let matching = VideoFilenameMetadataParser.findSubtitleEntries
        XCTAssertEqual(matching(video, [video] + subs), [subs[3]])
        XCTAssertTrue(matching(video, subs.filter { $0 != subs[3] }).isEmpty)
        XCTAssertTrue(matching(video, [file("Person.of.Interest.S02E04.ass"), file("Other.S03E04.srt")]).isEmpty)
        let chinese = file("Person.of.Interest.S03E04.1080p.chs.ass")
        let english = file("Person.of.Interest.S03E04.1080p.en.srt")
        XCTAssertEqual(matching(video, [english, chinese] + subs), [chinese])
        XCTAssertEqual(matching(video, [file("E04.srt")]), [file("E04.srt")])
        XCTAssertTrue(matching(file("Film.mkv"), [file("Film.mkv"), file("Other.mkv"), file("Other.ass")]).isEmpty)
    }

    func testLongSeasonFolderOpensAsOneSeason() throws {
        let episodes = (1...12).reversed().map { number in
            let name = String(format: "The.Long.Season.S01E%02d.2023.2160p.NF.WEB-DL.DDP2.0.H.265-BlackTV.mkv", number)
            return VFSEntry(name: name, relativePath: "漫长的季节 (2023) 4K 高码/" + name, isDirectory: false, size: 1)
        }
        let first = try XCTUnwrap(FolderPosterGridHelper.autoDetailPrimaryVideo(in: episodes))
        XCTAssertEqual(first, episodes.last)
        for (index, entry) in episodes.reversed().enumerated() {
            XCTAssertEqual(FolderPosterGridHelper.subtitleLabel(for: entry), "第 1 季 · 第 \(index + 1) 集")
        }
    }

    func testDirectoryReturnPosition() {
        let history = DirectoryPositions()
        let grid = DirectoryPositions.Key(path: "series", list: false)
        let entries = (1...48).map { VFSEntry(name: String($0), relativePath: String($0), isDirectory: true, size: 0) }
        history.track(grid, width: 440, offset: 780)
        history.leave(grid, item: "17", entries: entries)
        history.track(grid, width: 440, offset: 0)
        XCTAssertEqual(history.restore(grid, entries: entries, width: 440)?.offset, 780)
        XCTAssertNil(history.restore(.init(path: "series", list: true), entries: entries, width: 440))
        XCTAssertNil(history.restore(.init(path: "series/17", list: false), entries: entries, width: 440))
        XCTAssertNil(history.restore(grid, entries: entries, width: 900)?.offset)
        XCTAssertEqual(history.restore(grid, entries: Array(entries.dropFirst()), width: 440)?.item, "17")
        XCTAssertEqual(history.restore(grid, entries: entries.filter { $0.id != "17" }, width: 440)?.item, "18")
    }

    func testHomeShelfPaging() {
        for (width, step) in [(116, 7), (284, 3), (220, 4)] {
            var shelf = EpisodePaging(count: 20, width: 1019, offset: 0, cardWidth: CGFloat(width), spacing: 18)
            XCTAssertEqual(shelf.target(forward: true), step)
            XCTAssertFalse(shelf.canGoBack)
            shelf = EpisodePaging(count: 20, width: 1019, offset: shelf.limit, cardWidth: CGFloat(width), spacing: 18)
            XCTAssertFalse(shelf.canGoForward)
            XCTAssertTrue(shelf.canGoBack)
            XCTAssertLessThan(shelf.target(forward: false), 20 - step)
        }
    }

    func testEpisodePagingWithClippedCardsAndWindowResize() {
        let first = EpisodePaging(count: 22, width: 1032, offset: 0)
        XCTAssertFalse(first.canGoBack)
        XCTAssertTrue(first.canGoForward)
        XCTAssertEqual(first.target(forward: true), 5)
        let last = EpisodePaging(count: 22, width: 1032, offset: first.limit)
        XCTAssertFalse(last.canGoForward)
        XCTAssertEqual(last.target(forward: false), 12)
        let phone = EpisodePaging(count: 22, width: 342, offset: 0)
        XCTAssertEqual(phone.target(forward: true), 1)
        XCTAssertEqual(EpisodePaging(count: 3, width: 1032, offset: 0).limit, 0)
        let partial = EpisodePaging(count: 22, width: 1032, offset: 1480)
        XCTAssertEqual(partial.target(forward: true), 12)
        XCTAssertEqual(partial.target(forward: false), 3)
    }
}

extension SharedUITests {
    func testRepeatedGalleryRefresh() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = TMDBMetadataCacheService(cacheDirectory: root)
        let source = NetworkMediaSourceConfig(name: "Fixture", protocolKind: .smb, host: "media.invalid")
        let files = (0..<1000).map { i in
            let name = "Orbit\(i).2025.mkv"
            return VFSEntry(name: name, relativePath: name, isDirectory: false, size: 100)
        }
        try await cache.rememberGallery(source: source, files: files, replaceAll: true)
        let first = await cache.gallery(sources: [source])
        let start = ContinuousClock.now
        for _ in 0..<3 {
            let next = await cache.gallery(sources: [source])
            XCTAssertEqual(next.count, first.count)
        }
        print("Gallery x3", ContinuousClock.now - start)
        try await cache.rememberGallery(source: source, files: [files[0]], replaceAll: true)
        let remaining = await cache.gallery(sources: [source])
        XCTAssertEqual(remaining.count, 1)
    }
}

extension SharedUITests {
    func testFolderOverrideWithoutPrimaryVideo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("cache")
        let cache = TMDBMetadataCacheService(cacheDirectory: dir)
        let source = NetworkMediaSourceConfig(name: "Fixture", protocolKind: .smb, host: "media.invalid")
        let path = "剧集/三国演义 4K 修复版"
        let candidate = MetadataSearchCandidate(provider: .manual, remoteId: UUID().uuidString,
            mediaType: "tv", title: "三国演义", year: "1994")
        let result = await cache.applyCandidate(candidate, forFilename: "三国演义 4K 修复版.mkv", apiKey: nil, folder: (source, path))
        XCTAssertEqual(result?.displayTitle, candidate.title)
        let cold = TMDBMetadataCacheService(cacheDirectory: dir)
        let card = await cold.folderOverride(source: source, path: path, apiKey: nil)
        XCTAssertEqual(card?.year, "1994")
        var other = source
        other.rootPath = "different"
        let unrelated = await cold.folderOverride(source: other, path: path, apiKey: nil)
        XCTAssertNil(unrelated)
        try await cold.clearFolderOverride(source: source, path: path)
        let cleared = await cold.folderOverride(source: source, path: path, apiKey: nil)
        XCTAssertNil(cleared)
    }
}

extension SharedUITests {
    func testContinuousEpisodesAcrossStoryParts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = TMDBMetadataCacheService(cacheDirectory: root)
        let source = NetworkMediaSourceConfig(name: "Fixture", protocolKind: .smb, host: "media.invalid")
        let names = ["三国演义 01 第一部 群雄逐鹿 桃园三结义.mkv", "三国演义.02.第一部.群雄逐鹿.十常侍乱政.mp4", "三国演义 34 第二部 赤壁鏖战 草船借箭.mkv"]
        let files = names.map { VFSEntry(name: $0, relativePath: "三国演义 4K修复版/" + $0, isDirectory: false, size: 42) }
        for (file, number) in zip(files, [1, 2, 34]) {
            let query = TMDBMetadataCacheService.extractSearchQuery(from: file.name)
            XCTAssertTrue(query.isTV)
            XCTAssertEqual(query.title, "三国演义")
            XCTAssertEqual(VideoFilenameMetadataParser.extractSeasonEpisode(from: file)?.episode, number)
        }
        XCTAssertEqual(VideoFilenameMetadataParser.extractEpisodeTitleFallback(from: names[2]), "赤壁鏖战 草船借箭")
        XCTAssertNil(VideoFilenameMetadataParser.extractSeasonEpisode(from: "电影 2 第二部.mkv"))
        try await cache.rememberGallery(source: source, files: files, replaceAll: true)
        let titles = await cache.gallery(sources: [source])
        XCTAssertEqual(titles.count, 1)
        XCTAssertEqual(titles.first?.seasons[1]?.count, 3)
    }

    func testRemoveGallerySourcesPreservesValidAndPropagatesWriteFailure() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-gallery-prune-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let service = TMDBMetadataCacheService(cacheDirectory: tempRoot)

        let keepSource = NetworkMediaSourceConfig(id: "local-1", name: "Local", protocolKind: .local, host: "", rootPath: "/movies")
        let staleSource = NetworkMediaSourceConfig(id: "net-1", name: "Old", protocolKind: .webdav, host: "https://old.local", rootPath: "/old")
        let keepKey = GalleryTitle.key(keepSource)
        let staleKey = GalleryTitle.key(staleSource)

        let entryKeep = VFSEntry(name: "Dune.2021.mkv", relativePath: "Dune.2021.mkv", isDirectory: false, size: 100)
        let entryStale = VFSEntry(name: "Old.2020.mkv", relativePath: "Old.2020.mkv", isDirectory: false, size: 100)
        try await service.rememberGallery(source: keepSource, files: [entryKeep], replaceAll: true)
        try await service.rememberGallery(source: staleSource, files: [entryStale], replaceAll: true)

        try await service.removeGallerySources(keeping: [keepKey])
        let cold = TMDBMetadataCacheService(cacheDirectory: tempRoot)
        let loaded = await cold.gallery(sources: [keepSource, staleSource])
        XCTAssertEqual(Set(loaded.map(\.sourceKey)), [keepKey])

        let raw = try Data(contentsOf: tempRoot.appendingPathComponent("gallery.json"))
        let dict = try JSONDecoder().decode([String: [String: VFSEntry]].self, from: raw)
        XCTAssertNotNil(dict[keepKey])
        XCTAssertNil(dict[staleKey])
    }

    func testResolveDeepPrimaryVideoForNestedFolders() async {
        let tree: [String: [VFSEntry]] = [
            "名侦探柯南": [
                VFSEntry(name: "柯南TV 修复版", relativePath: "名侦探柯南/柯南TV 修复版", isDirectory: true, size: 0)
            ],
            "名侦探柯南/柯南TV 修复版": [
                VFSEntry(name: "002.mkv", relativePath: "名侦探柯南/柯南TV 修复版/002.mkv", isDirectory: false, size: 100),
                VFSEntry(name: "001.mkv", relativePath: "名侦探柯南/柯南TV 修复版/001.mkv", isDirectory: false, size: 100)
            ],
            "Movie": [
                VFSEntry(name: "1080p", relativePath: "Movie/1080p", isDirectory: true, size: 0)
            ],
            "Movie/1080p": [
                VFSEntry(name: "Dune.2021.mkv", relativePath: "Movie/1080p/Dune.2021.mkv", isDirectory: false, size: 100)
            ],
            "Category": [
                VFSEntry(name: "A", relativePath: "Category/A", isDirectory: true, size: 0),
                VFSEntry(name: "B", relativePath: "Category/B", isDirectory: true, size: 0)
            ],
            "Mixed": [
                VFSEntry(name: "Season 2", relativePath: "Mixed/Season 2", isDirectory: true, size: 0),
                VFSEntry(name: "a.mkv", relativePath: "Mixed/a.mkv", isDirectory: false, size: 100)
            ]
        ]

        let conan = await FolderPosterGridHelper.resolveDeepPrimaryVideo(in: tree["名侦探柯南"]!) { tree[$0] }
        XCTAssertEqual(conan?.name, "001.mkv")

        let movie = await FolderPosterGridHelper.resolveDeepPrimaryVideo(in: tree["Movie"]!) { tree[$0] }
        XCTAssertEqual(movie?.name, "Dune.2021.mkv")

        let category = await FolderPosterGridHelper.resolveDeepPrimaryVideo(in: tree["Category"]!) { tree[$0] }
        XCTAssertNil(category)

        let mixed = await FolderPosterGridHelper.resolveDeepPrimaryVideo(in: tree["Mixed"]!) { tree[$0] }
        XCTAssertNil(mixed)
    }

    func testNarutoShippuudenBracketEpisodeParsing() {
        let ep0 = "[Naruto Shippuuden][001][Chs Cht Jpn][x264 AAC][DVDRip][VFR].mkv"
        let ep1 = "[Naruto_Shippuuden][276(56)][Chs_Cht_Jpn][x264_AAC][1280x720][VFR][1F5D411E].mkv"
        let ep2 = "[Naruto_Shippuuden][541(321)][Chs_Cht_Jpn][x264_AAC][1280x720][F867D6FB].mkv"

        let se0 = VideoFilenameMetadataParser.extractSeasonEpisode(from: ep0)
        XCTAssertEqual(se0?.season, 1)
        XCTAssertEqual(se0?.episode, 1)

        let se1 = VideoFilenameMetadataParser.extractSeasonEpisode(from: ep1)
        XCTAssertEqual(se1?.season, 1)
        XCTAssertEqual(se1?.episode, 56)

        let se2 = VideoFilenameMetadataParser.extractSeasonEpisode(from: ep2)
        XCTAssertEqual(se2?.season, 1)
        XCTAssertEqual(se2?.episode, 321)

        let q0 = TMDBMetadataCacheService.extractSearchQuery(from: ep0)
        XCTAssertEqual(q0.title, "Naruto Shippuuden")
        XCTAssertTrue(q0.isTV)

        let q2 = TMDBMetadataCacheService.extractSearchQuery(from: ep2)
        XCTAssertEqual(q2.title, "Naruto Shippuuden")
        XCTAssertTrue(q2.isTV)

        let entries = [
            VFSEntry(name: ep2, relativePath: "Naruto Shippuuden/296-311(516-531)/" + ep2, isDirectory: false, size: 100),
            VFSEntry(name: ep1, relativePath: "Naruto Shippuuden/033-056(253-276)/" + ep1, isDirectory: false, size: 100)
        ]
        XCTAssertEqual(FolderPosterGridHelper.autoDetailPrimaryVideo(in: entries)?.name, ep1)

        // 年份与无前导零分辨率方括号不应误判为剧集
        XCTAssertNil(VideoFilenameMetadataParser.extractSeasonEpisode(from: "Movie [2024].mkv"))
        XCTAssertNil(VideoFilenameMetadataParser.extractSeasonEpisode(from: "Movie [1080].mkv"))
        XCTAssertFalse(TMDBMetadataCacheService.extractSearchQuery(from: "Movie [2024].mkv").isTV)
        XCTAssertFalse(TMDBMetadataCacheService.extractSearchQuery(from: "Movie [1080].mkv").isTV)

        // 前导零的真实第 480 / 720 集应正确识别
        XCTAssertEqual(VideoFilenameMetadataParser.extractSeasonEpisode(from: "[Show][0480].mkv")?.episode, 480)
        XCTAssertEqual(VideoFilenameMetadataParser.extractSeasonEpisode(from: "[Show][0720].mkv")?.episode, 720)

        // 多英文括号时优先取剧名而非字幕组
        let qGroup = TMDBMetadataCacheService.extractSearchQuery(from: "[Group][Naruto Shippuuden][001][Chs Cht Jpn][x264 AAC].mkv")
        XCTAssertEqual(qGroup.title, "Naruto Shippuuden")
        XCTAssertTrue(qGroup.isTV)
    }

    func testScopedManualBindingsIsolateSourcesAndPaths() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-scoped-bindings-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cacheDir = root.appendingPathComponent("metadata-cache", isDirectory: true)
        let service = TMDBMetadataCacheService(cacheDirectory: cacheDir)

        let sourceA = NetworkMediaSourceConfig(id: "src-a", name: "A", protocolKind: .smb, host: "a.invalid", rootPath: "/movies")
        let sourceB = NetworkMediaSourceConfig(id: "src-b", name: "B", protocolKind: .smb, host: "b.invalid", rootPath: "/movies")
        let keyA = GalleryTitle.key(sourceA)
        let keyB = GalleryTitle.key(sourceB)

        let candA = MetadataSearchCandidate(provider: .manual, remoteId: UUID().uuidString, mediaType: "movie", title: "Alpha", year: "2021")
        let candB = MetadataSearchCandidate(provider: .manual, remoteId: UUID().uuidString, mediaType: "movie", title: "Beta", year: "2022")
        let candPath2 = MetadataSearchCandidate(provider: .manual, remoteId: UUID().uuidString, mediaType: "movie", title: "Gamma", year: "2023")

        // 两个不同源，同名同路径
        let resA = await service.applyCandidate(candA, forFilename: "Same.2020.mkv", apiKey: nil, sourceKey: keyA, relativePath: "dir/Same.2020.mkv")
        let resB = await service.applyCandidate(candB, forFilename: "Same.2020.mkv", apiKey: nil, sourceKey: keyB, relativePath: "dir/Same.2020.mkv")
        // 同源不同路径，同名
        let resA2 = await service.applyCandidate(candPath2, forFilename: "Same.2020.mkv", apiKey: nil, sourceKey: keyA, relativePath: "other/Same.2020.mkv")

        XCTAssertEqual(resA?.displayTitle, "Alpha")
        XCTAssertEqual(resB?.displayTitle, "Beta")
        XCTAssertEqual(resA2?.displayTitle, "Gamma")

        // 冷启动新实例验证持久化隔离
        let cold = TMDBMetadataCacheService(cacheDirectory: cacheDir)
        let readA = await cold.resolveCardInfo(for: "Same.2020.mkv", apiKey: nil, sourceKey: keyA, relativePath: "dir/Same.2020.mkv")
        let readB = await cold.resolveCardInfo(for: "Same.2020.mkv", apiKey: nil, sourceKey: keyB, relativePath: "dir/Same.2020.mkv")
        let readA2 = await cold.resolveCardInfo(for: "Same.2020.mkv", apiKey: nil, sourceKey: keyA, relativePath: "other/Same.2020.mkv")
        XCTAssertEqual(readA.displayTitle, "Alpha")
        XCTAssertEqual(readB.displayTitle, "Beta")
        XCTAssertEqual(readA2.displayTitle, "Gamma")

        // 验证 matches.json 仅写入 item- 作用域键，未写入全局键
        let raw = try Data(contentsOf: cacheDir.appendingPathExtension("matches.json"))
        let savedKeys = Set((try JSONSerialization.jsonObject(with: raw) as? [String: Any])?.keys.map { $0 } ?? [])
        XCTAssertEqual(savedKeys.count, 3)
        XCTAssertTrue(savedKeys.allSatisfy { $0.hasPrefix("item-") })
    }

    func testFlattenMultiSeasonFoldersExpandsBreakingBadSeasons() async {
        let tvRoot = [
            VFSEntry(name: "Breaking.Bad", relativePath: "TV series/Breaking.Bad", isDirectory: true, size: 0),
            VFSEntry(name: "MixedShow", relativePath: "TV series/MixedShow", isDirectory: true, size: 0)
        ]
        let tree: [String: [VFSEntry]] = [
            "TV series/Breaking.Bad": [
                VFSEntry(name: "Breaking.Bad.S02", relativePath: "TV series/Breaking.Bad/S02", isDirectory: true, size: 0),
                VFSEntry(name: "Breaking.Bad.S01", relativePath: "TV series/Breaking.Bad/S01", isDirectory: true, size: 0)
            ],
            "TV series/MixedShow": [
                VFSEntry(name: "Season 1", relativePath: "TV series/MixedShow/Season 1", isDirectory: true, size: 0),
                VFSEntry(name: "Extras", relativePath: "TV series/MixedShow/Extras", isDirectory: true, size: 0)
            ]
        ]

        let flattened = await FolderPosterGridHelper.flattenMultiSeasonFolders(in: tvRoot) { tree[$0] }
        XCTAssertEqual(flattened.map(\.name), ["Breaking.Bad.S01", "Breaking.Bad.S02", "Season 1"])

        let filmRoot = [
            VFSEntry(name: "MCU", relativePath: "Film/MCU", isDirectory: true, size: 0),
            VFSEntry(name: "Green.Book.2018.mkv", relativePath: "Film/Green.Book.2018.mkv", isDirectory: false, size: 100)
        ]
        let filmTree: [String: [VFSEntry]] = [
            "Film/MCU": [
                VFSEntry(name: "Iron.Man.2008.mkv", relativePath: "Film/MCU/Iron.Man.2008.mkv", isDirectory: false, size: 100),
                VFSEntry(name: "Thor.2011.mkv", relativePath: "Film/MCU/Thor.2011.mkv", isDirectory: false, size: 100)
            ]
        ]
        let flatFilm = await FolderPosterGridHelper.flattenMultiSeasonFolders(in: filmRoot) { filmTree[$0] }
        XCTAssertEqual(flatFilm.map(\.name), ["Iron.Man.2008.mkv", "Thor.2011.mkv", "Green.Book.2018.mkv"])
    }

    func testResolvedCacheLanguageDoesNotMapChineseToAuto() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-lang-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = TMDBMetadataCacheService(cacheDirectory: root)
        let zh = await cache.resolvedCacheLanguage("zh-CN")
        let en = await cache.resolvedCacheLanguage("en-US")
        let enCN = await cache.resolvedCacheLanguage("en-CN")
        XCTAssertEqual(zh, "zh-CN")
        XCTAssertEqual(en, "en-US")
        XCTAssertEqual(enCN, "en-US")
    }

    func testJapaneseEpisode1000AndBare12Parsing() {
        let ep1000 = VideoFilenameMetadataParser.extractSeasonEpisode(from: "第1000話 「記念」(BDrip 1080p).mkv")
        XCTAssertEqual(ep1000?.season, 1)
        XCTAssertEqual(ep1000?.episode, 1000)

        let bare12 = VideoFilenameMetadataParser.extractSeasonEpisode(from: "12話 決戦.mkv")
        XCTAssertEqual(bare12?.season, 1)
        XCTAssertEqual(bare12?.episode, 12)

        let s2e12 = VideoFilenameMetadataParser.extractSeasonEpisode(from: "第2季第12話 終章.mkv")
        XCTAssertEqual(s2e12?.season, 2)
        XCTAssertEqual(s2e12?.episode, 12)

        // Negative cases: totals and >4-digit numbers must not be parsed as bare episodes.
        XCTAssertNil(VideoFilenameMetadataParser.extractSeasonEpisode(from: "全55集 合集.mkv"))
        XCTAssertNil(VideoFilenameMetadataParser.extractSeasonEpisode(from: "共12集 完结.mkv"))
        XCTAssertNil(VideoFilenameMetadataParser.extractSeasonEpisode(from: "12345話 测试.mkv"))
    }

    func testEpisodeStillV2KeyIgnoresLegacyCacheAndNilURL() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-still-v2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = TMDBMetadataCacheService(cacheDirectory: root)
        let missing = await cache.resolveEpisodeStillData(
            forShowFilename: "[Naruto][002].mkv",
            season: 1,
            episode: 2,
            stillURLString: nil
        )
        XCTAssertNil(missing)
    }

    func testRetryAfterParsingHandlesExtremeValuesAndHTTPDate() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(TMDBMetadataCacheService.parseRetryAfterSeconds("30", now: now), 30)
        XCTAssertEqual(TMDBMetadataCacheService.parseRetryAfterSeconds("999999999999999", now: now), 86_400)
        XCTAssertEqual(TMDBMetadataCacheService.parseRetryAfterSeconds("inf", now: now), 2)
        XCTAssertEqual(TMDBMetadataCacheService.parseRetryAfterSeconds("nan", now: now), 2)
        XCTAssertEqual(TMDBMetadataCacheService.parseRetryAfterSeconds("-5", now: now), 1)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let header = formatter.string(from: now.addingTimeInterval(45))
        XCTAssertEqual(TMDBMetadataCacheService.parseRetryAfterSeconds(header, now: now), 45, accuracy: 1.0)
    }

    func testRateLimit429CooldownPersistsAcrossRoundsAndOriginalUsesV2Key() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-429-orig-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TMDBStubProtocol.self]
        let session = URLSession(configuration: config)
        let cache = TMDBMetadataCacheService(cacheDirectory: root, urlSession: session)

        let source = NetworkMediaSourceConfig(id: "src-429", name: "Test", protocolKind: .smb, host: "test.invalid", rootPath: "/")
        let file = VFSEntry(name: "Naruto.S01E01.mkv", relativePath: "Naruto.S01E01.mkv", isDirectory: false, size: 100)
        try await cache.rememberGallery(source: source, files: [file], replaceAll: true)

        // Seed meta.json and a legacy poisoned localized-46260-original.json with language=ja
        let query = TMDBMetadataCacheService.extractSearchQuery(from: file.name)
        let key = TMDBMetadataCacheService.cacheKey(for: query)
        let dir = root.appendingPathComponent(key, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let metaJSON = #"{"tmdbId":46260,"mediaType":"tv","displayTitle":"Wrong","originalTitle":"ナルト","year":"2002","genres":[],"cast":[],"cachedAt":0}"#
        try Data(metaJSON.utf8).write(to: dir.appendingPathComponent("meta.json"))
        let poisoned = #"{"title":"POISONED","overview":"bad","language":"ja"}"#
        try Data(poisoned.utf8).write(to: dir.appendingPathComponent("localized-46260-original.json"))

        var hits = 0
        TMDBStubProtocol.handler = { req in
            hits += 1
            let resp = HTTPURLResponse(url: req.url!, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "30"])!
            return (resp, Data())
        }
        defer { TMDBStubProtocol.handler = nil }

        // First call should NOT skip because of legacy localized-46260-original.json (must use original-v2)
        let first = await cache.ensureLocalizedMetadata(for: [source], apiKey: "k", targetLanguage: "original", artworkLanguage: "auto")
        XCTAssertEqual(first, 0)
        XCTAssertGreaterThan(hits, 0)
        let firstIssue = await cache.lastBackfillIssueMessage()
        XCTAssertNotNil(firstIssue)

        // Second immediate call must stay in cooldown without issuing new HTTP requests
        let hitsAfterFirst = hits
        let second = await cache.ensureLocalizedMetadata(for: [source], apiKey: "k", targetLanguage: "original", artworkLanguage: "auto")
        XCTAssertEqual(second, 0)
        XCTAssertEqual(hits, hitsAfterFirst)
    }

    func testLocalizedArtworkDoesNotOverwriteSeasonPosterWithSeasonOneShowPoster() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-season-art-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root); TMDBStubProtocol.handler = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TMDBStubProtocol.self]
        let session = URLSession(configuration: config)

        let defaults = UserDefaults.standard
        let metaKey = "orbiray.mediaLanguage.metadata"
        let artKey = "orbiray.mediaLanguage.artwork"
        let oldMeta = defaults.string(forKey: metaKey)
        let oldArt = defaults.string(forKey: artKey)
        defer { defaults.set(oldMeta, forKey: metaKey); defaults.set(oldArt, forKey: artKey) }

        defaults.set("zh-CN", forKey: metaKey)
        defaults.set("zh-CN", forKey: artKey)

        TMDBStubProtocol.handler = { req in
            let url = req.url!
            let path = url.path
            func ok(_ s: String) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(s.utf8))
            }
            if path.hasSuffix("/search/tv") {
                return ok(#"{"results":[{"id":1399,"name":"权力的游戏","original_name":"Game of Thrones","first_air_date":"2011-04-17"}]}"#)
            }
            if path.hasSuffix("/tv/1399") {
                return ok(#"{"name":"权力的游戏","original_name":"Game of Thrones","original_language":"en","first_air_date":"2011-04-17","poster_path":"/show-s1.jpg"}"#)
            }
            if path.hasSuffix("/tv/1399/season/1") {
                return ok(#"{"air_date":"2011-04-17","poster_path":"/s1-zh.jpg","episodes":[{"episode_number":1,"name":"S1E1"}]}"#)
            }
            if path.hasSuffix("/tv/1399/season/2") {
                if url.query?.contains("language=en") == true {
                    return ok(#"{"air_date":"2012-04-01","poster_path":"/s2-en.jpg","episodes":[{"episode_number":1,"name":"S2E1 EN"}]}"#)
                }
                return ok(#"{"air_date":"2012-04-01","poster_path":"/s2-zh.jpg","episodes":[{"episode_number":1,"name":"S2E1"}]}"#)
            }
            if path.hasSuffix("/tv/1399/season/3") {
                return ok(#"{"air_date":"2013-04-01","poster_path":"/s3-zh.jpg","episodes":[{"episode_number":1,"name":"S3E1"}]}"#)
            }
            if path.hasSuffix("/show-s1.jpg") { return ok("SHOW_S1") }
            if path.hasSuffix("/s1-zh.jpg") { return ok("SEASON1_ZH") }
            if path.hasSuffix("/s2-zh.jpg") { return ok("SEASON2_ZH") }
            if path.hasSuffix("/s2-en.jpg") { return ok("SEASON2_EN") }
            if path.hasSuffix("/s3-zh.jpg") { return ok("SEASON3_ZH") }
            return ok("OTHER")
        }

        let service = TMDBMetadataCacheService(cacheDirectory: root, urlSession: session)
        let s1 = await service.resolveCardInfo(for: "Game.of.Thrones.S01E01.mkv", apiKey: "k")
        let s2 = await service.resolveCardInfo(for: "Game.of.Thrones.S02E01.mkv", apiKey: "k")
        let s3 = await service.resolveCardInfo(for: "Game.of.Thrones.S03E01.mkv", apiKey: "k")

        XCTAssertEqual(s1.posterData, Data("SEASON1_ZH".utf8))
        XCTAssertEqual(s2.posterData, Data("SEASON2_ZH".utf8), "Season 2 must not be overwritten by show/Season 1 localized zh-CN poster")
        XCTAssertEqual(s3.posterData, Data("SEASON3_ZH".utf8), "Season 3 must not be overwritten by show/Season 1 localized zh-CN poster")

        // Switch artwork to original (en): Season 2 must fetch/show Season 2's original poster, never SHOW_S1
        defaults.set("original", forKey: artKey)
        let s2Orig = await service.resolveCardInfo(for: "Game.of.Thrones.S02E01.mkv", apiKey: "k")
        XCTAssertEqual(s2Orig.posterData, Data("SEASON2_EN".utf8))

        // Switch artwork to en-US before cacheEnglish completes: must keep Season 2 poster instead of SHOW_S1
        defaults.set("en-US", forKey: artKey)
        let s2EnBeforeBackfill = await service.resolveCardInfo(for: "Game.of.Thrones.S02E01.mkv", apiKey: "k")
        XCTAssertEqual(s2EnBeforeBackfill.posterData, Data("SEASON2_ZH".utf8))
    }

    func testLocalizedSeasonOverviewPreservedAndOriginalSeasonPosterResolvesWhenShowOriginalExists() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-season-p1-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root); TMDBStubProtocol.handler = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TMDBStubProtocol.self]
        let session = URLSession(configuration: config)

        let defaults = UserDefaults.standard
        let metaKey = "orbiray.mediaLanguage.metadata"
        let artKey = "orbiray.mediaLanguage.artwork"
        let oldMeta = defaults.string(forKey: metaKey)
        let oldArt = defaults.string(forKey: artKey)
        defer { defaults.set(oldMeta, forKey: metaKey); defaults.set(oldArt, forKey: artKey) }

        defaults.set("zh-CN", forKey: metaKey)
        defaults.set("zh-CN", forKey: artKey)

        TMDBStubProtocol.handler = { req in
            let url = req.url!
            let path = url.path
            func ok(_ s: String) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(s.utf8))
            }
            if path.hasSuffix("/search/tv") {
                return ok(#"{"results":[{"id":1399,"name":"权力的游戏","original_name":"Game of Thrones","first_air_date":"2011-04-17"}]}"#)
            }
            if path.hasSuffix("/tv/1399") {
                return ok(#"{"name":"权力的游戏","original_name":"Game of Thrones","original_language":"en","overview":"权游剧集总简介","first_air_date":"2011-04-17","poster_path":"/show-s1.jpg"}"#)
            }
            if path.hasSuffix("/tv/1399/season/2") {
                if url.query?.contains("language=en") == true {
                    return ok(#"{"air_date":"2012-04-01","overview":"Season 2 English overview","poster_path":"/s2-orig.jpg","episodes":[{"episode_number":1,"name":"S2E1 EN"}]}"#)
                }
                return ok(#"{"air_date":"2012-04-01","overview":"权游第二季中文简介","poster_path":"/s2-zh.jpg","episodes":[{"episode_number":1,"name":"S2E1"}]}"#)
            }
            if path.hasSuffix("/show-s1.jpg") { return ok("SHOW_S1") }
            if path.hasSuffix("/s2-zh.jpg") { return ok("SEASON2_ZH") }
            if path.hasSuffix("/s2-orig.jpg") { return ok("SEASON2_ORIG") }
            return ok("OTHER")
        }

        let service = TMDBMetadataCacheService(cacheDirectory: root, urlSession: session)
        let s2ZHRaw = await service.resolveMetadata(for: "Game.of.Thrones.S02E01.mkv", apiKey: "k")
        let s2ZH = try XCTUnwrap(s2ZHRaw)
        XCTAssertEqual(s2ZH.overview, "权游第二季中文简介", "Season 2 Chinese overview must not be overwritten by show-level overview")
        XCTAssertEqual(s2ZH.posterData, Data("SEASON2_ZH".utf8))

        // Pre-seed show-level original artwork so show poster already exists on disk while zh-CN text has language == nil.
        let query = TMDBMetadataCacheService.extractSearchQuery(from: "Game.of.Thrones.S02E01.mkv")
        let key = TMDBMetadataCacheService.cacheKey(for: query)
        let showOrigPoster = root.appendingPathComponent(key, isDirectory: true)
            .appendingPathComponent("localized-1399-original-v2.jpg")
        try Data("SHOW_ORIG_EXISTING".utf8).write(to: showOrigPoster)

        defaults.set("original", forKey: artKey)
        let s2OrigRaw = await service.resolveMetadata(for: "Game.of.Thrones.S02E01.mkv", apiKey: "k")
        let s2Orig = try XCTUnwrap(s2OrigRaw)
        XCTAssertEqual(s2Orig.overview, "权游第二季中文简介")
        XCTAssertEqual(s2Orig.posterData, Data("SEASON2_ORIG".utf8), "Season 2 must still resolve original_language and fetch its own original poster even when show-level original poster already exists")
    }

    func testCrossDeviceTitleKeyStableAcrossScrapingAndAvoidsFlatCategoryCollision() {
        let sourceA = NetworkMediaSourceConfig(
            id: UUID().uuidString,
            name: "NAS A",
            protocolKind: .smb,
            host: "nas.local",
            port: 445,
            shareName: "Video",
            rootPath: "/TV"
        )
        let sourceB = NetworkMediaSourceConfig(
            id: UUID().uuidString,
            name: "NAS B",
            protocolKind: .smb,
            host: "NAS.LOCAL",
            port: 445,
            shareName: "video",
            rootPath: "/TV/"
        )
        let s1 = VFSEntry(name: "Game.of.Thrones.S01E01.mkv", relativePath: "Game of Thrones/Season 01/Game.of.Thrones.S01E01.mkv", isDirectory: false, size: 100)
        let s2 = VFSEntry(name: "Game.of.Thrones.S02E01.mkv", relativePath: "Game of Thrones/Season 02/Game.of.Thrones.S02E01.mkv", isDirectory: false, size: 100)

        let unscraped = GalleryTitle(
            id: "a",
            sourceKey: GalleryTitle.key(sourceA),
            title: "权力的游戏",
            originalTitle: nil,
            year: nil,
            genres: [],
            poster: nil,
            backdrop: nil,
            added: Date(timeIntervalSince1970: 0),
            seasons: [1: [s1], 2: [s2]]
        )
        let scraped = GalleryTitle(
            id: "b",
            sourceKey: GalleryTitle.key(sourceB),
            title: "权力的游戏",
            originalTitle: "Game of Thrones",
            year: "2011",
            genres: [],
            poster: nil,
            backdrop: nil,
            added: Date(timeIntervalSince1970: 0),
            seasons: [1: [s1], 2: [s2]]
        )
        let keyUnscraped = CrossDeviceSyncKey.titleKey(for: sourceA, title: unscraped)
        let keyScraped = CrossDeviceSyncKey.titleKey(for: sourceB, title: scraped)
        XCTAssertNotNil(keyUnscraped)
        XCTAssertEqual(keyUnscraped, keyScraped, "Series titleKey must remain identical across devices regardless of scraping status")

        // Flat files directly inside generic category folder TV/ must NOT collide on titleKey.
        let flatA = GalleryTitle(
            id: "fa",
            sourceKey: GalleryTitle.key(sourceA),
            title: "Show Alpha",
            originalTitle: "Show Alpha",
            year: "2020",
            genres: [],
            poster: nil,
            backdrop: nil,
            added: Date(timeIntervalSince1970: 0),
            seasons: [1: [VFSEntry(name: "Show.Alpha.S01E01.mkv", relativePath: "TV/Show.Alpha.S01E01.mkv", isDirectory: false, size: 10)]]
        )
        let flatB = GalleryTitle(
            id: "fb",
            sourceKey: GalleryTitle.key(sourceA),
            title: "Show Beta",
            originalTitle: "Show Beta",
            year: "2021",
            genres: [],
            poster: nil,
            backdrop: nil,
            added: Date(timeIntervalSince1970: 0),
            seasons: [1: [VFSEntry(name: "Show.Beta.S01E01.mkv", relativePath: "TV/Show.Beta.S01E01.mkv", isDirectory: false, size: 10)]]
        )
        XCTAssertNotEqual(
            CrossDeviceSyncKey.titleKey(for: sourceA, title: flatA),
            CrossDeviceSyncKey.titleKey(for: sourceA, title: flatB),
            "Flat shows directly inside a generic TV/ directory must not share the same titleKey"
        )
    }

    func testOnlineSubtitleDownloadRejectsOversizedResponse() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-sub-cap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root); TMDBStubProtocol.handler = nil }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TMDBStubProtocol.self]
        let session = URLSession(configuration: config)
        let service = OnlineSubtitleService(cacheDirectory: root, urlSession: session)

        TMDBStubProtocol.handler = { req in
            let url = req.url!
            if url.path.hasSuffix("/download") {
                let body = Data(#"{"link":"https://files.example.test/huge.srt"}"#.utf8)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, body)
            }
            let headers = [
                "Content-Type": "text/plain",
                "Content-Length": "\(OnlineSubtitleService.maxSubtitleBytes + 1024)"
            ]
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, Data("1\n00:00:01,000 --> 00:00:02,000\nHi\n".utf8))
        }

        let item = OnlineSubtitleResult(
            id: "1",
            fileId: 1,
            fileName: "huge.srt",
            language: "zh-cn",
            releaseName: "huge.srt",
            downloadCount: 10
        )
        do {
            _ = try await service.download(result: item, mediaKey: "m1", apiKey: "k")
            XCTFail("Expected oversized subtitle download to throw fileTooLarge")
        } catch let error as OnlineSubtitleError {
            XCTAssertEqual(error, .fileTooLarge)
        }
    }

    func testGalleryExpandsSeasonsWithOwnPostersAndSearchReturnsAllSeasons() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-season-expand-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = TMDBMetadataCacheService(cacheDirectory: root)
        let source = NetworkMediaSourceConfig(id: "src-expand", name: "NAS", protocolKind: .smb, host: "nas.invalid", rootPath: "/Video")

        let files = [
            VFSEntry(name: "Sherlock.S01E01.mkv", relativePath: "TV/Sherlock/Sherlock.S01E01.mkv", isDirectory: false, size: 10),
            VFSEntry(name: "Sherlock.S02E01.mkv", relativePath: "TV/Sherlock/Sherlock.S02E01.mkv", isDirectory: false, size: 10),
            VFSEntry(name: "Sherlock.S03E01.mkv", relativePath: "TV/Sherlock/Sherlock.S03E01.mkv", isDirectory: false, size: 10),
            VFSEntry(name: "Dune.2021.mkv", relativePath: "Film/Dune.2021.mkv", isDirectory: false, size: 10)
        ]
        try await service.rememberGallery(source: source, files: files, replaceAll: true)

        // Seed TV show cache + distinct per-season posters & years
        let tvKey = TMDBMetadataCacheService.cacheKey(for: TMDBMetadataCacheService.extractSearchQuery(from: "Sherlock.S01E01.mkv"))
        let tvDir = root.appendingPathComponent(tvKey, isDirectory: true)
        try FileManager.default.createDirectory(at: tvDir, withIntermediateDirectories: true)
        try Data(#"{"tmdbId":19885,"mediaType":"tv","displayTitle":"神探夏洛克","originalTitle":"Sherlock","year":"2010","genres":["悬疑"],"cast":[],"cachedAt":100}"#.utf8)
            .write(to: tvDir.appendingPathComponent("meta.json"))
        try Data("SHOW_POSTER".utf8).write(to: tvDir.appendingPathComponent("poster.jpg"))
        for (season, year) in [(1, "2010"), (2, "2012"), (3, "2014")] {
            let sDir = tvDir.appendingPathComponent("seasons/s\(season)", isDirectory: true)
            try FileManager.default.createDirectory(at: sDir, withIntermediateDirectories: true)
            try Data("S\(season)_POSTER".utf8).write(to: sDir.appendingPathComponent("poster.jpg"))
            try Data("{\"season\":\(season),\"year\":\"\(year)\",\"episodes\":[]}".utf8)
                .write(to: sDir.appendingPathComponent("season.json"))
        }

        // Seed movie cache
        let movieKey = TMDBMetadataCacheService.cacheKey(for: TMDBMetadataCacheService.extractSearchQuery(from: "Dune.2021.mkv"))
        let movieDir = root.appendingPathComponent(movieKey, isDirectory: true)
        try FileManager.default.createDirectory(at: movieDir, withIntermediateDirectories: true)
        try Data(#"{"tmdbId":438631,"mediaType":"movie","displayTitle":"沙丘","originalTitle":"Dune","year":"2021","genres":["科幻"],"cast":[],"cachedAt":50}"#.utf8)
            .write(to: movieDir.appendingPathComponent("meta.json"))
        try Data("MOVIE_POSTER".utf8).write(to: movieDir.appendingPathComponent("poster.jpg"))

        let titles = await service.gallery(sources: [source])
        XCTAssertEqual(titles.count, 2)
        let show = try XCTUnwrap(titles.first(where: \.isSeries))
        XCTAssertEqual(show.seasonNumbers, [1, 2, 3])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(show.posterURL(forSeason: 1))), Data("S1_POSTER".utf8))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(show.posterURL(forSeason: 2))), Data("S2_POSTER".utf8))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(show.posterURL(forSeason: 3))), Data("S3_POSTER".utf8))
        XCTAssertEqual(show.yearText(forSeason: 2), "2012")
        XCTAssertEqual(show.yearText(forSeason: 3), "2014")

        // Home display expansion: 3 season cards + 1 movie card = 4 cards
        let expanded = GalleryDisplayItem.expand(titles)
        XCTAssertEqual(expanded.count, 4)
        let tvCards = expanded.filter(\.isSeries)
        XCTAssertEqual(tvCards.map(\.season), [1, 2, 3])
        XCTAssertEqual(tvCards.map(\.selection.season), [1, 2, 3])

        // Search by Chinese or English title must return ALL 3 season posters in order
        let searchCN = GalleryDisplayItem.search(in: titles, query: "夏洛克", sort: 0)
        XCTAssertEqual(searchCN.map(\.season), [1, 2, 3])
        let searchEN = GalleryDisplayItem.search(in: titles, query: "Sherlock", sort: 0)
        XCTAssertEqual(searchEN.map(\.season), [1, 2, 3])
        // Year descending sort uses per-season years (2014 -> 2012 -> 2010)
        let searchNewest = GalleryDisplayItem.search(in: titles, query: "Sherlock", sort: 1)
        XCTAssertEqual(searchNewest.map(\.season), [3, 2, 1])
    }

    func testFolderOverrideAndLegacySingleEpisodeTVBindingAlignAllEpisodesAndBracketAnimeParsing() async throws {
        // 1. Bracketed anime & 4-digit episode query parsing
        let digimonQ = TMDBMetadataCacheService.extractSearchQuery(
            from: "[Digimon Adventure][02][爆裂進化！グレイモン][1080P][BDRIP][GB] [136FC352].mp4"
        )
        XCTAssertEqual(digimonQ.title, "Digimon Adventure")
        XCTAssertTrue(digimonQ.isTV)

        let narutoV3 = TMDBMetadataCacheService.extractSearchQuery(
            from: "[Naruto][082][Chs_Cht][x264_aac][DVDRip][VFR][1AA958D9][v3].mkv"
        )
        XCTAssertEqual(narutoV3.title, "Naruto")
        XCTAssertTrue(narutoV3.isTV)

        let shippuudenDouble = "[Naruto_Shippuuden][277-278(57-58)][Chs_Cht_Jpn][x264_AAC][1280x720][812431D2].mkv"
        XCTAssertEqual(TMDBMetadataCacheService.extractSearchQuery(from: shippuudenDouble).title, "Naruto Shippuuden")
        XCTAssertEqual(VideoFilenameMetadataParser.extractSeasonEpisode(from: shippuudenDouble)?.episode, 57)

        let conan4Digit = TMDBMetadataCacheService.extractSearchQuery(from: "名侦探柯南.S01E1078.mkv")
        XCTAssertEqual(conan4Digit.title, "名侦探柯南")
        XCTAssertTrue(conan4Digit.isTV)

        // 2. Folder override & legacy single-episode TV item binding align ALL episodes inside the folder
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-folder-align-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = TMDBMetadataCacheService(cacheDirectory: root)
        let source = NetworkMediaSourceConfig(id: "src-align", name: "NAS", protocolKind: .smb, host: "nas.invalid", rootPath: "/Video")
        let sourceKey = GalleryTitle.key(source)

        let saoDir = "Anime/Sword Art Online/SAO_S1"
        let tigerDir = "TV/虎啸龙吟"
        let files = [
            VFSEntry(name: "第01話 「剣の世界」.mkv", relativePath: "\(saoDir)/第01話 「剣の世界」.mkv", isDirectory: false, size: 10),
            VFSEntry(name: "第02話 「ビーター」.mkv", relativePath: "\(saoDir)/第02話 「ビーター」.mkv", isDirectory: false, size: 10),
            VFSEntry(name: "第03話 「赤鼻のトナカイ」.mkv", relativePath: "\(saoDir)/第03話 「赤鼻のトナカイ」.mkv", isDirectory: false, size: 10),
            VFSEntry(name: "虎啸龙吟.E01.1080P.mp4", relativePath: "\(tigerDir)/虎啸龙吟.E01.1080P.mp4", isDirectory: false, size: 10),
            VFSEntry(name: "虎啸龙吟.E02.1080P.mp4", relativePath: "\(tigerDir)/虎啸龙吟.E02.1080P.mp4", isDirectory: false, size: 10),
            VFSEntry(name: "虎啸龙吟.E03.1080P.mp4", relativePath: "\(tigerDir)/虎啸龙吟.E03.1080P.mp4", isDirectory: false, size: 10)
        ]
        try await service.rememberGallery(source: source, files: files, replaceAll: true)

        // Bind SAO_S1 via folder override (Season 1)
        var saoCand = MetadataSearchCandidate(
            provider: .manual, remoteId: UUID().uuidString, mediaType: "tv",
            title: "刀剑神域", year: "2012"
        )
        saoCand.season = 1
        let saoApplied = await service.applyCandidate(saoCand, forFilename: "SAO_S1.mkv", apiKey: nil, folder: (source, saoDir))
        XCTAssertEqual(saoApplied?.displayTitle, "刀剑神域")

        // Simulate legacy single-episode TV binding on ONLY E01 of 虎啸龙吟 (Season 2)
        var tigerCand = MetadataSearchCandidate(
            provider: .manual, remoteId: UUID().uuidString, mediaType: "tv",
            title: "大军师司马懿", year: "2017"
        )
        tigerCand.season = 2
        let tigerApplied = await service.applyCandidate(
            tigerCand,
            forFilename: "虎啸龙吟.E01.1080P.mp4",
            apiKey: nil,
            sourceKey: sourceKey,
            relativePath: "\(tigerDir)/虎啸龙吟.E01.1080P.mp4"
        )
        XCTAssertEqual(tigerApplied?.displayTitle, "大军师司马懿")

        let cold = TMDBMetadataCacheService(cacheDirectory: root)
        let titles = await cold.gallery(sources: [source])
        let saoTitle = try XCTUnwrap(titles.first(where: { $0.title == "刀剑神域" }))
        XCTAssertEqual(saoTitle.seasons[1]?.count, 3, "All 3 episodes inside folder-bound SAO_S1 must align with folder binding")

        let tigerTitle = try XCTUnwrap(titles.first(where: { $0.title == "大军师司马懿" }))
        XCTAssertEqual(tigerTitle.seasons[2]?.count, 3, "All 3 sibling episodes inside 虎啸龙吟 must inherit legacy E01 TV binding")

        // Individual episode resolveCardInfo inside folder must match folder poster identity
        let ep2Card = await cold.resolveCardInfo(
            for: "第02話 「ビーター」.mkv",
            apiKey: nil,
            sourceKey: sourceKey,
            relativePath: "\(saoDir)/第02話 「ビーター」.mkv"
        )
        XCTAssertEqual(ep2Card.displayTitle, "刀剑神域")

        let tigerEp3Card = await cold.resolveCardInfo(
            for: "虎啸龙吟.E03.1080P.mp4",
            apiKey: nil,
            sourceKey: sourceKey,
            relativePath: "\(tigerDir)/虎啸龙吟.E03.1080P.mp4"
        )
        XCTAssertEqual(tigerEp3Card.displayTitle, "大军师司马懿")
    }

    @MainActor
    func testLongSeriesDetailInitAndPrimarySelectionPerformance() {
        let count = 326
        // 逆序构造 326 集（模拟 NAS 未排序目录），验证预编译正则与 O(N) 扫描、详情页 init 均可在毫秒级完成且准确选出第 1 集。
        let entries: [VFSEntry] = (1...count).reversed().map { ep in
            let num = String(format: "%03d", ep)
            let name = "[U2-Rip] Naruto Shippuuden - [\(num)][BDRip][1920x1080][HEVC 10bit FLAC].mkv"
            return VFSEntry(
                name: name,
                relativePath: "Anime/Naruto Shippuuden/Season 01/\(name)",
                isDirectory: false,
                size: 1_500_000_000,
                modifiedAt: nil,
                contentType: "video/x-matroska"
            )
        }

        let start = CFAbsoluteTimeGetCurrent()
        let primary = FolderPosterGridHelper.autoDetailPrimaryVideo(in: entries)
        XCTAssertNotNil(primary)
        XCTAssertTrue(primary?.name.contains("[001]") == true, "Expected episode 1 as primary, got \(primary?.name ?? "nil")")

        // 连续初始化 5 次模拟多次进入/父视图重绘，总耗时应远低于 0.5 秒
        var view: VideoEntryDetailView?
        for _ in 0..<5 {
            view = VideoEntryDetailView(
                entry: primary!,
                siblingEntries: entries,
                sourceLabel: "NAS",
                folderTitle: "Naruto Shippuuden",
                onBack: {},
                onPlay: { _ in }
            )
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertNotNil(view)
        XCTAssertLessThan(elapsed, 0.5, "326-episode detail initialization took too long: \(elapsed)s")
    }

    func testMultiVersionParsingEditionsPartsSortingAndProgressSharing() {
        let qDir = TMDBMetadataCacheService.extractSearchQuery(
            from: "Blade Runner (1982) {edition-Director's Cut} 2160p DV REMUX.mkv"
        )
        let qTheatrical = TMDBMetadataCacheService.extractSearchQuery(
            from: "Blade Runner (1982) {edition-Theatrical Cut} 1080p BluRay.mkv"
        )
        XCTAssertEqual(qDir.title, "Blade Runner")
        XCTAssertEqual(qDir.year, "1982")
        XCTAssertFalse(qDir.isTV)
        XCTAssertEqual(qDir, qTheatrical)

        let qChineseCut = TMDBMetadataCacheService.extractSearchQuery(from: "银翼杀手.导演剪辑版.2160p.mkv")
        XCTAssertEqual(qChineseCut.title, "银翼杀手")

        let hpPart1 = VideoFilenameMetadataParser.parse(filename: "Harry.Potter.Part.1.2010.1080p.mkv")
        XCTAssertNil(hpPart1.partNumber, "Part 1 before year is part of the movie title, not a disc split")

        let titanic1 = VFSEntry(name: "Titanic (1997) Part 1.1080p.mkv", relativePath: "Titanic/Titanic (1997) Part 1.1080p.mkv", isDirectory: false, size: 100)
        let titanic2 = VFSEntry(name: "Titanic (1997) Part 2.1080p.mkv", relativePath: "Titanic/Titanic (1997) Part 2.1080p.mkv", isDirectory: false, size: 200)
        XCTAssertEqual(VideoFilenameMetadataParser.parse(filename: titanic1.name).partNumber, 1)
        XCTAssertEqual(VideoFilenameMetadataParser.parse(filename: titanic2.name).partNumber, 2)
        XCTAssertEqual(VideoFilenameMetadataParser.sortVersions([titanic2, titanic1]).map(\.name), [titanic1.name, titanic2.name])
        XCTAssertFalse(VideoFilenameMetadataParser.canShareProgress(between: titanic1, and: titanic2))

        let v1080 = VFSEntry(name: "Dune.2021.1080p.BluRay.x264.mkv", relativePath: "Movies/1080p/Dune.2021.1080p.BluRay.x264.mkv", isDirectory: false, size: 8_000_000_000)
        let v4kWeb = VFSEntry(name: "Dune.2021.2160p.HDR.WEB-DL.HEVC.mkv", relativePath: "Movies/4K/Dune.2021.2160p.HDR.WEB-DL.HEVC.mkv", isDirectory: false, size: 18_000_000_000)
        let v4kRemux = VFSEntry(name: "Dune.2021.2160p.DoVi.REMUX.HEVC.Atmos.mkv", relativePath: "Movies/REMUX/Dune.2021.2160p.DoVi.REMUX.HEVC.Atmos.mkv", isDirectory: false, size: 65_000_000_000)
        let vImax = VFSEntry(name: "Dune.2021.IMAX.2160p.HDR.mkv", relativePath: "Movies/IMAX/Dune.2021.IMAX.2160p.HDR.mkv", isDirectory: false, size: 25_000_000_000)
        let vDirCut = VFSEntry(name: "Dune.2021.{edition-Director's Cut}.2160p.mkv", relativePath: "Movies/DC/Dune.2021.{edition-Director's Cut}.2160p.mkv", isDirectory: false, size: 40_000_000_000)
        let vAltCut = VFSEntry(name: "Dune.2021.{edition-Alternate Ending}.1080p.mkv", relativePath: "Movies/Alt/Dune.2021.{edition-Alternate Ending}.1080p.mkv", isDirectory: false, size: 9_000_000_000)

        let sorted = VideoFilenameMetadataParser.sortVersions([v1080, v4kWeb, v4kRemux])
        XCTAssertEqual(sorted.map(\.relativePath), [v4kRemux.relativePath, v4kWeb.relativePath, v1080.relativePath])

        XCTAssertTrue(VideoFilenameMetadataParser.canShareProgress(between: v4kRemux, and: v1080))
        XCTAssertTrue(VideoFilenameMetadataParser.canShareProgress(between: vImax, and: v1080))
        XCTAssertFalse(VideoFilenameMetadataParser.canShareProgress(between: vDirCut, and: v1080))
        XCTAssertFalse(VideoFilenameMetadataParser.canShareProgress(between: vAltCut, and: v1080))

        // 规格完全相同的副本自动附带父目录名区分
        let dupA = VFSEntry(name: "Dune.2021.1080p.mkv", relativePath: "FolderA/Dune.2021.1080p.mkv", isDirectory: false, size: 5_000_000_000)
        let dupB = VFSEntry(name: "Dune.2021.1080p.mkv", relativePath: "FolderB/Dune.2021.1080p.mkv", isDirectory: false, size: 5_000_000_000)
        let descriptors = VideoFilenameMetadataParser.versionDescriptors(for: [dupA, dupB])
        XCTAssertEqual(descriptors.count, 2)
        XCTAssertNotEqual(descriptors[0].menuSubtitle, descriptors[1].menuSubtitle)
        XCTAssertTrue(descriptors[0].menuSubtitle.contains("FolderA"))
        XCTAssertTrue(descriptors[1].menuSubtitle.contains("FolderB"))
    }

    func testGalleryRetainsAllMovieAndTVVersionsAndNextEpisodeSkipsSameEpisodeVariants() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-multiversion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let service = TMDBMetadataCacheService(cacheDirectory: root)
        let source = NetworkMediaSourceConfig(id: "nas-mv", name: "NAS", protocolKind: .smb, host: "nas.local", shareName: "Video")

        // 同源内同一电影 3 个不同版本（同一 cacheKey）
        let dune1080 = VFSEntry(name: "Dune.2021.1080p.BluRay.mkv", relativePath: "Film/Dune/Dune.2021.1080p.BluRay.mkv", isDirectory: false, size: 10_000_000_000)
        let dune4k = VFSEntry(name: "Dune.2021.2160p.DoVi.REMUX.mkv", relativePath: "Film/Dune/Dune.2021.2160p.DoVi.REMUX.mkv", isDirectory: false, size: 60_000_000_000)
        let duneDC = VFSEntry(name: "Dune.2021.{edition-Director's Cut}.1080p.mkv", relativePath: "Film/Dune/Dune.2021.{edition-Director's Cut}.1080p.mkv", isDirectory: false, size: 15_000_000_000)

        // 分段电影（Part 1 + Part 2）
        let part1 = VFSEntry(name: "Titanic.1997.Part1.1080p.mkv", relativePath: "Film/Titanic/Titanic.1997.Part1.1080p.mkv", isDirectory: false, size: 4_000_000_000)
        let part2 = VFSEntry(name: "Titanic.1997.Part2.1080p.mkv", relativePath: "Film/Titanic/Titanic.1997.Part2.1080p.mkv", isDirectory: false, size: 4_500_000_000)

        // 电视剧同一集两个画质版本 + 下一集
        let ep1Low = VFSEntry(name: "Orbit.S01E01.1080p.mkv", relativePath: "TV/Orbit/Orbit.S01E01.1080p.mkv", isDirectory: false, size: 2_000_000_000)
        let ep1High = VFSEntry(name: "Orbit.S01E01.2160p.HDR.mkv", relativePath: "TV/Orbit/Orbit.S01E01.2160p.HDR.mkv", isDirectory: false, size: 8_000_000_000)
        let ep2 = VFSEntry(name: "Orbit.S01E02.1080p.mkv", relativePath: "TV/Orbit/Orbit.S01E02.1080p.mkv", isDirectory: false, size: 2_100_000_000)

        try await service.rememberGallery(
            source: source,
            files: [dune1080, dune4k, duneDC, part2, part1, ep1Low, ep1High, ep2],
            replaceAll: true
        )

        let titles = await service.gallery(sources: [source])
        let duneTitle = try XCTUnwrap(titles.first(where: { $0.title == "Dune" }))
        XCTAssertFalse(duneTitle.isSeries)
        XCTAssertEqual(duneTitle.seasons[-1]?.count, 3, "All 3 movie versions must be retained in gallery")
        XCTAssertEqual(duneTitle.seasons[-1]?.first?.relativePath, dune4k.relativePath, "Highest quality version should be primary")

        // 电影 4K 播完后，不应把 1080p 当作下一集推荐到“继续观看”
        let done4k = EpisodeProgressSnapshot(seconds: 7200, duration: 7200, updated: Date())
        let movieRec = NextEpisodeResolver.resolve(for: duneTitle) { file in
            file.relativePath == dune4k.relativePath ? done4k : nil
        }
        XCTAssertEqual(movieRec?.isContinueWatching, false)

        // 分段电影 Part 1 播完后，应自动推进到 Part 2
        let titanicTitle = try XCTUnwrap(titles.first(where: { $0.title == "Titanic" }))
        XCTAssertEqual(titanicTitle.seasons[-1]?.map(\.name), [part1.name, part2.name])
        let partRec = NextEpisodeResolver.resolve(for: titanicTitle) { file in
            file.relativePath == part1.relativePath ? done4k : nil
        }
        XCTAssertEqual(partRec?.isContinueWatching, true)
        XCTAssertEqual(partRec?.entry.relativePath, part2.relativePath)

        // 电视剧同一集双版本折叠：逻辑集数为 2，播完 E01 4K 后直接跳到 E02（不把 E01 1080p 当下一集）
        let orbitTitle = try XCTUnwrap(titles.first(where: { $0.title == "Orbit" }))
        XCTAssertTrue(orbitTitle.isSeries)
        let groups = orbitTitle.logicalEpisodeGroups(inSeason: 1)
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].map(\.relativePath), [ep1High.relativePath, ep1Low.relativePath])
        XCTAssertEqual(groups[1].map(\.relativePath), [ep2.relativePath])
        XCTAssertEqual(orbitTitle.representativeEpisodes(inSeason: 1).map(\.relativePath), [ep1High.relativePath, ep2.relativePath])

        let unwatchedBefore = NextEpisodeResolver.unwatchedLogicalCount(for: orbitTitle, inSeason: 1) { _ in nil }
        XCTAssertEqual(unwatchedBefore, 2)

        let unwatchedAfterEp1 = NextEpisodeResolver.unwatchedLogicalCount(for: orbitTitle, inSeason: 1) { file in
            file.relativePath == ep1High.relativePath ? done4k : nil
        }
        XCTAssertEqual(unwatchedAfterEp1, 1)

        let tvRec = NextEpisodeResolver.resolve(for: orbitTitle) { file in
            file.relativePath == ep1High.relativePath ? done4k : nil
        }
        XCTAssertEqual(tvRec?.isContinueWatching, true)
        XCTAssertEqual(tvRec?.entry.relativePath, ep2.relativePath)

        // nextEpisode 跳过同一集的其他版本
        let rawSeason = orbitTitle.seasons[1] ?? []
        XCTAssertEqual(NextEpisodeResolver.nextEpisode(after: ep1High, in: rawSeason)?.relativePath, ep2.relativePath)
    }

    func testTheatricalMovieBracketNumberNotMisparsedAsTVEpisode() {
        let movieName = "[DBD-Raws][名侦探柯南][剧场版][26][黑铁的鱼影][1080P][BDRip][HEVC-10bit][FLAC].mkv"
        let movieEntry = VFSEntry(
            name: movieName,
            relativePath: "Anime/名侦探柯南/柯南剧场版/[DBD-Raws][名侦探柯南][剧场版][26][黑铁的鱼影][正片+特别篇+特典映像][1080P][BDRip][HEVC-10bit][FLAC][MKV]/\(movieName)",
            isDirectory: false,
            size: 3_768_000_000
        )
        XCTAssertNil(
            VideoFilenameMetadataParser.extractSeasonEpisode(from: movieName),
            "[剧场版][26] must not be treated as Season 1 Episode 26"
        )
        XCTAssertNil(
            VideoFilenameMetadataParser.extractSeasonEpisode(from: movieEntry),
            "Theatrical movie inside 柯南剧场版 must not be treated as Season 1 Episode 26"
        )
        let query = TMDBMetadataCacheService.extractSearchQuery(from: movieName)
        XCTAssertFalse(query.isTV, "Theatrical movie query must be movie, not tv")

        // 同目录内普通番剧方括号编号（无剧场版标识）依然正常解析为剧集
        let animeTV = "[DBD-Raws][Naruto Shippuuden][026][1080P].mkv"
        let parsedTV = VideoFilenameMetadataParser.extractSeasonEpisode(from: animeTV)
        XCTAssertEqual(parsedTV?.season, 1)
        XCTAssertEqual(parsedTV?.episode, 26)
    }

    func testFolderPosterGridMergesDuplicateMovieVersionsByMediaIdentity() {
        let m26DBD = VFSEntry(
            name: "[DBD-Raws][名侦探柯南][剧场版][26][黑铁的鱼影][1080P][BDRip][HEVC-10bit][FLAC].mkv",
            relativePath: "Anime/柯南/[DBD-Raws][名侦探柯南][剧场版][26][黑铁的鱼影][1080P][BDRip][HEVC-10bit][FLAC].mkv",
            isDirectory: false,
            size: 3_510_216_974
        )
        let m26SBSUB = VFSEntry(
            name: "[SBSUB][CONAN][M26][BDRIP][1080P][AVC_AAC][CHS_JP](89470FB8).mkv",
            relativePath: "Anime/柯南/[SBSUB][CONAN][M26][BDRIP][1080P][AVC_AAC][CHS_JP](89470FB8).mkv",
            isDirectory: false,
            size: 1_681_049_148
        )
        let m26SP = VFSEntry(
            name: "[SBSUB][CONAN][M26SP][The_Story_of_Ai_Haibara].mp4",
            relativePath: "Anime/柯南/[SBSUB][CONAN][M26SP][The_Story_of_Ai_Haibara].mp4",
            isDirectory: false,
            size: 962_970_001
        )
        let posterBytes = Data([0xFF, 0xD8, 0xFF])
        let cardInfos: [String: FolderPosterCardInfo] = [
            m26DBD.relativePath: FolderPosterCardInfo(
                posterData: posterBytes, year: "2023", displayTitle: "名侦探柯南：黑铁的鱼影", mediaIdentity: "movie:tmdb:1045944"
            ),
            m26SBSUB.relativePath: FolderPosterCardInfo(
                posterData: posterBytes, year: "2023", displayTitle: "名侦探柯南：黑铁的鱼影", mediaIdentity: "movie:tmdb:1045944"
            ),
            m26SP.relativePath: FolderPosterCardInfo(
                posterData: posterBytes, year: "2023", displayTitle: "名侦探柯南：灰原哀物语", mediaIdentity: "movie:tmdb:1100512"
            )
        ]

        let items = FolderPosterGridHelper.groupedPosterGridItems(
            entries: [m26SBSUB, m26DBD, m26SP],
            cardInfos: cardInfos
        )
        XCTAssertEqual(items.count, 2, "Two copies of Black Iron Submarine should merge into 1 poster card")
        XCTAssertEqual(items[0].primaryEntry.relativePath, m26DBD.relativePath, "Higher-size/bitrate version should be primary")
        XCTAssertTrue(items[0].isMergedMultiVersion)
        XCTAssertEqual(items[0].mergedVideos.map(\.relativePath), [m26DBD.relativePath, m26SBSUB.relativePath])
        XCTAssertEqual(items[1].primaryEntry.relativePath, m26SP.relativePath)
        XCTAssertFalse(items[1].isMergedMultiVersion)
    }

    func testColdLaunchGalleryAndWatchingSummaryScaleFast() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-coldlaunch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let service = TMDBMetadataCacheService(cacheDirectory: root)
        let source = NetworkMediaSourceConfig(id: "nas-perf", name: "NAS", protocolKind: .smb, host: "nas.local", shareName: "Video")

        // 构造 10 部剧（每部 2 季 × 50 集 = 1000 集）+ 100 部电影 = 1100 个文件
        var files: [VFSEntry] = []
        files.reserveCapacity(1100)
        for showIdx in 1...10 {
            for s in 1...2 {
                for ep in 1...50 {
                    let name = String(format: "Series%02d.S%02dE%02d.1080p.HEVC.mkv", showIdx, s, ep)
                    files.append(VFSEntry(name: name, relativePath: "TV/Series\(showIdx)/S\(s)/\(name)", isDirectory: false, size: 1_000_000_000))
                }
            }
        }
        for movieIdx in 1...100 {
            let name = String(format: "Movie%03d.2024.2160p.DV.mkv", movieIdx)
            files.append(VFSEntry(name: name, relativePath: "Movies/\(name)", isDirectory: false, size: 15_000_000_000))
        }
        try await service.rememberGallery(source: source, files: files, replaceAll: true)

        // 模拟冷启动新实例
        let cold = TMDBMetadataCacheService(cacheDirectory: root)
        let t0 = CFAbsoluteTimeGetCurrent()
        let titles = await cold.gallery(sources: [source])
        let galleryElapsed = CFAbsoluteTimeGetCurrent() - t0
        XCTAssertEqual(titles.count, 110)

        // 验证预计算逻辑集数与零进度 O(1) summarize 快路径
        let t1 = CFAbsoluteTimeGetCurrent()
        var totalSeriesUnwatched = 0
        for title in titles {
            let summary = NextEpisodeResolver.summarize(for: title, hasAnyProgress: false) { _ in nil }
            totalSeriesUnwatched += summary.totalUnwatched
        }
        let summaryElapsed = CFAbsoluteTimeGetCurrent() - t1
        XCTAssertEqual(totalSeriesUnwatched, 1000)
        XCTAssertLessThan(summaryElapsed, 0.05, "Zero-progress summarize across 1100 files must stay O(1): \(summaryElapsed)s")
        XCTAssertLessThan(galleryElapsed, 2.5, "Cold-launch gallery for 1100 files took too long: \(galleryElapsed)s")

        // 验证二次冷启动命中 gallery-snapshot.json 单文件快照，1100 个文件毫秒级恢复
        let coldSnapshot = TMDBMetadataCacheService(cacheDirectory: root)
        let t2 = CFAbsoluteTimeGetCurrent()
        let snapshotTitles = await coldSnapshot.gallery(sources: [source])
        let snapshotElapsed = CFAbsoluteTimeGetCurrent() - t2
        XCTAssertEqual(snapshotTitles.count, 110)
        XCTAssertLessThan(snapshotElapsed, 0.15, "Snapshot cold-launch gallery for 1100 files took too long: \(snapshotElapsed)s")
    }

    func testGallerySnapshotColdLaunchHitRelocationAndInvalidation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-snapshot-\(UUID().uuidString)")
        let relocated = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-snapshot-moved-\(UUID().uuidString)")
        let defaults = UserDefaults.standard
        let metaKey = "orbiray.mediaLanguage.metadata"
        let artKey = "orbiray.mediaLanguage.artwork"
        let oldMeta = defaults.string(forKey: metaKey)
        let oldArt = defaults.string(forKey: artKey)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: relocated)
            defaults.set(oldMeta, forKey: metaKey)
            defaults.set(oldArt, forKey: artKey)
        }
        defaults.set("auto", forKey: metaKey)
        defaults.set("auto", forKey: artKey)

        let service = TMDBMetadataCacheService(cacheDirectory: root)
        let source = NetworkMediaSourceConfig(id: "nas-snap", name: "NAS", protocolKind: .smb, host: "nas.local", shareName: "Video")
        let movie = VFSEntry(name: "Dune.2021.2160p.mkv", relativePath: "Movies/Dune.2021.2160p.mkv", isDirectory: false, size: 10_000)
        let ep1 = VFSEntry(name: "Orbit.S01E01.mkv", relativePath: "TV/Orbit/S01/Orbit.S01E01.mkv", isDirectory: false, size: 2_000)
        try await service.rememberGallery(source: source, files: [movie, ep1], replaceAll: true)

        // 手动绑定并写入海报
        let manualMovie = MetadataSearchCandidate(provider: .manual, remoteId: UUID().uuidString, mediaType: "movie", title: "沙丘", year: "2021")
        _ = await service.applyCandidate(manualMovie, forFilename: movie.name, apiKey: nil, sourceKey: GalleryTitle.key(source), relativePath: movie.relativePath)

        // 首次调用生成 gallery-snapshot.json
        let built = await service.gallery(sources: [source])
        XCTAssertEqual(built.count, 2)
        let snapshotFile = root.appendingPathComponent("gallery-snapshot.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshotFile.path), "gallery(sources:) must persist gallery-snapshot.json")

        // 模拟冷启动命中快照
        let cold = TMDBMetadataCacheService(cacheDirectory: root)
        let hit = await cold.gallery(sources: [source])
        XCTAssertEqual(hit, built)

        // 模拟 iOS 重装后沙盒容器 UUID 路径变更：把缓存目录整体搬移到新路径，快照仍命中且路径解析到新容器
        try FileManager.default.copyItem(at: root, to: relocated)
        let movedMatches = root.appendingPathExtension("matches.json")
        if FileManager.default.fileExists(atPath: movedMatches.path) {
            try FileManager.default.copyItem(at: movedMatches, to: relocated.appendingPathExtension("matches.json"))
        }
        defer { try? FileManager.default.removeItem(at: relocated.appendingPathExtension("matches.json")) }
        let relocatedService = TMDBMetadataCacheService(cacheDirectory: relocated)
        let relocatedTitles = await relocatedService.gallery(sources: [source])
        XCTAssertEqual(relocatedTitles.map(\.id), built.map(\.id))
        XCTAssertEqual(relocatedTitles.first(where: { $0.title == "沙丘" })?.year, "2021")

        // 变更 gallery 索引后快照必须自动失效并反映最新条目
        try await cold.rememberGallery(source: source, files: [movie], replaceAll: true)
        let afterRemove = await cold.gallery(sources: [source])
        XCTAssertEqual(afterRemove.count, 1)
        XCTAssertEqual(afterRemove.first?.title, "沙丘")

        // 清空缓存后快照同步清除
        await cold.clearCache()
        let afterClear = await cold.gallery(sources: [source])
        XCTAssertTrue(afterClear.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotFile.path))
    }

    func testFastResolveCardInfoUsesCachedSummaryAndPosterOffline() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-fastcard-\(UUID().uuidString)")
        let defaults = UserDefaults.standard
        let metaKey = "orbiray.mediaLanguage.metadata"
        let artKey = "orbiray.mediaLanguage.artwork"
        let oldMeta = defaults.string(forKey: metaKey)
        let oldArt = defaults.string(forKey: artKey)
        defer {
            try? FileManager.default.removeItem(at: root)
            TMDBStubProtocol.handler = nil
            defaults.set(oldMeta, forKey: metaKey)
            defaults.set(oldArt, forKey: artKey)
        }
        defaults.set("zh-CN", forKey: metaKey)
        defaults.set("zh-CN", forKey: artKey)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TMDBStubProtocol.self]
        let session = URLSession(configuration: config)
        TMDBStubProtocol.handler = { req in
            let url = req.url!
            let body: String
            if url.path.contains("/search/movie") {
                body = #"{"results":[{"id":438631,"title":"沙丘","original_title":"Dune","release_date":"2021-09-15"}]}"#
            } else if url.path.hasSuffix("/movie/438631") {
                body = #"{"title":"沙丘","original_title":"Dune","release_date":"2021-09-15","poster_path":"/dune.jpg","backdrop_path":"/dune_bg.jpg"}"#
            } else if url.path.hasSuffix("/dune.jpg") {
                body = "DUNE_POSTER_BYTES"
            } else {
                body = "HUGE_BACKDROP"
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }

        let service = TMDBMetadataCacheService(cacheDirectory: root, urlSession: session)
        let initial = await service.resolveMetadata(for: "Dune.2021.2160p.mkv", apiKey: "k")
        XCTAssertEqual(initial?.displayTitle, "沙丘")

        // 断网且新建冷服务实例：resolveCardInfo 应直接走轻量缓存快路径，零网络命中海报、标题、年份与电影归组 ID
        TMDBStubProtocol.handler = { _ in
            XCTFail("Fast card path must not hit network for cached movie poster")
            throw URLError(.notConnectedToInternet)
        }
        let cold = TMDBMetadataCacheService(cacheDirectory: root, urlSession: session)
        let card = await cold.resolveCardInfo(for: "Dune.2021.2160p.mkv", apiKey: "k")
        XCTAssertEqual(card.displayTitle, "沙丘")
        XCTAssertEqual(card.year, "2021")
        XCTAssertEqual(card.posterData, Data("DUNE_POSTER_BYTES".utf8))
        XCTAssertEqual(card.mediaIdentity, "movie:tmdb:438631")
    }

    func testAdaptiveLayoutMetricsCoversFoldableOuterAndInnerScreens() {
        // 外屏折叠态（常规 iPhone / 折叠屏外屏竖屏）
        let cover = AdaptiveLayoutMetrics.resolve(width: 393, horizontalSizeClassIsRegular: false)
        XCTAssertEqual(cover.formFactor, .compact)
        XCTAssertFalse(cover.usesSplitDetailHero)
        XCTAssertLessThan(cover.posterTileWidth, 110)
        XCTAssertLessThan(cover.gridColumnMinimum, 110)

        // 折叠屏内屏展开态（iPhone Fold / Duo ~760pt）
        let unfolded = AdaptiveLayoutMetrics.resolve(width: 760, horizontalSizeClassIsRegular: true)
        XCTAssertEqual(unfolded.formFactor, .expanded)
        XCTAssertTrue(unfolded.usesSplitDetailHero)
        XCTAssertGreaterThan(unfolded.posterTileWidth, cover.posterTileWidth)
        XCTAssertGreaterThan(unfolded.gridColumnMinimum, cover.gridColumnMinimum)
        XCTAssertLessThan(unfolded.heroCardWidth * 2, unfolded.containerWidth)

        // 大屏横屏展开态 / iPad Pro
        let large = AdaptiveLayoutMetrics.resolve(width: 1180, horizontalSizeClassIsRegular: true)
        XCTAssertEqual(large.formFactor, .large)
        XCTAssertTrue(large.usesSplitDetailHero)
        XCTAssertGreaterThan(large.shelfItemLimit, cover.shelfItemLimit)

        // 普通 iPhone 横屏（例如 iPhone 16 Pro Max 956×440，宽但高较矮）不得误用超大竖向海报尺寸
        let phoneLandscape = AdaptiveLayoutMetrics.resolve(
            width: 956,
            height: 440,
            horizontalSizeClassIsRegular: true,
            verticalSizeClassIsCompact: true
        )
        XCTAssertEqual(phoneLandscape.formFactor, .expanded)
        XCTAssertTrue(phoneLandscape.usesSplitDetailHero)
        XCTAssertLessThan(phoneLandscape.posterTileWidth, unfolded.posterTileWidth)

        // 异常极小/非有限宽度兜底不崩溃
        let fallback = AdaptiveLayoutMetrics.resolve(width: .nan, horizontalSizeClassIsRegular: false)
        XCTAssertEqual(fallback.formFactor, .compact)
        XCTAssertGreaterThan(fallback.heroCardWidth, 200)
    }

    func testCinemetaSeriesWithTMDBIdLocalizesTitleGenresOverviewAndEpisodesToChinese() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-cinemeta-zh-\(UUID().uuidString)")
        let defaults = UserDefaults.standard
        let metaKey = "orbiray.mediaLanguage.metadata"
        let artKey = "orbiray.mediaLanguage.artwork"
        let oldMeta = defaults.string(forKey: metaKey)
        let oldArt = defaults.string(forKey: artKey)
        defer {
            try? FileManager.default.removeItem(at: root)
            TMDBStubProtocol.handler = nil
            defaults.set(oldMeta, forKey: metaKey)
            defaults.set(oldArt, forKey: artKey)
        }
        defaults.set("zh-CN", forKey: metaKey)
        defaults.set("zh-CN", forKey: artKey)

        // 复现真实 Cinemeta 缓存目录：mediaType == "series", tmdbId == 72645，全英文标题/类型/简介/分集
        let source = NetworkMediaSourceConfig(id: "nas-tk", name: "NAS", protocolKind: .smb, host: "nas.local", shareName: "Video")
        let ep1 = VFSEntry(name: "三国演义.S01E01.mkv", relativePath: "TV/三国演义/三国演义.S01E01.mkv", isDirectory: false, size: 1000)
        let cacheKey = "Cinemeta-tv-tt0108914"
        let entryDir = root.appendingPathComponent(cacheKey, isDirectory: true)
        let seasonDir = entryDir.appendingPathComponent("seasons/s1", isDirectory: true)
        try FileManager.default.createDirectory(at: seasonDir, withIntermediateDirectories: true)

        let metaJSON = """
        {
          "tmdbId": 72645,
          "mediaType": "series",
          "displayTitle": "The Romance of Three Kingdoms",
          "year": "1994",
          "genres": ["Drama", "History", "War"],
          "overview": "In 2nd century China, chaos reigns.",
          "cast": [],
          "episodes": [
            {"season": 1, "episode": 1, "title": "Oath of the Peach Garden", "overview": "English ep1"}
          ],
          "cachedAt": 0,
          "imdbId": "tt0108914"
        }
        """
        try Data(metaJSON.utf8).write(to: entryDir.appendingPathComponent("meta.json"))
        try Data("EN_POSTER".utf8).write(to: entryDir.appendingPathComponent("poster.jpg"))
        let seasonJSON = """
        {"season": 1, "year": "1994", "overview": "English season overview", "episodes": []}
        """
        try Data(seasonJSON.utf8).write(to: seasonDir.appendingPathComponent("season.json"))

        // 写入 Cinemeta 文件夹绑定
        let sourceKey = GalleryTitle.key(source)
        let matchesJSON = """
        {
          "item-\(TMDBMetadataCacheService.cacheKey(for: TMDBMetadataCacheService.extractSearchQuery(from: ep1.name)))": {
            "provider": "Cinemeta",
            "remoteId": "tt0108914",
            "isTV": true
          }
        }
        """
        // 直接按默认 cacheKey 测试（更简洁且同时验证普通缓存路径与 series 类型）
        let defaultKey = TMDBMetadataCacheService.cacheKey(for: TMDBMetadataCacheService.extractSearchQuery(from: ep1.name))
        let defaultEntryDir = root.appendingPathComponent(defaultKey, isDirectory: true)
        try FileManager.default.copyItem(at: entryDir, to: defaultEntryDir)
        _ = matchesJSON

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TMDBStubProtocol.self]
        let session = URLSession(configuration: config)
        TMDBStubProtocol.handler = { req in
            let url = req.url!
            let path = url.path
            let body: String
            if path.hasSuffix("/tv/72645") {
                body = #"{"name":"三国演义","original_name":"三国演义","original_language":"zh","overview":"东汉末年，群雄逐鹿。","genres":[{"id":18,"name":"剧情"},{"id":36,"name":"历史"}],"poster_path":"/zh_tk.jpg"}"#
            } else if path.hasSuffix("/tv/72645/season/1") {
                body = #"{"air_date":"1994-11-04","overview":"群雄逐鹿第一季","poster_path":"/zh_s1.jpg","episodes":[{"episode_number":1,"name":"桃园三结义","overview":"刘关张桃园结义"}]}"#
            } else if path.hasSuffix("/zh_tk.jpg") {
                body = "ZH_POSTER"
            } else if path.hasSuffix("/zh_s1.jpg") {
                body = "ZH_S1_POSTER"
            } else {
                body = "{}"
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }

        let service = TMDBMetadataCacheService(cacheDirectory: root, urlSession: session)
        try await service.rememberGallery(source: source, files: [ep1], replaceAll: true)
        let updated = await service.ensureLocalizedMetadata(
            for: [source],
            apiKey: "test-key",
            targetLanguage: "zh-CN",
            artworkLanguage: "zh-CN"
        )
        XCTAssertGreaterThan(updated, 0)

        let titles = await service.gallery(sources: [source])
        XCTAssertEqual(titles.first?.title, "三国演义")
        XCTAssertEqual(titles.first?.genres, ["剧情", "历史"])

        // 打开详情页时应同时把 series 类型的第 1 季分集标题与简介切换为中文
        let detail = await service.resolveMetadata(
            for: ep1.name,
            apiKey: "test-key",
            folderSeason: 1,
            sourceKey: sourceKey,
            relativePath: ep1.relativePath
        )
        XCTAssertEqual(detail?.displayTitle, "三国演义")
        XCTAssertEqual(detail?.genres, ["剧情", "历史"])
        XCTAssertEqual(detail?.episodes.first(where: { $0.season == 1 && $0.episode == 1 })?.title, "桃园三结义")
        XCTAssertEqual(detail?.posterData, Data("ZH_S1_POSTER".utf8))

        // 断网冷启动仍保持全中文标题与分集
        TMDBStubProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }
        let cold = TMDBMetadataCacheService(cacheDirectory: root, urlSession: session)
        let offlineDetail = await cold.resolveMetadata(
            for: ep1.name,
            apiKey: "test-key",
            folderSeason: 1,
            sourceKey: sourceKey,
            relativePath: ep1.relativePath
        )
        XCTAssertEqual(offlineDetail?.displayTitle, "三国演义")
        XCTAssertEqual(offlineDetail?.episodes.first(where: { $0.season == 1 && $0.episode == 1 })?.title, "桃园三结义")
    }

    func testNextEpisodeResolverRewatchingAlternateVersionIsNotTreatedAsCompleted() {
        let ep4K = VFSEntry(name: "Show.S01E01.2160p.mkv", relativePath: "Show/Show.S01E01.2160p.mkv", isDirectory: false, size: 4000)
        let ep1080 = VFSEntry(name: "Show.S01E01.1080p.mkv", relativePath: "Show/Show.S01E01.1080p.mkv", isDirectory: false, size: 1000)
        let ep2 = VFSEntry(name: "Show.S01E02.2160p.mkv", relativePath: "Show/Show.S01E02.2160p.mkv", isDirectory: false, size: 4000)

        let title = GalleryTitle(
            id: "show-mv",
            sourceKey: "src-mv",
            title: "Test Show",
            year: "2024",
            genres: [],
            poster: nil,
            backdrop: nil,
            added: Date(),
            seasons: [1: [ep4K, ep1080, ep2]]
        )

        let tOld = Date(timeIntervalSince1970: 1000)
        let tNew = Date(timeIntervalSince1970: 2000)
        let snapshots: [String: EpisodeProgressSnapshot] = [
            // 4K version was completed earlier
            ep4K.relativePath: EpisodeProgressSnapshot(seconds: 2400, duration: 2400, updated: tOld),
            // User is now actively rewatching the 1080p version halfway through
            ep1080.relativePath: EpisodeProgressSnapshot(seconds: 1200, duration: 2400, updated: tNew)
        ]

        let summary = NextEpisodeResolver.summarize(
            for: title,
            threshold: 0.90,
            hasAnyProgress: true,
            progress: { snapshots[$0.relativePath] }
        )
        XCTAssertEqual(summary.overall?.entry.relativePath, ep1080.relativePath, "Actively rewatching alternate version must win Continue Watching")
        XCTAssertEqual(summary.totalUnwatched, 2, "Slot with active rewatch on a compatible variant must not be classified as completed")
    }

    func testGallerySearchMatchesCastCollectionsUnscrapedAndSortsByRating() {
        let f1 = VFSEntry(name: "Inception.2010.mkv", relativePath: "Movies/Inception.2010.mkv", isDirectory: false, size: 100)
        let f2 = VFSEntry(name: "The.Dark.Knight.2008.mkv", relativePath: "Movies/The.Dark.Knight.2008.mkv", isDirectory: false, size: 100)
        let f3 = VFSEntry(name: "HomeVideo.2025.mp4", relativePath: "Movies/HomeVideo.2025.mp4", isDirectory: false, size: 100)

        let t1 = GalleryTitle(
            id: "m1", sourceKey: "s", title: "盗梦空间", originalTitle: "Inception", year: "2010",
            genres: ["科幻"], poster: URL(fileURLWithPath: "/tmp/p1.jpg"), backdrop: nil,
            added: Date(timeIntervalSince1970: 10), seasons: [-1: [f1]],
            rating: 8.8, castNames: ["Leonardo DiCaprio", "Christopher Nolan"]
        )
        let t2 = GalleryTitle(
            id: "m2", sourceKey: "s", title: "蝙蝠侠：黑暗骑士", originalTitle: "The Dark Knight", year: "2008",
            genres: ["动作"], poster: URL(fileURLWithPath: "/tmp/p2.jpg"), backdrop: nil,
            added: Date(timeIntervalSince1970: 20), seasons: [-1: [f2]],
            rating: 9.0, castNames: ["Christian Bale", "Christopher Nolan"],
            collectionId: 263, collectionName: "黑暗骑士三部曲"
        )
        let t3 = GalleryTitle(
            id: "m3", sourceKey: "s", title: "HomeVideo", originalTitle: nil, year: "2025",
            genres: [], poster: nil, backdrop: nil,
            added: Date(timeIntervalSince1970: 30), seasons: [-1: [f3]]
        )

        // Cast search returns both Nolan films
        let byCast = GalleryDisplayItem.search(in: [t1, t2, t3], query: "Christopher Nolan", sort: 0)
        XCTAssertEqual(Set(byCast.map(\.title.id)), ["m1", "m2"])

        // Collection search matches Dark Knight Trilogy
        let byCollection = GalleryDisplayItem.search(in: [t1, t2, t3], query: "三部曲", sort: 0)
        XCTAssertEqual(byCollection.map(\.title.id), ["m2"])

        // Unscraped item is searchable instead of silently filtered out
        let byUnscraped = GalleryDisplayItem.search(in: [t1, t2, t3], query: "HomeVideo", sort: 0)
        XCTAssertEqual(byUnscraped.map(\.title.id), ["m3"])

        // Rating sort (sort == 3) ranks 9.0 -> 8.8 (empty query keeps catalog clean to scraped items)
        let byRating = GalleryDisplayItem.search(in: [t1, t2, t3], query: "", sort: 3)
        XCTAssertEqual(byRating.map(\.title.id), ["m2", "m1"])
    }

    func testOnlineSubtitleCacheListsAndClearsPerMediaKey() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbiray-sub-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root); TMDBStubProtocol.handler = nil }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TMDBStubProtocol.self]
        let session = URLSession(configuration: config)
        let service = OnlineSubtitleService(cacheDirectory: root, urlSession: session)

        TMDBStubProtocol.handler = { req in
            let url = req.url!
            if url.path.hasSuffix("/download") {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                        Data(#"{"link":"https://files.example.test/sub.srt"}"#.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    Data("1\n00:00:01,000 --> 00:00:03,000\n你好世界\n".utf8))
        }

        let item = OnlineSubtitleResult(
            id: "s1", fileId: 42, fileName: "Movie.zh-cn.srt",
            language: "zh-cn", releaseName: "Movie.zh-cn.srt", downloadCount: 100
        )
        _ = try await service.download(result: item, mediaKey: "media-A", apiKey: "k")

        let cached = service.cachedSubtitles(for: "media-A")
        XCTAssertEqual(cached.count, 1)
        XCTAssertTrue(service.cachedSubtitles(for: "media-B").isEmpty)

        let statsBefore = await service.cacheStats()
        XCTAssertEqual(statsBefore.fileCount, 1)
        XCTAssertGreaterThan(statsBefore.totalBytes, 0)

        await service.clearCache()
        let statsAfter = await service.cacheStats()
        XCTAssertEqual(statsAfter.fileCount, 0)
        XCTAssertTrue(service.cachedSubtitles(for: "media-A").isEmpty)
    }

    func testTitleWatchingSummaryTracksMoviesMultiSeasonAndMultiPartCompleteness() {
        let now = Date()
        // 1. Movie watched vs unwatched vs half-watched
        let movieEntry = VFSEntry(name: "Dune.2021.mkv", relativePath: "Movies/Dune.2021.mkv", isDirectory: false, size: 100)
        let movie = GalleryTitle(
            id: "movie-dune", sourceKey: "src", title: "Dune", year: "2021", genres: [],
            poster: nil, backdrop: nil, added: now, seasons: [-1: [movieEntry]]
        )
        let movieUnwatched = NextEpisodeResolver.summarize(for: movie, hasAnyProgress: false) { _ in nil }
        XCTAssertFalse(movieUnwatched.isWatched)
        XCTAssertEqual(movieUnwatched.totalUnwatched, 0)

        let movieHalf = NextEpisodeResolver.summarize(for: movie, hasAnyProgress: true) { _ in
            EpisodeProgressSnapshot(seconds: 300, duration: 1000, updated: now)
        }
        XCTAssertFalse(movieHalf.isWatched)

        let movieDone = NextEpisodeResolver.summarize(for: movie, hasAnyProgress: true) { _ in
            EpisodeProgressSnapshot(seconds: 950, duration: 1000, updated: now)
        }
        XCTAssertTrue(movieDone.isWatched)

        // 2. Multi-season series: S1 fully watched, S2 unwatched
        let s1e1 = VFSEntry(name: "Show.S01E01.mkv", relativePath: "Show/S01E01.mkv", isDirectory: false, size: 100)
        let s2e1 = VFSEntry(name: "Show.S02E01.mkv", relativePath: "Show/S02E01.mkv", isDirectory: false, size: 100)
        let s2e2 = VFSEntry(name: "Show.S02E02.mkv", relativePath: "Show/S02E02.mkv", isDirectory: false, size: 100)
        let series = GalleryTitle(
            id: "tv-show", sourceKey: "src", title: "Show", year: "2022", genres: [],
            poster: nil, backdrop: nil, added: now, seasons: [1: [s1e1], 2: [s2e1, s2e2]]
        )
        let s1DoneSummary = NextEpisodeResolver.summarize(for: series, hasAnyProgress: true) { entry in
            entry.relativePath == s1e1.relativePath ? EpisodeProgressSnapshot(seconds: 100, duration: 100, updated: now) : nil
        }
        XCTAssertFalse(s1DoneSummary.isWatched)
        XCTAssertEqual(s1DoneSummary.watchedSeasons, [1])
        XCTAssertEqual(s1DoneSummary.perSeasonUnwatched[1] ?? 0, 0)
        XCTAssertEqual(s1DoneSummary.perSeasonUnwatched[2], 2)

        // 3. Multi-part movie: Part 1 watched + Part 2 unwatched must NOT mark movie watched
        let part1 = VFSEntry(name: "LOTR.2001.1080p.Part1.mkv", relativePath: "Movies/LOTR.2001.1080p.Part1.mkv", isDirectory: false, size: 100)
        let part2 = VFSEntry(name: "LOTR.2001.1080p.Part2.mkv", relativePath: "Movies/LOTR.2001.1080p.Part2.mkv", isDirectory: false, size: 100)
        let multiPartMovie = GalleryTitle(
            id: "movie-lotr", sourceKey: "src", title: "LOTR", year: "2001", genres: [],
            poster: nil, backdrop: nil, added: now, seasons: [-1: [part1, part2]]
        )
        let onlyPart1Done = NextEpisodeResolver.summarize(for: multiPartMovie, hasAnyProgress: true) { entry in
            entry.relativePath == part1.relativePath ? EpisodeProgressSnapshot(seconds: 100, duration: 100, updated: now) : nil
        }
        XCTAssertFalse(onlyPart1Done.isWatched, "Completing Part 1 alone must not mark a 2-part movie watched")

        let bothPartsDone = NextEpisodeResolver.summarize(for: multiPartMovie, hasAnyProgress: true) { _ in
            EpisodeProgressSnapshot(seconds: 100, duration: 100, updated: now)
        }
        XCTAssertTrue(bothPartsDone.isWatched)

        // 4. Multi-version same edition: newer unwatched tombstone on 4K overrides older watched 1080p
        let v1080 = VFSEntry(name: "Blade.2017.1080p.mkv", relativePath: "Movies/Blade.2017.1080p.mkv", isDirectory: false, size: 100)
        let v4k = VFSEntry(name: "Blade.2017.2160p.mkv", relativePath: "Movies/Blade.2017.2160p.mkv", isDirectory: false, size: 200)
        let dualVersionMovie = GalleryTitle(
            id: "movie-blade", sourceKey: "src", title: "Blade", year: "2017", genres: [],
            poster: nil, backdrop: nil, added: now, seasons: [-1: [v1080, v4k]]
        )
        let clearedAfter = NextEpisodeResolver.summarize(for: dualVersionMovie, hasAnyProgress: true) { entry in
            if entry.relativePath == v1080.relativePath {
                return EpisodeProgressSnapshot(seconds: 100, duration: 100, updated: now)
            }
            return EpisodeProgressSnapshot.cleared(at: now.addingTimeInterval(10))
        }
        XCTAssertFalse(clearedAfter.isWatched, "Newer unwatched tombstone on 4K variant must clear watched status of same edition")
    }

    func testDottedExtensionlessServerMovieTitlesPreserveFullName() {
        let q1 = TMDBMetadataCacheService.extractSearchQuery(from: "Dr. Strangelove (1964)")
        XCTAssertEqual(q1.title, "Dr Strangelove")
        XCTAssertEqual(q1.year, "1964")

        let q2 = TMDBMetadataCacheService.extractSearchQuery(from: "Mr. Nobody (2009)")
        XCTAssertEqual(q2.title, "Mr Nobody")
        XCTAssertEqual(q2.year, "2009")

        let parsed = VideoFilenameMetadataParser.parse(filename: "Dr. Strangelove (1964)")
        XCTAssertTrue(parsed.cleanTitle.contains("Strangelove"), "Extensionless server title must not truncate at 'Dr.'")

        // Real video extension must still be stripped cleanly
        let q3 = TMDBMetadataCacheService.extractSearchQuery(from: "Dr.Strangelove.1964.1080p.mkv")
        XCTAssertEqual(q3.year, "1964")
        XCTAssertTrue(q3.title.lowercased().contains("strangelove"))
    }

    func testNextEpisodeResolverMixedSingleAndSplitPartsAndTombstoneMasking() {
        let now = Date()
        // 1. Mixed single-file + CD1/CD2 of the same edition: completing single-file completes the movie
        let single = VFSEntry(name: "LOTR.2001.2160p.mkv", relativePath: "LOTR/LOTR.2001.2160p.mkv", isDirectory: false, size: 8000)
        let cd1 = VFSEntry(name: "LOTR.2001.1080p.CD1.mkv", relativePath: "LOTR/LOTR.2001.1080p.CD1.mkv", isDirectory: false, size: 2000)
        let cd2 = VFSEntry(name: "LOTR.2001.1080p.CD2.mkv", relativePath: "LOTR/LOTR.2001.1080p.CD2.mkv", isDirectory: false, size: 2000)
        let mixedMovie = GalleryTitle(
            id: "movie-mixed", sourceKey: "src", title: "LOTR", year: "2001", genres: [],
            poster: nil, backdrop: nil, added: now, seasons: [-1: [single, cd1, cd2]]
        )
        let singleDone = NextEpisodeResolver.summarize(for: mixedMovie, hasAnyProgress: true) { entry in
            entry.relativePath == single.relativePath ? EpisodeProgressSnapshot(seconds: 1000, duration: 1000, updated: now) : nil
        }
        XCTAssertTrue(singleDone.isWatched, "Completing whole-file version must complete mixed whole+split-disc movie")

        // 2. Split-part TV episode advances Part 1 -> Part 2 before jumping to E02
        let e1p1 = VFSEntry(name: "Show.S01E01.Part1.mkv", relativePath: "Show/Show.S01E01.Part1.mkv", isDirectory: false, size: 1000)
        let e1p2 = VFSEntry(name: "Show.S01E01.Part2.mkv", relativePath: "Show/Show.S01E01.Part2.mkv", isDirectory: false, size: 1000)
        let e2 = VFSEntry(name: "Show.S01E02.mkv", relativePath: "Show/Show.S01E02.mkv", isDirectory: false, size: 1000)
        let splitSeries = GalleryTitle(
            id: "tv-split", sourceKey: "src", title: "Show", year: "2024", genres: [],
            poster: nil, backdrop: nil, added: now, seasons: [1: [e1p1, e1p2, e2]]
        )
        let afterE1P1 = NextEpisodeResolver.summarize(for: splitSeries, hasAnyProgress: true) { entry in
            entry.relativePath == e1p1.relativePath ? EpisodeProgressSnapshot(seconds: 100, duration: 100, updated: now) : nil
        }
        XCTAssertEqual(afterE1P1.overall?.entry.relativePath, e1p2.relativePath, "Completing E01 Part 1 must advance to E01 Part 2")

        // 3. Newer tombstone masks older completed variant in resolve() so Continue Watching does not advance past it
        let e1v1 = VFSEntry(name: "Show.S01E01.1080p.mkv", relativePath: "Show/Show.S01E01.1080p.mkv", isDirectory: false, size: 1000)
        let e1v2 = VFSEntry(name: "Show.S01E01.2160p.mkv", relativePath: "Show/Show.S01E01.2160p.mkv", isDirectory: false, size: 4000)
        let mvSeries = GalleryTitle(
            id: "tv-tombstone", sourceKey: "src", title: "Show", year: "2024", genres: [],
            poster: nil, backdrop: nil, added: now, seasons: [1: [e1v1, e1v2, e2]]
        )
        let afterTombstone = NextEpisodeResolver.summarize(for: mvSeries, hasAnyProgress: true) { entry in
            if entry.relativePath == e1v1.relativePath {
                return EpisodeProgressSnapshot(seconds: 100, duration: 100, updated: now)
            }
            if entry.relativePath == e1v2.relativePath {
                return EpisodeProgressSnapshot.cleared(at: now.addingTimeInterval(20))
            }
            return nil
        }
        XCTAssertEqual(afterTombstone.overall?.isContinueWatching, false, "Newer unwatched tombstone on 4K variant must clear Continue Watching")
        XCTAssertNotEqual(afterTombstone.overall?.entry.relativePath, e2.relativePath, "Newer unwatched tombstone on 4K variant must mask older watched 1080p and not advance to E02")
    }

    func testSanitizedSubtitleFilenameStripsLeadingDotsAndCloudSyncPreservesDismissal() {
        let safe = OnlineSubtitleService.sanitizedSubtitleFilename("..hidden.sub.srt", fileId: 99, language: "zh-cn")
        XCTAssertFalse(safe.hasPrefix("."), "Sanitized subtitle filename must never start with '.'")
        XCTAssertTrue(safe.hasSuffix(".srt"))

        let tDismiss = Date(timeIntervalSince1970: 1000)
        let tBookmark = Date(timeIntervalSince1970: 2000)
        let local = CloudSyncPayload(
            titleFlags: [
                "show-1": TitleUserFlags(bookmarked: false, favorited: false, continueWatchingDismissedAt: tDismiss, updated: tDismiss)
            ],
            updatedAt: tDismiss
        )
        let remote = CloudSyncPayload(
            titleFlags: [
                "show-1": TitleUserFlags(bookmarked: true, favorited: false, continueWatchingDismissedAt: nil, updated: tBookmark)
            ],
            updatedAt: tBookmark
        )
        let merged = CloudSyncMerger.merge(local: local, remote: remote)
        XCTAssertEqual(merged.titleFlags["show-1"]?.bookmarked, true)
        XCTAssertEqual(merged.titleFlags["show-1"]?.continueWatchingDismissedAt, tDismiss, "Bookmark toggle on another device must not wipe continueWatchingDismissedAt")
    }

    func testOnlineSubtitleSeason2EpisodeOnlyFilenameIsNotFalselyFiltered() async {
        final class OSStubProtocol: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                let json = """
                {
                  "data": [
                    {
                      "id": "101",
                      "attributes": {
                        "language": "zh-cn",
                        "download_count": 500,
                        "release": "Awesome.Show.EP05.1080p",
                        "feature_details": { "season_number": 2, "episode_number": 5 },
                        "files": [{ "file_id": 1001, "file_name": "Awesome.Show.EP05.srt" }]
                      }
                    },
                    {
                      "id": "102",
                      "attributes": {
                        "language": "zh-cn",
                        "download_count": 900,
                        "release": "Awesome.Show.S01E05.1080p",
                        "feature_details": { "season_number": 2, "episode_number": 5 },
                        "files": [{ "file_id": 1002, "file_name": "Awesome.Show.S01E05.srt" }]
                      }
                    }
                  ]
                }
                """
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(json.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [OSStubProtocol.self]
        let service = OnlineSubtitleService(
            cacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("orbiray-os-s2-\(UUID().uuidString)"),
            urlSession: URLSession(configuration: cfg)
        )
        let report = await service.search(
            query: "Awesome Show",
            season: 2,
            episode: 5,
            languages: ["zh-cn"],
            apiKey: "dummy-test-key"
        )
        XCTAssertEqual(report.results.map(\.fileId), [1001], "Season 2 episode-only filename (EP05) must survive while explicit S01E05 is rejected")
    }

    @MainActor
    func testHomeCustomizationStoreCollectionsPlaylistsAndSmartFilters() {
        let suiteName = "orbiray.test.home.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = HomeCustomizationStore(defaults: defaults)
        XCTAssertTrue(store.isSectionVisible(.continueWatching))
        store.setSectionVisible(.movies, false)
        XCTAssertFalse(store.isSectionVisible(.movies))
        store.moveSection(.favorites, delta: -1)

        // 自建合集（混编电影与电视剧）与片单
        let col = store.createCustomCollection(name: "科幻神作", initialTitleID: "t1")
        XCTAssertNotNil(col)
        store.toggleTitle("t2", inCustomCollection: col!.id)
        XCTAssertEqual(store.config.customCollections.first?.titleIDs, ["t1", "t2"])

        let pl = store.createPlaylist(name: "周末影单", initialTitleID: "t1")
        XCTAssertNotNil(pl)
        store.toggleTitle("t2", inPlaylist: pl!.id)
        XCTAssertEqual(store.config.libraryPlaylists.first?.titleIDs, ["t1", "t2"])

        // 固定智能筛选与目录
        let filter = LibrarySmartFilter(
            name: "4K HDR 高分电影",
            mediaKind: .movies,
            watchStatus: .unwatched,
            decade: "2020s",
            resolutionTag: "4K",
            hdrOnly: true,
            atmosOrSurroundOnly: true,
            contentRating: "PG-13",
            minRating: 8.0
        )
        store.pinSmartFilter(filter)
        store.pinFolder(name: "纪录片", sourceKey: "local:1", relativePath: "Docs")
        XCTAssertTrue(store.isFolderPinned(sourceKey: "local:1", relativePath: "Docs"))

        // 重新加载 UserDefaults 应完整保留
        let reloaded = HomeCustomizationStore(defaults: defaults)
        XCTAssertFalse(reloaded.isSectionVisible(.movies))
        XCTAssertEqual(reloaded.config.customCollections.count, 1)
        XCTAssertEqual(reloaded.config.libraryPlaylists.count, 1)
        XCTAssertEqual(reloaded.config.pinnedShortcuts.count, 2)

        // 智能筛选规则匹配校验
        let entry4K = VFSEntry(
            name: "Dune.2021.2160p.DV.HDR10.TrueHD.Atmos.mkv",
            relativePath: "Movies/Dune.2021.2160p.DV.HDR10.TrueHD.Atmos.mkv",
            isDirectory: false,
            size: 1024
        )
        let title4K = GalleryTitle(
            id: "t1",
            sourceKey: "local:1",
            title: "沙丘",
            year: "2021",
            genres: ["科幻"],
            poster: nil,
            backdrop: nil,
            added: Date(),
            seasons: [0: [entry4K]],
            rating: 8.4,
            contentRating: "PG-13"
        )
        let item4K = GalleryDisplayItem(title: title4K, season: nil)
        XCTAssertEqual(title4K.releaseDecade, "2020s")
        XCTAssertTrue(title4K.detectedResolutionTags.contains("4K"))
        XCTAssertFalse(title4K.detectedHDRTags.isEmpty)
        XCTAssertFalse(title4K.detectedAudioTags.isEmpty)
        XCTAssertTrue(
            filter.matches(item4K, watching: [:], unwatchedCounts: [:], watchedTitleIDs: [], watchedCardIDs: [])
        )
        XCTAssertFalse(
            filter.matches(item4K, watching: [:], unwatchedCounts: [:], watchedTitleIDs: ["t1"], watchedCardIDs: ["t1"])
        )
    }

    func testNumberPrefixedAndYearInTitleMoviesDoNotMisclassifyAsEpisodes() {
        let movieCases: [(name: String, expectedTitle: String)] = [
            ("300.2006.2160p.BluRay.mkv", "300"),
            ("12.Angry.Men.1957.1080p.mkv", "12 Angry Men"),
            ("28.Days.Later.2002.1080p.mkv", "28 Days Later"),
            ("007.Skyfall.2012.2160p.mkv", "007 Skyfall"),
            ("1408.2007.1080p.mkv", "1408"),
            ("Blade.Runner.2049.2017.2160p.HDR.mkv", "Blade Runner 2049"),
            ("Wonder.Woman.1984.2020.2160p.mkv", "Wonder Woman 1984"),
            ("1917.2019.2160p.mkv", "1917"),
            ("2001.A.Space.Odyssey.1968.2160p.mkv", "2001 A Space Odyssey"),
            ("2012.2009.1080p.mkv", "2012")
        ]
        for (name, expectedTitle) in movieCases {
            let entry = VFSEntry(name: name, relativePath: "Movies/\(name)", isDirectory: false, size: 1024)
            XCTAssertNil(VideoFilenameMetadataParser.extractSeasonEpisode(from: entry), "Movie misclassified as episode: \(name)")
            let q = TMDBMetadataCacheService.extractSearchQuery(from: VideoFilenameMetadataParser.metadataFilename(for: entry))
            XCTAssertFalse(q.isTV, "Movie query unexpectedly marked isTV: \(name)")
            XCTAssertEqual(q.title, expectedTitle, "Unexpected extracted movie title for \(name)")
        }

        // 真正以数字开头的剧集文件仍必须被正确识别为单集
        let realEp1 = VFSEntry(name: "01.mkv", relativePath: "Show/01.mkv", isDirectory: false, size: 1024)
        XCTAssertEqual(VideoFilenameMetadataParser.extractSeasonEpisode(from: realEp1)?.episode, 1)
        let realEp2 = VFSEntry(name: "05集.mkv", relativePath: "Show/05集.mkv", isDirectory: false, size: 1024)
        XCTAssertEqual(VideoFilenameMetadataParser.extractSeasonEpisode(from: realEp2)?.episode, 5)
        let realEp3 = VFSEntry(name: "01.Pilot.2015.mkv", relativePath: "Show/Season 2/01.Pilot.2015.mkv", isDirectory: false, size: 1024)
        XCTAssertEqual(VideoFilenameMetadataParser.extractSeasonEpisode(from: realEp3)?.season, 2)
        XCTAssertEqual(VideoFilenameMetadataParser.extractSeasonEpisode(from: realEp3)?.episode, 1)
    }

    func testAutoDetailPrimaryVideoRecognizesSingleMovieMultiVersionFolder() {
        let entries = [
            VFSEntry(name: "Dune.2021.2160p.DV.mkv", relativePath: "Dune/Dune.2021.2160p.DV.mkv", isDirectory: false, size: 40_000_000_000),
            VFSEntry(name: "Dune.2021.1080p.mkv", relativePath: "Dune/Dune.2021.1080p.mkv", isDirectory: false, size: 12_000_000_000),
            VFSEntry(name: "Dune.2021.zh.srt", relativePath: "Dune/Dune.2021.zh.srt", isDirectory: false, size: 80_000)
        ]
        let primary = FolderPosterGridHelper.autoDetailPrimaryVideo(in: entries)
        XCTAssertEqual(primary?.name, "Dune.2021.2160p.DV.mkv")

        // 包含两部不同电影的合集文件夹仍应返回 nil
        let collectionEntries = [
            VFSEntry(name: "Dune.2021.2160p.mkv", relativePath: "SciFi/Dune.2021.2160p.mkv", isDirectory: false, size: 40_000_000_000),
            VFSEntry(name: "Arrival.2016.2160p.mkv", relativePath: "SciFi/Arrival.2016.2160p.mkv", isDirectory: false, size: 30_000_000_000)
        ]
        XCTAssertNil(FolderPosterGridHelper.autoDetailPrimaryVideo(in: collectionEntries))
    }
}
