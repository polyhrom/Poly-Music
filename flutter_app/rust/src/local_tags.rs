//! Tags and embedded covers of audio files imported from the phone (not exposed to Dart).

const MAX_EMBEDDED_COVER_BYTES: usize = 8 * 1024 * 1024;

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
    let Ok(Ok(f)) = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        lofty::read_from_path(path)
    })) else {
        return LocalTags::default();
    };
    let tag = f.primary_tag().or_else(|| f.first_tag());
    let clean = |s: Option<std::borrow::Cow<'_, str>>| s.map(|v| v.trim().to_string()).filter(|v| !v.is_empty());
    let cover = tag.and_then(|t| {
        let pics = t.pictures();
        pics.iter()
            .find(|p| p.pic_type() == PictureType::CoverFront)
            .or_else(|| pics.first())
            .filter(|p| !p.data().is_empty() && p.data().len() <= MAX_EMBEDDED_COVER_BYTES)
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
        duration_sec: (secs.is_finite() && secs > 0.0).then_some(secs),
        cover,
    }
}

/// `<file>.cover` marker path (the real cover has an image extension next to it).
pub(crate) fn cover_path(file: &std::path::Path) -> std::path::PathBuf {
    let mut p = file.as_os_str().to_owned();
    p.push(".cover");
    std::path::PathBuf::from(p)
}

fn percent_encode_uri_segment(seg: &str, allow_drive_colon: bool) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let b = seg.as_bytes();
    let is_drive = allow_drive_colon && b.len() == 2 && b[0].is_ascii_alphabetic() && b[1] == b':';
    if is_drive {
        return seg.to_string();
    }
    let mut out = String::with_capacity(seg.len());
    for &byte in b {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            out.push(byte as char);
        } else {
            out.push('%');
            out.push(HEX[(byte >> 4) as usize] as char);
            out.push(HEX[(byte & 0x0F) as usize] as char);
        }
    }
    out
}

/// Encodes a local filesystem path as a well-formed RFC 8089 `file:///` URI
/// (with proper third slash on Windows and percent-encoding of spaces/`#`/`%`/Unicode).
pub(crate) fn path_to_file_uri(path: &std::path::Path) -> String {
    let raw = path.to_string_lossy();
    let normalized = raw.replace('\\', "/");
    let stripped = normalized
        .strip_prefix("//?/")
        .unwrap_or(normalized.as_str());
    let mut out = String::from("file:///");
    let mut first = true;
    for seg in stripped.trim_start_matches('/').split('/') {
        if !first {
            out.push('/');
        }
        out.push_str(&percent_encode_uri_segment(seg, first));
        first = false;
    }
    out
}

/// Saves the embedded cover next to the file → a file:// URL the app shows; the marker
/// file records "already looked" so files without a cover aren't re-read every time.
pub(crate) fn save_cover(file: &std::path::Path, tags: &LocalTags) -> Option<String> {
    let marker = cover_path(file);
    let _ = std::fs::write(&marker, b"");
    let (bytes, ext) = tags.cover.as_ref()?;
    if bytes.is_empty() || bytes.len() > MAX_EMBEDDED_COVER_BYTES {
        return None;
    }
    let mut out = marker.into_os_string();
    out.push(format!(".{ext}"));
    let out = std::path::PathBuf::from(out);
    std::fs::write(&out, bytes).ok()?;
    Some(path_to_file_uri(&out))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encodes_windows_and_unix_file_uris_cleanly() {
        assert_eq!(
            path_to_file_uri(std::path::Path::new(r"C:\Users\Alice\My Music\100% #1.mp3.cover.jpg")),
            "file:///C:/Users/Alice/My%20Music/100%25%20%231.mp3.cover.jpg"
        );
        assert_eq!(
            path_to_file_uri(std::path::Path::new("/data/user/0/app/My Song #2.cover.png")),
            "file:///data/user/0/app/My%20Song%20%232.cover.png"
        );
        assert_eq!(
            path_to_file_uri(std::path::Path::new(r"\\?\C:\Music\track.cover.jpg")),
            "file:///C:/Music/track.cover.jpg"
        );
    }
}
