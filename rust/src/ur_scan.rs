use std::collections::HashSet;
use std::sync::Mutex;

use ur::fountain::{Decoder, Part};

use crate::api::vizor::{UrScanProgress, MAX_BATCH_CBOR_BYTES};

const PREFIX: &str = "ur:zcash-sign-batch/";
// A version 40 QR at level L holds at most 4296 alphanumeric characters.
const MAX_MULTIPART_FRAME_BYTES: usize = 4296;
// Allow single-part requests from direct bridge callers up to the same CBOR limit.
const MAX_SINGLE_FRAME_BYTES: usize = PREFIX.len() + 2 * (MAX_BATCH_CBOR_BYTES + 4);
const MAX_FRAGMENTS: usize = 1024;
const MAX_MIXED_PARTS: usize = 256;
const CRC: crc::Crc<u32> = crc::Crc::<u32>::new(&crc::CRC_32_ISO_HDLC);
const INVALID_FRAME: &str = "Invalid animated QR part.";
const MIXED_EXHAUSTED: &str =
    "Too many mixed QR frames. Restart the animation in Vizor to show its original frames.";
const TOO_LARGE: &str = "Vizor signing request exceeds the 80 KiB safety limit.";

static SCAN: Mutex<Option<ScanSession>> = Mutex::new(None);

#[derive(Default)]
struct ScanSession {
    decoder: Decoder,
    sequences: HashSet<u32>,
    mixed_parts: usize,
}

#[derive(Clone, Copy)]
struct Frame {
    sequence: u32,
    count: u32,
    checksum: u32,
}

impl Frame {
    fn read(path: &str, cbor: &[u8]) -> Option<Self> {
        let (sequence_text, count_text) = path.split_once('-')?;
        let mut fields = minicbor::Decoder::new(cbor);
        if fields.array().ok()? != Some(5) {
            return None;
        }
        let sequence = fields.u32().ok()?;
        let count = fields.u32().ok()?;
        let message_bytes = usize::try_from(fields.u32().ok()?).ok()?;
        let checksum = fields.u32().ok()?;
        let fragment_bytes = fields.bytes().ok()?.len();
        if sequence == 0
            || sequence_text.parse::<u32>().ok()? != sequence
            || count_text.parse::<u32>().ok()? != count
            || !(1..=MAX_BATCH_CBOR_BYTES).contains(&message_bytes)
            || fragment_bytes == 0
            || usize::try_from(count).ok()? != message_bytes.div_ceil(fragment_bytes)
            || count as usize > MAX_FRAGMENTS
            || fields.position() != cbor.len()
        {
            return None;
        }
        Some(Self {
            sequence,
            count,
            checksum,
        })
    }
}

fn scan_lock() -> std::sync::MutexGuard<'static, Option<ScanSession>> {
    SCAN.lock().unwrap_or_else(|poison| {
        let mut guard = poison.into_inner();
        *guard = None;
        SCAN.clear_poison();
        guard
    })
}

pub(crate) fn reset() {
    *scan_lock() = None;
}

pub(crate) fn receive(text: &str) -> Result<UrScanProgress, String> {
    if text.len() > MAX_SINGLE_FRAME_BYTES + 64 {
        return Err(TOO_LARGE.to_owned());
    }
    let text = text.trim();
    if text.len() > MAX_SINGLE_FRAME_BYTES {
        return Err(TOO_LARGE.to_owned());
    }
    if !text.is_ascii() {
        return Err(INVALID_FRAME.to_owned());
    }
    let normalized = text.to_ascii_lowercase();
    let payload = normalized
        .strip_prefix(PREFIX)
        .ok_or("Expected a zcash-sign-batch QR from Vizor.")?;
    let result = match payload.split_once('/') {
        None => {
            let (_, bytes) = ur::decode(&normalized).map_err(|_| INVALID_FRAME)?;
            if bytes.is_empty() || bytes.len() > MAX_BATCH_CBOR_BYTES {
                return Err(INVALID_FRAME.to_owned());
            }
            reset();
            complete(bytes)
        }
        Some((path, encoded)) if text.len() <= MAX_MULTIPART_FRAME_BYTES => {
            // Decode Bytewords directly so its legacy URI parser's u16 limit does not
            // truncate a valid fountain sequence number (the wire field is u32).
            let bytes = ur::bytewords::decode(encoded, ur::bytewords::Style::Minimal)
                .map_err(|_| INVALID_FRAME)?;
            let frame = Frame::read(path, &bytes).ok_or(INVALID_FRAME)?;
            receive_multipart(frame, &bytes)?
        }
        Some(_) => return Err(INVALID_FRAME.to_owned()),
    };
    Ok(result)
}

fn receive_multipart(frame: Frame, bytes: &[u8]) -> Result<UrScanProgress, &'static str> {
    let part: Part = minicbor::decode(bytes).map_err(|_| INVALID_FRAME)?;
    let mut scan = scan_lock();
    let session = scan.get_or_insert_with(ScanSession::default);
    if !session.sequences.is_empty() && !session.decoder.validate(&part) {
        return Err("Animated QR part belongs to a different request.");
    }
    let mixed = frame.sequence > frame.count;
    if mixed && session.mixed_parts == MAX_MIXED_PARTS {
        return Err(MIXED_EXHAUSTED);
    }
    if !session.sequences.contains(&frame.sequence) {
        if session.decoder.receive(part).is_err() {
            *scan = None;
            return Err(INVALID_FRAME);
        }
        session.sequences.insert(frame.sequence);
        session.mixed_parts += usize::from(mixed);
    }
    if !session.decoder.complete() {
        return Ok(UrScanProgress {
            complete: false,
            progress: u32::from(session.decoder.progress()),
            cbor: None,
        });
    }
    let result = session.decoder.message();
    // A failed reconstruction must also be recoverable without restarting the app.
    *scan = None;
    let bytes = result
        .ok()
        .flatten()
        .filter(|bytes| CRC.checksum(bytes) == frame.checksum)
        .ok_or("Animated QR assembly failed. Scan the request again.")?;
    Ok(complete(bytes))
}

fn complete(bytes: Vec<u8>) -> UrScanProgress {
    UrScanProgress {
        complete: true,
        progress: 100,
        cbor: Some(bytes),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const UR_TYPE: &str = "zcash-sign-batch";
    static SCAN_TEST: Mutex<()> = Mutex::new(());

    fn frame(sequence: u32, count: u32, message_bytes: u32, checksum: u32, data: &[u8]) -> String {
        let mut encoder = minicbor::Encoder::new(Vec::new());
        encoder
            .array(5)
            .unwrap()
            .u32(sequence)
            .unwrap()
            .u32(count)
            .unwrap();
        encoder
            .u32(message_bytes)
            .unwrap()
            .u32(checksum)
            .unwrap()
            .bytes(data)
            .unwrap();
        let words = ur::bytewords::encode(&encoder.into_writer(), ur::bytewords::Style::Minimal);
        format!("{PREFIX}{sequence}-{count}/{words}")
    }

    fn fixture_parts(message: &[u8], fragment_bytes: usize) -> Vec<String> {
        let mut encoder = ur::Encoder::new(message, fragment_bytes, UR_TYPE).unwrap();
        (0..encoder.fragment_count())
            .map(|_| encoder.next_part().unwrap())
            .collect()
    }

    #[test]
    fn scanner_bounds_frames_recovers_and_round_trips_the_public_request() {
        let _test = SCAN_TEST.lock().unwrap();
        let message =
            hex::decode(include_str!("../../test_vectors/sign_batch_fixture.hex").trim()).unwrap();
        let parts = fixture_parts(&message, 120);
        let send = |frame: &str| crate::api::vizor::receive_vizor_ur_part(frame.to_owned());
        let reset = crate::api::vizor::reset_vizor_scan;
        reset();
        for invalid in [
            "ur:bytes/xx".to_owned(),
            "UR:ZCASH-SIGN-BATCH/☃".to_owned(),
            frame(0, 2, 2, 0, &[1]),
            frame(1, 1025, 1025, 0, &[1]),
            frame(1, 2, u32::MAX, 0, &[1]),
            frame(1, 1, 100, 0, &[1]),
            frame(1, 1, 1, 0, &[]),
            frame(1, 2, 2, 0, &[1]).replace("1-2", "2-2"),
            format!("{PREFIX}1-2/{}", "a".repeat(MAX_MULTIPART_FRAME_BYTES)),
        ] {
            assert!(send(&invalid).is_err(), "{invalid}");
        }
        let oversized = ur::encode(&vec![0; MAX_BATCH_CBOR_BYTES + 1], UR_TYPE);
        assert!(send(&oversized).is_err());
        let initial = send(&parts[0].to_ascii_uppercase()).unwrap();
        assert_eq!(initial.progress, send(&parts[0]).unwrap().progress);
        assert!(send(&frame(1, 2, 2, 0, &[9])).is_err());
        reset();
        assert_eq!(send(&parts[1]).unwrap().progress, initial.progress);
        reset();
        assert!(!send(&frame(1, 2, 2, 0, &[1])).unwrap().complete);
        assert!(send(&frame(2, 2, 2, 0, &[2])).is_err());
        for part in parts[1..].iter().rev() {
            assert!(!send(part).unwrap().complete);
        }
        let result = send(&parts[0]).unwrap();
        assert!(result.complete);
        assert_eq!(result.cbor.as_deref(), Some(message.as_slice()));
        assert_eq!(
            send(&ur::encode(&message, UR_TYPE)).unwrap().cbor,
            Some(message)
        );
    }

    #[test]
    fn mixed_budget_exhaustion_is_visible_and_original_frames_can_recover() {
        let _test = SCAN_TEST.lock().unwrap();
        reset();
        let message: Vec<u8> = (0..400).map(|item| (item % 251) as u8).collect();
        let mut encoder = ur::Encoder::new(&message, 1, UR_TYPE).unwrap();
        let count = encoder.fragment_count();
        assert!(count > MAX_MIXED_PARTS);
        let originals: Vec<_> = (0..count).map(|_| encoder.next_part().unwrap()).collect();

        let mut equations = HashSet::new();
        for _ in 0..MAX_MIXED_PARTS {
            let part = encoder.next_part().unwrap();
            let (_, bytes) = ur::decode(&part).unwrap();
            let equation: Part = minicbor::decode(&bytes).unwrap();
            let mut indexes = equation.indexes();
            indexes.sort_unstable();
            equations.insert(indexes);
            let progress = receive(&part).unwrap();
            assert!(!progress.complete);
            if scan_lock().as_ref().unwrap().mixed_parts < MAX_MIXED_PARTS {
                assert_eq!(receive(&part).unwrap().progress, progress.progress);
            }
        }
        assert!(equations.len() < MAX_MIXED_PARTS);
        let over = encoder.next_part().unwrap();
        assert_eq!(receive(&over).unwrap_err(), MIXED_EXHAUSTED);
        assert_eq!(scan_lock().as_ref().unwrap().mixed_parts, MAX_MIXED_PARTS);
        let mut completed = None;
        for original in &originals {
            if let Some(result) = receive(original).unwrap().cbor {
                completed = Some(result);
                break;
            }
        }
        assert_eq!(completed.as_deref(), Some(message.as_slice()));

        reset();
        assert!(!receive(&over).unwrap().complete);
        reset();
    }

    #[test]
    fn frame_geometry_detects_impossible_padding_and_accepts_u32_sequence() {
        let raw = frame(u32::MAX, 2, 3, 0, &[1, 2]);
        let (path, words) = raw.strip_prefix(PREFIX).unwrap().split_once('/').unwrap();
        let bytes = ur::bytewords::decode(words, ur::bytewords::Style::Minimal).unwrap();
        assert_eq!(Frame::read(path, &bytes).unwrap().sequence, u32::MAX);
    }
}
