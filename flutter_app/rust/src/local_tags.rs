//! Tags and embedded covers of audio files imported from the phone (not exposed to Dart).

#[derive(Default)]
pub(crate) struct LocalTags {
    pub(crate) title: Option<String>,
    pub(crate) artist: Option<String>,
    pub(crate) duration_sec: Option<f64>,
    pub(crate) cover: Option<(Vec<u8>, &'static str)>,
}

/// Reads ID3 / MP4 / FLAC / Vorbis tags with lofty; a broken file just has none.
pub(crate) fn read_tags(path: &std::path::Path) -> LocalTags {
    use lofty::file::{AudioFile, TaggedFileExt};
    use lofty::picture::{MimeType, PictureType};
    use lofty::tag::Accessor;
    let Ok(f) = lofty::read_from_path(path) else { return LocalTags::default() };
    let tag = f.primary_tag().or_else(|| f.first_tag());
    let clean = |s: Option<std::borrow::Cow<'_, str>>| s.map(|v| v.trim().to_string()).filter(|v| !v.is_empty());
    let cover = tag.and_then(|t| {
        let pics = t.pictures();
        pics.iter()
            .find(|p| p.pic_type() == PictureType::CoverFront)
            .or_else(|| pics.first())
            .map(|p| {
                let ext = match p.mime_type() {
                    Some(MimeType::Png) => "png",
                    Some(MimeType::Bmp) => "bmp",
                    Some(MimeType::Gif) => "gif",
                    _ => "jpg",
                };
                (p.data().to_vec(), ext)
            })
    });
    let secs = f.properties().duration().as_secs_f64();
    LocalTags {
        title: tag.and_then(|t| clean(t.title())),
        artist: tag.and_then(|t| clean(t.artist())),
        duration_sec: (secs > 0.0).then_some(secs),
        cover,
    }
}

/// `<file>.cover` marker path (the real cover has an image extension next to it).
pub(crate) fn cover_path(file: &std::path::Path) -> std::path::PathBuf {
    let mut p = file.as_os_str().to_owned();
    p.push(".cover");
    std::path::PathBuf::from(p)
}

/// Saves the embedded cover next to the file → a file:// URL the app shows; the marker
/// file records "already looked" so files without a cover aren't re-read every time.
pub(crate) fn save_cover(file: &std::path::Path, tags: &LocalTags) -> Option<String> {
    let marker = cover_path(file);
    let _ = std::fs::write(&marker, b"");
    let (bytes, ext) = tags.cover.as_ref()?;
    if bytes.len() > 8 * 1024 * 1024 {
        return None;
    }
    let mut out = marker.into_os_string();
    out.push(format!(".{ext}"));
    let out = std::path::PathBuf::from(out);
    std::fs::write(&out, bytes).ok()?;
    Some(format!("file://{}", out.to_string_lossy()))
}
