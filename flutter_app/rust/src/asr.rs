//! Offline music transcription. Only completed audio files from the player are accepted.
use std::{fs::File, io::Read, path::Path, sync::LazyLock};
use symphonia::core::{audio::SampleBuffer, errors::Error, io::MediaSourceStream, probe::Hint};
use tinyasr::{Files, Models, Transcription};

const RATE: usize = 16000;
const MAX_SAMPLES: usize = RATE * 60 * 12;

fn unpack(bytes: &[u8]) -> Option<Vec<u8>> {
    let mut data = Vec::new();
    flate2::read::GzDecoder::new(bytes)
        .read_to_end(&mut data)
        .ok()?;
    Some(data)
}

static MODELS: LazyLock<Option<Models>> = LazyLock::new(|| {
    let mut models = Models::load(Files {
        asr: &unpack(include_bytes!("../vendor/tinyasr/en-ru-uk.tzf.gz"))?,
        vad: &unpack(include_bytes!("../vendor/tinyasr/silero_vad.onnx.gz"))?,
    })
    .ok()?;
    models.set_threads(std::thread::available_parallelism().map_or(1, |n| n.get().min(4)));
    Some(models)
});

// Average channels and integrate each output sample over the source frames it
// overlaps. Carry fractional frame weight across packets, including at 44.1 kHz.
fn decode(file: impl symphonia::core::io::MediaSource + 'static) -> Option<Vec<f32>> {
    let stream = MediaSourceStream::new(Box::new(file), Default::default());
    let mut reader = symphonia::default::get_probe()
        .format(
            &Hint::new(),
            stream,
            &Default::default(),
            &Default::default(),
        )
        .ok()?
        .format;
    let (id, mut decoder) = reader.tracks().iter().find_map(|track| {
        let decoder = symphonia::default::get_codecs()
            .make(&track.codec_params, &Default::default())
            .ok()?;
        Some((track.id, decoder))
    })?;
    let mut pcm = Vec::new();
    let mut sum = 0.0;
    let mut weight = 0;
    let mut rate = 0;
    loop {
        let packet = match reader.next_packet() {
            Ok(p) => p,
            Err(Error::IoError(e)) if e.kind() == std::io::ErrorKind::UnexpectedEof => break,
            Err(_) => return None,
        };
        if packet.track_id() != id {
            continue;
        }
        let audio = decoder.decode(&packet).ok()?;
        let spec = *audio.spec();
        let channels = spec.channels.count();
        if channels == 0 || spec.rate == 0 || (rate != 0 && rate != spec.rate as usize) {
            return None;
        }
        rate = spec.rate as usize;
        let mut buf = SampleBuffer::<f32>::new(audio.capacity() as u64, spec);
        buf.copy_interleaved_ref(audio);
        for frame in buf.samples().chunks_exact(channels) {
            let mono = frame.iter().sum::<f32>() / channels as f32;
            let mut remaining = RATE;
            while remaining > 0 {
                let part = remaining.min(rate - weight);
                sum += mono * part as f32;
                weight += part;
                remaining -= part;
                if weight == rate {
                    if pcm.len() == MAX_SAMPLES {
                        return None;
                    }
                    pcm.push(sum / rate as f32);
                    weight = 0;
                    sum = 0.0;
                }
            }
        }
    }
    (pcm.len() >= RATE).then_some(pcm)
}

struct Transcript {
    path: std::path::PathBuf,
    modified: std::time::SystemTime,
    size: u64,
    json: String,
}

pub(crate) async fn transcribe(path: &Path) -> Option<String> {
    // Serialize model work. Reuse the last recording when switching providers
    // or when another lyrics view requested it during recognition.
    static SLOT: LazyLock<std::sync::Arc<tokio::sync::Mutex<Option<Transcript>>>> =
        LazyLock::new(Default::default);
    let mut slot = SLOT.clone().lock_owned().await;
    let path = path.to_owned();
    tokio::task::spawn_blocking(move || {
        let file = File::open(&path).ok()?;
        let meta = file.metadata().ok()?;
        let size = meta.len();
        let modified = meta.modified().ok()?;
        if let Some(last) = slot.as_ref() {
            if last.path == path && last.modified == modified && last.size == size {
                return Some(last.json.clone());
            }
        }
        let pcm = decode(file)?;
        let mut song = Transcription::new_music(MODELS.as_ref()?, &pcm, &[], 4);
        drop(pcm);
        let duration = song.duration();
        let mut words = Vec::new();
        for word in song.by_ref().flatten() {
            if words.len() >= 4096 {
                return None;
            }
            words.push((word.text, word.start, word.end));
        }
        let json = serde_json::to_string(&(duration, words)).ok()?;
        *slot = Some(Transcript {
            path,
            modified,
            size,
            json: json.clone(),
        });
        Some(json)
    })
    .await
    .ok()?
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn stereo_wav_keeps_time_across_packets() {
        let frames = 44_100u32;
        let mut wav = b"RIFF".to_vec();
        wav.extend((36 + frames * 4).to_le_bytes());
        wav.extend(b"WAVEfmt ");
        wav.extend(16u32.to_le_bytes());
        wav.extend(1u16.to_le_bytes());
        wav.extend(2u16.to_le_bytes());
        wav.extend(frames.to_le_bytes());
        wav.extend((frames * 4).to_le_bytes());
        wav.extend(4u16.to_le_bytes());
        wav.extend(16u16.to_le_bytes());
        wav.extend(b"data");
        wav.extend((frames * 4).to_le_bytes());
        for _ in 0..frames {
            wav.extend(16384i16.to_le_bytes());
            wav.extend(0i16.to_le_bytes());
        }
        let pcm = decode(std::io::Cursor::new(wav)).unwrap();
        assert_eq!(pcm.len(), RATE);
        assert!(pcm.iter().all(|v| (*v - 0.25).abs() < 1e-5));
    }

    #[test]
    fn music_model_decodes_silence() {
        let model = MODELS.as_ref().unwrap();
        let pcm = vec![0.0; RATE * 2];
        let mut song = Transcription::new_music(model, &pcm, &[], 4);
        assert!(song.next().is_some());
        assert!(song.position() >= 2.0);
    }
}
