uniffi::setup_scaffolding!();

#[derive(uniffi::Record)]
pub struct ParsedMediaInfo {
    pub title: String,
    pub year: Option<u16>,
    pub season: Option<u16>,
    pub episode: Option<u16>,
    pub resolution: Option<String>,
    pub hdr: Option<String>,
}
#[derive(uniffi::Record)]
pub struct NfoMetadata {
    pub title: String,
    pub original_title: Option<String>,
    pub year: Option<u16>,
    pub overview: Option<String>,
    pub tmdb_id: Option<u64>,
    pub season: Option<u16>,
    pub episode: Option<u16>,
}
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum ParseError {
    #[error("Invalid NFO: {reason}")]
    InvalidNfo { reason: String },
}
#[uniffi::export]
pub fn parse_media_filename(filename: String) -> ParsedMediaInfo {
    let t = media_core::parse_media_filename(&filename);
    ParsedMediaInfo {
        title: t.title,
        year: t.year,
        season: t.season,
        episode: t.episode,
        resolution: t.resolution,
        hdr: t.hdr,
    }
}
#[uniffi::export]
pub fn parse_nfo_xml(content: String) -> Result<NfoMetadata, ParseError> {
    let n = media_core::parse_nfo_xml(&content).map_err(|reason| ParseError::InvalidNfo {
        reason: reason.into(),
    })?;
    Ok(NfoMetadata {
        title: n.title,
        original_title: n.original_title,
        year: n.year,
        overview: n.overview,
        tmdb_id: n.tmdb_id,
        season: n.season,
        episode: n.episode,
    })
}
