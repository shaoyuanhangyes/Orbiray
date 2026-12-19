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
        XCTAssertEqual(cached, fakeStill)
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
}
