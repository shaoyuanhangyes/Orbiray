import MediaCoreFFI

let episode = parseMediaFilename(filename: "剧集/三体.S01E02.2023.2160p.DV.HDR10.HEVC.MKV")
precondition(episode.title == "三体" && episode.season == 1 && episode.episode == 2)
precondition(episode.hdr == "dolby_vision")
let movie = try parseNfoXml(content: "<movie><title>山海</title><tmdbid>42</tmdbid></movie>")
precondition(movie.title == "山海" && movie.tmdbId == 42)
do {
    _ = try parseNfoXml(content: "<broken>")
    fatalError("Malformed NFO was accepted")
} catch is ParseError {
    print("Swift ↔ Rust OK: episode, movie metadata, invalid XML")
}
