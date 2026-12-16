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
            if path.hasSuffix("/tv/1399") { return ok(#"{"name":"权力的游戏","first_air_date":"2011-04-17","poster_path":"/show.jpg"}"#) }
            if let r = path.range(of: "/season/") {
                let n = path[r.upperBound...]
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

        // 断网冷启动仍能读到各季独立海报
        TMDBStubProtocol.handler = nil
        let cold = TMDBMetadataCacheService(cacheDirectory: tempRoot, urlSession: session)
        let coldS5 = await cold.resolveMetadata(for: "Game.of.Thrones.S05E03.mkv", apiKey: nil)
        XCTAssertEqual(coldS5?.posterData, Data("SEASON5".utf8))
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
