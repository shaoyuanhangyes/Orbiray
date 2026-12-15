//! Pure, network-free metadata extraction shared by the server and clients.
use regex::Regex;
use std::sync::LazyLock;

#[derive(Debug, PartialEq)]
pub struct ParsedMediaInfo {
    pub title: String,
    pub year: Option<u16>,
    pub season: Option<u16>,
    pub episode: Option<u16>,
    pub resolution: Option<String>,
    pub hdr: Option<String>,
}

static TAG: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
    r"(?i)(?:^|[\s._\(\[\-])(?:(?P<year>19[0-9]{2}|20[0-9]{2})|S(?P<season>[0-9]{1,3})E(?P<episode>[0-9]{1,4})|(?P<res>480p|720p|1080[pi]|2160p|4320p|4K|8K)|(?P<hdr>HDR10\+?|HDR|DV|Dolby[ ._-]?Vision|HLG)|WEB[ ._-]?DL|Blu[ ._-]?Ray|[xh]26[45]|HEVC|AV1)\b\+?"
).unwrap()
});
static EXT: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)\.(mkv|mp4|mov|m4v|avi|ts|m2ts|wmv|webm|flv|rmvb|mpg|mpeg)$").unwrap()
});

pub fn is_video(path: &str) -> bool {
    EXT.is_match(path)
}

pub fn parse_media_filename(filename: &str) -> ParsedMediaInfo {
    let basename = filename.rsplit(['/', '\\']).next().unwrap_or_default();
    let stem = EXT.replace(basename, "").replace('_', " ");
    let mut result = ParsedMediaInfo {
        title: String::new(),
        year: None,
        season: None,
        episode: None,
        resolution: None,
        hdr: None,
    };
    let mut end = stem.len();
    for groups in TAG.captures_iter(&stem) {
        let tag = groups.get(0).unwrap();
        // Keep numeric titles such as "1917 (2019)" and "2001 A Space Odyssey".
        if groups.name("year").is_some() && stem[..tag.start()].trim().is_empty() {
            continue;
        }
        if tag.start() > 0 {
            end = end.min(tag.start())
        }
        let number = |name: &str| {
            groups
                .name(name)
                .and_then(|m| m.as_str().parse::<u16>().ok())
        };
        if let Some(year) = number("year") {
            result.year = Some(year)
        }
        if let Some(season) = number("season") {
            result.season = Some(season);
            result.episode = number("episode")
        }
        if let Some(res) = groups.name("res") {
            result.resolution = Some(res.as_str().to_ascii_lowercase())
        }
        if let Some(hdr) = groups.name("hdr") {
            let value = hdr.as_str().to_ascii_uppercase();
            if value.starts_with('D') {
                result.hdr = Some("dolby_vision".into())
            } else if result.hdr.is_none() {
                result.hdr = Some(if tag.as_str().ends_with('+') {
                    "hdr10+".into()
                } else {
                    value.to_ascii_lowercase()
                })
            }
        }
    }
    // "Show/Season 01/S01E02.mkv" needs a title shared by all its episodes.
    if result.episode.is_some()
        && TAG.find(&stem).is_some_and(|m| m.start() == 0)
        && let Some(parent) = filename.rsplit(['/', '\\']).skip(1).find(|part| {
            let name = part.to_ascii_lowercase();
            !name.is_empty()
                && !name.starts_with("season ")
                && !(name.starts_with('s')
                    && name.len() > 1
                    && name[1..].bytes().all(|v| v.is_ascii_digit()))
        })
    {
        result.title = parent.replace(['.', '_'], " ");
        return result;
    }
    result.title = stem[..end]
        .trim_matches([' ', '.', '-', '(', '['])
        .replace('.', " ")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    if result.title.is_empty() {
        result.title = stem
    }
    result
}

#[derive(Debug, PartialEq)]
pub struct NfoMetadata {
    pub show_title: Option<String>,
    pub is_episode: bool,
    pub title: String,
    pub original_title: Option<String>,
    pub year: Option<u16>,
    pub overview: Option<String>,
    pub tmdb_id: Option<u64>,
    pub season: Option<u16>,
    pub episode: Option<u16>,
}

pub fn parse_nfo_xml(content: &str) -> Result<NfoMetadata, &'static str> {
    if content.len() > 2 * 1024 * 1024 {
        return Err("NFO too large");
    }
    let opts = roxmltree::ParsingOptions {
        allow_dtd: false,
        nodes_limit: 50000,
        ..Default::default()
    };
    let document =
        roxmltree::Document::parse_with_options(content, opts).map_err(|_| "invalid XML")?;
    let root = document.root_element();
    if !matches!(
        root.tag_name().name(),
        "movie" | "tvshow" | "episodedetails"
    ) {
        return Err("unsupported NFO root");
    }
    let text = |name: &str| {
        root.children()
            .find(|n| n.has_tag_name(name))
            .and_then(|n| n.text())
            .map(str::trim)
            .filter(|s| !s.is_empty())
    };
    for field in ["title", "originaltitle", "showtitle", "plot"] {
        let limit = if field == "plot" { 16384 } else { 1024 };
        if text(field).is_some_and(|v| v.len() > limit) {
            return Err("metadata field too long");
        }
    }
    let tmdb = text("tmdbid").or_else(|| {
        root.children()
            .find(|n| n.has_tag_name("uniqueid") && n.attribute("type") == Some("tmdb"))
            .and_then(|n| n.text())
    });
    Ok(NfoMetadata {
        show_title: text("showtitle").map(str::to_owned),
        is_episode: root.has_tag_name("episodedetails"),
        title: text("title").ok_or("missing title")?.to_owned(),
        original_title: text("originaltitle").map(str::to_owned),
        year: text("year").and_then(|v| v.parse().ok()),
        overview: text("plot").map(str::to_owned),
        tmdb_id: tmdb.and_then(|v| v.trim().parse().ok()),
        season: text("season").and_then(|v| v.parse().ok()),
        episode: text("episode").and_then(|v| v.parse().ok()),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn extract_episode() {
        let info = parse_media_filename("剧集/三体.S01E02.2023.2160p.DV.HDR10.HEVC.MKV");
        assert_eq!(info.title, "三体");
        assert_eq!(
            (info.year, info.season, info.episode),
            (Some(2023), Some(1), Some(2))
        );
        assert_eq!(info.resolution.as_deref(), Some("2160p"));
        assert_eq!(info.hdr.as_deref(), Some("dolby_vision"));
    }
    #[test]
    fn episode_with_directory_title() {
        let info = parse_media_filename("Sample/Season 01/S01E02.mkv");
        assert_eq!(info.title, "Sample");
        assert_eq!((info.season, info.episode), (Some(1), Some(2)));
    }
    #[test]
    fn movie_titles() {
        let info = parse_media_filename("1917 (2019)_4K_HDR10+.mp4");
        assert_eq!(info.title, "1917");
        assert_eq!(info.year, Some(2019));
        assert_eq!(info.hdr.as_deref(), Some("hdr10+"));
        assert_eq!(parse_media_filename("山海.mov").title, "山海");
    }
    #[test]
    fn nfo_uses_direct_children() {
        let n=parse_nfo_xml("<movie><actor><title>ignore</title></actor><title>A &amp; B</title><uniqueid type='tmdb'>42</uniqueid><plot><![CDATA[介绍]]></plot></movie>").unwrap();
        assert_eq!(
            (n.title.as_str(), n.tmdb_id, n.overview.as_deref()),
            ("A & B", Some(42), Some("介绍"))
        );
    }
    #[test]
    fn rejects_invalid_nfo() {
        for input in [
            "<movie>",
            "<movie/>",
            "<unknown/>",
            "<!DOCTYPE movie [<!ENTITY a 'abc'>]><movie><title>&a;</title></movie>",
        ] {
            assert!(parse_nfo_xml(input).is_err())
        }
    }
}
