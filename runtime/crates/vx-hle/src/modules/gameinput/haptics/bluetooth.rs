//! DualSense Bluetooth audio, carried by the existing pad reader.
//! Report layouts: Kodzinho/DualSense-Bluetooth-Audio (Full39, 7de4806)
//! and boykopovar/AnyPS5 issue 2056 (haptic-only 0x32). No system audio
//! capture. The mixer supplies two independent streams at 48 kHz.

use super::super::playstation::{self, AudioPacket};
use opus_pure::{Application, OpusEncoder, RateControl};
use std::sync::atomic::Ordering;
use std::sync::mpsc::{self, SyncSender};
use std::time::{Duration, Instant};

const BLOCK: usize = 512;
const TICK: Duration = Duration::from_nanos(10_666_667);
const DEPTH: u8 = 32;
type Report = [u8; 547];
type Frame = [f32; 2];

// DualSense speaker hardware uses 0x3d..0x64 for nonzero volume
// (Linux hid-playstation, dualsense_output_worker). Zero mutes playback.
fn speaker_byte(percent: u8) -> u8 {
    if percent == 0 {
        0
    } else {
        (0x3d + (u16::from(percent.min(100)) * (0x64 - 0x3d) + 50) / 100) as u8
    }
}

#[derive(Default)]
struct Stream {
    seq: u8,
    block: u8,
    volume: Option<u8>,
}

impl Stream {
    // Windows wants the descriptor's full length even for a shorter report.
    fn finish(&mut self, mut report: Report, length: usize) -> Report {
        report[1] = self.seq << 4;
        self.seq = self.seq.wrapping_add(1);
        let crc = playstation::crc32(&[&[0xa2], &report[..length - 4]]);
        report[length - 4..length].copy_from_slice(&crc.to_le_bytes());
        report
    }

    fn setup(&mut self, speaker_volume: Option<u8>) -> Report {
        self.volume = speaker_volume;
        let mut r = [0; 547];
        r[..4].copy_from_slice(&[0x32, 0, 0x90, 0x3f]);
        // Select the haptic audio stream. Leave microphone, headphones,
        // lights, and adaptive triggers under their existing owners.
        r[4] = 0x02;
        if let Some(volume) = speaker_volume {
            r[4] |= 0xa0; // allow speaker volume and speaker output path
            r[5] = 0x80; // audio control 2
            r[9] = volume;
            r[41] = 3;
        }
        self.finish(r, 142)
    }

    // The setup report selects the output path once. Subsequent volume
    // changes must leave that path, the actuator stream and its clock alone.
    fn update_volume(&mut self, volume: u8) -> Option<Report> {
        if self.volume? == volume {
            return None;
        }
        self.volume = Some(volume);
        let mut r = [0; 547];
        r[..5].copy_from_slice(&[0x32, 0, 0x90, 0x3f, 0x20]);
        r[9] = volume;
        Some(self.finish(r, 142))
    }

    fn actuators(&mut self, h: &[Frame; BLOCK], gain: f32) -> Report {
        let mut r = [0; 547];
        r[..5].copy_from_slice(&[0x32, 0, 0x91, 7, 0xfe]);
        r[5..10].fill(DEPTH);
        self.block = self.block.wrapping_add(1);
        r[10..13].copy_from_slice(&[self.block, 0x92, 64]);
        downsample(h, gain, &mut r[13..77]);
        self.finish(r, 142)
    }

    fn combined(
        &mut self,
        encoder: &mut OpusEncoder,
        h: &[Frame; BLOCK * 2],
        s: &[Frame; BLOCK * 2],
        gain: f32,
    ) -> Option<Report> {
        let mut r = [0; 547];
        r[..5].copy_from_slice(&[0x39, 0, 0x91, 6, 0x7e]);
        r[5..9].fill(DEPTH);
        self.block = self.block.wrapping_add(2);
        r[9..12].copy_from_slice(&[self.block, 0xd2, 64]);
        downsample(h, gain, &mut r[12..140]);
        r[140..142].copy_from_slice(&[0xd3, 200]);
        for (src, packet) in s.chunks_exact(BLOCK).zip(r[142..542].chunks_exact_mut(200)) {
            // The pad clocks 512 source frames per 480-frame Opus packet.
            // Interpolate across each interval, preserving stereo.
            let mut pcm = [0.0; 960];
            for (i, dst) in pcm.chunks_exact_mut(2).enumerate() {
                let j = i * 16 / 15;
                let frac = (i * 16 % 15) as f32 / 15.0;
                for ch in 0..2 {
                    let sample = src[j][ch] + frac * (src[j + 1][ch] - src[j][ch]);
                    dst[ch] = if sample.is_finite() {
                        sample.clamp(-1.0, 1.0)
                    } else {
                        0.0
                    };
                }
            }
            if encoder.encode(&pcm, 480, packet).ok()? != packet.len() {
                return None;
            }
        }
        Some(self.finish(r, 547))
    }
}

fn encoder() -> Option<OpusEncoder> {
    let mut enc = OpusEncoder::new(48_000, 2, Application::RestrictedLowDelay).ok()?;
    enc.rate_control = RateControl::Cbr;
    enc.bitrate_bps = 160_000;
    enc.complexity = 5;
    Some(enc)
}

fn downsample(src: &[Frame], gain: f32, dst: &mut [u8]) {
    // Average each group of 16 samples before decimating to 3 kHz.
    for (group, pair) in src.chunks_exact(16).zip(dst.chunks_exact_mut(2)) {
        for ch in 0..2 {
            let v = group.iter().map(|f| f[ch]).sum::<f32>() * (gain / 16.0);
            pair[ch] = (v.clamp(-1.0, 1.0) * 127.0).round() as i8 as u8;
        }
    }
}

fn running() -> bool {
    super::ACTIVE.load(Ordering::Acquire) && !super::STOPPING.load(Ordering::Acquire)
}

pub(super) fn try_play() -> bool {
    let Some(tx) = playstation::bluetooth_audio() else {
        return false;
    };
    if !running() {
        return false;
    }
    let speaker = super::speaker_enabled();
    let mut stream = Stream::default();
    let mut enc = if speaker { encoder() } else { None };
    let (done, ack) = mpsc::sync_channel(1);
    // Never block a mixer or input callback. Only this playback thread waits.
    let send = |bytes| send_report(&tx, &done, &ack, bytes);
    let mut h = [[0.0; 2]; BLOCK * 2];
    let mut s = [[0.0; 2]; BLOCK * 2];
    if speaker && enc.is_none() {
        tracing::warn!("controller audio: Opus encoder unavailable");
        return false;
    }
    let volume = speaker.then(|| speaker_byte(super::bluetooth_volume()));
    if !send(stream.setup(volume)) {
        return false;
    }
    // Require a successful write of a real audio report before moving
    // phone or scanner audio off the main output.
    let first = match enc.as_mut() {
        Some(e) => stream.combined(e, &h, &s, 0.0),
        None => Some(stream.actuators(&[[0.0; 2]; BLOCK], 0.0)),
    };
    if !first.is_some_and(send) {
        tracing::warn!("controller audio: Bluetooth startup failed, keeping the main audio path");
        return false;
    }
    if !running() || speaker != super::speaker_enabled() {
        return false;
    }
    let mut level = super::SpeakerLevel::from_env();
    super::set_output_active(true);
    tracing::info!(
        speaker,
        speaker_volume_byte = volume,
        speaker_gain_db = level.db,
        "controller audio: DualSense Bluetooth stream ready"
    );
    let mut next = Instant::now() + if speaker { TICK * 2 } else { TICK };
    let mut half = false;
    let mut tail = false;
    let mut reports = 0u32;
    let mut with_speaker = 0u32;
    let mut since = Instant::now();
    // Retry notifications can arrive during setup or when a second pad
    // connects. Only a speaker route change requires a new report format.
    while running() {
        std::thread::sleep(next.saturating_duration_since(Instant::now()));
        if !running() || speaker != super::speaker_enabled() {
            break;
        }
        next += TICK;
        // A stall must never cause a burst of stale audio writes.
        if next < Instant::now() {
            next = Instant::now() + TICK;
        }
        // Keep both halves of a voice report at the same volume. At zero
        // drain the stream as silence so unmuting cannot replay old speech.
        if speaker && !half {
            let volume = speaker_byte(super::bluetooth_volume());
            if let Some(update) = stream.update_volume(volume) {
                if !send(update) {
                    break;
                }
                tracing::info!(
                    speaker_volume_byte = volume,
                    "controller audio: Bluetooth speaker level"
                );
            }
            level.volume = if volume == 0 { 0.0 } else { 1.0 };
        }
        let start = if half { BLOCK } else { 0 };
        let (_, n) = super::pop_audio(
            &mut h[start..start + BLOCK],
            &mut s[start..start + BLOCK],
            &mut level,
        );
        let gain = f32::from_bits(super::GAIN.load(Ordering::Relaxed));
        let report = if half {
            half = false;
            tail |= n > 0;
            let Some(frame) = enc.as_mut().and_then(|e| stream.combined(e, &h, &s, gain)) else {
                tracing::warn!("controller audio: Bluetooth encoding failed");
                break;
            };
            with_speaker += 1;
            frame
        } else if speaker && (n > 0 || tail) {
            // Collect the second half next tick. Include a final silent
            // packet pair to drain the codec's lookahead after a short call.
            half = true;
            tail = n > 0;
            continue;
        } else {
            stream.actuators(h.first_chunk::<BLOCK>().unwrap(), gain)
        };
        if !send(report) {
            break;
        }
        reports += 1;
        if since.elapsed() >= Duration::from_secs(10) {
            if super::LOG.load(Ordering::Relaxed) {
                let meter = std::mem::take(&mut level.meter);
                tracing::info!(
                    reports,
                    with_speaker,
                    speaker_input_peak = meter.input_peak,
                    speaker_output_peak = meter.output_peak,
                    speaker_limited = meter.limited,
                    speaker_over_full_scale = meter.over_full_scale,
                    "controller audio: Bluetooth, last 10 s"
                );
            }
            reports = 0;
            with_speaker = 0;
            since = Instant::now();
        }
    }
    super::set_output_active(false);
    if running() && speaker == super::speaker_enabled() {
        tracing::warn!("controller audio: Bluetooth stream interrupted, returning to main audio");
    }
    true
}

fn send_report(
    tx: &SyncSender<AudioPacket>,
    done: &SyncSender<bool>,
    ack: &mpsc::Receiver<bool>,
    bytes: Report,
) -> bool {
    let packet = AudioPacket {
        bytes,
        queued: Instant::now(),
        done: done.clone(),
    };
    tx.try_send(packet).is_ok() && ack.recv_timeout(Duration::from_millis(120)) == Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use opus_pure::OpusDecoder;

    fn check_crc(report: &Report, len: usize) {
        let expected = playstation::crc32(&[&[0xa2], &report[..len - 4]]);
        assert_eq!(&report[len - 4..len], &expected.to_le_bytes());
        assert!(report[len..].iter().all(|&b| b == 0));
    }

    #[test]
    fn speaker_volume_preserves_existing_profiles_and_maps_only_valid_percentages() {
        let preset = |raw| speaker_byte(super::super::bluetooth_preset(raw));
        for raw in [
            None,
            Some(""),
            Some("-5"),
            Some("0"),
            Some("101"),
            Some("loud"),
        ] {
            assert_eq!(preset(raw), 0x50);
        }
        assert_eq!(preset(Some("1")), 0x3d);
        assert_eq!(preset(Some(" 80 ")), 0x5c);
        assert_eq!(preset(Some("100")), 0x64);
        assert_eq!(speaker_byte(0), 0);
        assert_eq!(speaker_byte(u8::MAX), 0x64);
    }

    #[test]
    fn changing_live_volume_only_writes_the_speaker_and_preserves_actuator_clock() {
        let mut stream = Stream::default();
        stream.setup(None);
        assert!(stream.update_volume(0x5c).is_none());
        stream.setup(Some(0x5c));
        assert!(stream.update_volume(0x5c).is_none());
        let h = [[0.25, -0.5]; BLOCK];
        let before = stream.actuators(&h, 1.0);
        for value in [0, 0x64, 0x5c] {
            let r = stream.update_volume(value).unwrap();
            check_crc(&r, 142);
            assert_eq!(&r[2..10], &[0x90, 0x3f, 0x20, 0, 0, 0, 0, value]);
            assert!(r[10..138].iter().all(|&b| b == 0));
            assert!(stream.update_volume(value).is_none());
        }
        let after = stream.actuators(&h, 1.0);
        assert_eq!(after[10], before[10].wrapping_add(1));
        assert_eq!(&after[11..138], &before[11..138]);
    }

    #[test]
    fn setup_leaves_mic_triggers_and_lights_alone() {
        let baseline = Stream::default().setup(Some(0x50));
        for volume in [Some(0x5c), Some(0x64), None] {
            let r = Stream::default().setup(volume);
            assert_eq!(r[0], 0x32);
            assert_eq!(r[4], if volume.is_some() { 0xa2 } else { 0x02 });
            assert_eq!(r[5], if volume.is_some() { 0x80 } else { 0 });
            assert_eq!(r[9], volume.unwrap_or(0));
            assert_eq!(r[41], if volume.is_some() { 3 } else { 0 });
            if volume.is_some() {
                // Only the speaker volume byte and its CRC may change.
                assert_eq!(r[..9], baseline[..9]);
                assert_eq!(r[10..138], baseline[10..138]);
            }
            assert_eq!(r[10..41], [0; 31]);
            check_crc(&r, 142);
        }
    }

    #[test]
    fn short_packet_filters_and_saturates_actuators_and_wraps_counters() {
        let mut stream = Stream {
            seq: 15,
            block: 255,
            ..Stream::default()
        };
        let mut h = [[1.0, -0.5]; BLOCK];
        for pair in h[..16].chunks_exact_mut(2) {
            pair[0] = [1.0, -1.0];
            pair[1] = [-1.0, 1.0];
        }
        let r = stream.actuators(&h, 2.0);
        assert_eq!(&r[..5], &[0x32, 0xf0, 0x91, 7, 0xfe]);
        assert_eq!(&r[10..17], &[0, 0x92, 64, 0, 0, 127, 129]);
        assert_eq!(&r[75..77], &[127, 129]);
        check_crc(&r, 142);
        let next = stream.actuators(&h, 0.0);
        assert_eq!(next[1], 0);
        assert_eq!(next[10], 1);
        assert_eq!(next[13..77], [0; 64]);
    }

    #[test]
    fn bluetooth_voice_is_two_decodable_packets_and_never_uses_motor_gain() {
        let mut enc = encoder().unwrap();
        let mut decoder = OpusDecoder::new(48_000, 2).unwrap();
        let mut stream = Stream::default();
        let mut s = [[0.0; 2]; BLOCK * 2];
        let h = [[0.25, -0.5]; BLOCK * 2];
        // Real startup also sends silence through the exact same encoder.
        let first = stream.combined(&mut enc, &h, &s, 2.0).unwrap();
        check_crc(&first, 547);
        for f in s.chunks_mut(96) {
            f[..12].fill([0.3; 2]);
        }
        s[3][0] = f32::NAN;
        let r = stream.combined(&mut enc, &h, &s, 0.0).unwrap();
        assert_eq!(&r[0..5], &[0x39, 0x10, 0x91, 6, 0x7e]);
        assert_eq!(&r[9..12], &[4, 0xd2, 64]);
        assert_eq!(r[12..140], [0; 128]);
        assert_eq!(&r[140..142], &[0xd3, 200]);
        check_crc(&r, 547);
        let mut pcm = [0.0; 960];
        for report in [&first, &r] {
            for packet in report[142..542].chunks_exact(200) {
                assert_eq!(decoder.decode(packet, 480, &mut pcm).unwrap(), 480);
                assert!(pcm.iter().all(|v| v.is_finite()));
                assert_eq!(pcm.iter().any(|v| v.abs() > 0.005), report[1] == 0x10);
            }
        }
    }

    #[test]
    fn bluetooth_speaker_gain_survives_opus_without_changing_actuator_bytes() {
        fn decoded_level(db: &str) -> (f64, [u8; 128]) {
            let mut level = super::super::SpeakerLevel::new(Some(db));
            let mut enc = encoder().unwrap();
            let mut decoder = OpusDecoder::new(48_000, 2).unwrap();
            let mut stream = Stream::default();
            let mut energy = 0.0;
            let mut count = 0;
            let mut motors = [0; 128];
            let h = [[0.08, -0.12]; BLOCK * 2];
            // Steady, quiet 750 Hz signal with 16 complete cycles per report.
            let tone: [Frame; BLOCK * 2] = std::array::from_fn(|i| {
                [0.08 * (i as f32 * std::f32::consts::TAU / 64.0).sin(); 2]
            });
            for i in 0..5 {
                let mut voice = tone;
                level.apply(&mut voice);
                let r = stream.combined(&mut enc, &h, &voice, 1.5).unwrap();
                check_crc(&r, 547);
                motors.copy_from_slice(&r[12..140]);
                for packet in r[142..542].chunks_exact(200) {
                    let mut pcm = [0.0; 960];
                    assert_eq!(decoder.decode(packet, 480, &mut pcm).unwrap(), 480);
                    // Skip codec startup when measuring the decoded RMS.
                    if i != 0 {
                        energy += pcm.iter().map(|&x| f64::from(x).powi(2)).sum::<f64>();
                        count += pcm.len();
                    }
                }
            }
            assert_eq!(level.meter.limited, 0);
            ((energy / count as f64).sqrt(), motors)
        }
        let (baseline, normal_motors) = decoded_level("0");
        let (boosted, louder_motors) = decoded_level("6");
        assert_eq!(normal_motors, louder_motors);
        assert!(normal_motors.iter().any(|&v| v != 0));
        assert!(baseline > 0.01);
        let gain_db = 20.0 * (boosted / baseline).log10();
        eprintln!("Decoded Bluetooth speaker RMS {baseline:.5} -> {boosted:.5}, {gain_db:.2} dB");
        assert!((gain_db - 6.0).abs() < 0.6, "decoded gain {gain_db} dB");
    }

    #[test]
    fn continuous_voice_preserves_packet_lengths_across_counter_wrap() {
        let mut enc = encoder().unwrap();
        let mut stream = Stream::default();
        let mut s = [[0.0; 2]; BLOCK * 2];
        let h = [[0.0; 2]; BLOCK * 2];
        let started = Instant::now();
        for i in 1..=128 {
            // Sparse impulses exercise the encoder's transitions to silence.
            s.fill([0.0; 2]);
            if i % 4 != 0 {
                s[i * 3] = [0.2; 2];
            }
            let r = stream.combined(&mut enc, &h, &s, 1.0).unwrap();
            assert_eq!(r[9], (2 * i) as u8);
            assert_eq!(r[141], 200);
            check_crc(&r, 547);
        }
        eprintln!(
            "128 Bluetooth reports, 2731 ms of input, encoded and verified in {:?}",
            started.elapsed()
        );
    }

    #[test]
    fn failed_or_disconnected_reader_does_not_acknowledge_audio() {
        let (tx, rx) = mpsc::sync_channel::<AudioPacket>(1);
        let (done, ack) = mpsc::sync_channel(1);
        let reader = std::thread::spawn(move || {
            for success in [true, false] {
                let packet = rx.recv().unwrap();
                packet.done.try_send(success).unwrap();
            }
        });
        assert!(send_report(&tx, &done, &ack, [0; 547]));
        assert!(!send_report(&tx, &done, &ack, [0; 547]));
        reader.join().unwrap();
        assert!(!send_report(&tx, &done, &ack, [0; 547]));
    }
}
