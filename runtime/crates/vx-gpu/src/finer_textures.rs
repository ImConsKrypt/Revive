//! Opt-in streaming distance for upscaled frames. Adapted from Xiaohu 4.1.0
//! (GPL-3.0-or-later), following Darner and Tequila. The title squares this
//! factor. Twice the distance is already a whole mip, up to 4x the texels.
//! Only the request changes. The title still controls speed, caps and eviction.

use std::sync::atomic::{AtomicBool, AtomicU32, Ordering::Relaxed};
use std::sync::{Mutex, OnceLock};

const TO_RISE: u64 = 768 << 20;
const TO_STAY: u64 = 256 << 20;
const RISE_MS: u64 = 2_000;
const REST_MS: u64 = 30_000;
const MAX_REST_MS: u64 = 300_000;
const SETTLED_MS: u64 = 120_000;

static FACTOR: OnceLock<&'static AtomicU32> = OnceLock::new();
static RATIO: AtomicU32 = AtomicU32::new(0);
static REFUSED: AtomicBool = AtomicBool::new(false);
static CLIMB: Mutex<Climb> = Mutex::new(Climb::NEW);

/// The loader has redirected the title's aligned float load to this word.
pub fn placed(factor: &'static AtomicU32) {
    let _ = FACTOR.set(factor);
}

/// Only a successful dispatch can supply a ratio. Consume it once at frame
/// origin, independent of sampler bias, so an idle upscaler cannot keep a boost.
pub(crate) fn drawn(render: [u32; 2], output: [u32; 2]) {
    if FACTOR.get().is_some() {
        let ratio = crate::mip_bias::ratio_from_dimensions(render, output).unwrap_or(0.0);
        RATIO.store(ratio.to_bits(), Relaxed);
    }
}

pub(crate) fn reset() {
    if let Some(word) = FACTOR.get() {
        let mut climb = CLIMB.lock().unwrap_or_else(|e| e.into_inner());
        RATIO.store(0, Relaxed);
        climb.idle();
        word.store(1.0f32.to_bits(), Relaxed);
    }
}

/// A pager refusal can occur between samples. Stop asking for finer bands now
/// and let the next tick start the cooldown, without locking the pager.
pub(crate) fn refused() {
    if let Some(word) = FACTOR.get() {
        REFUSED.store(true, Relaxed);
        word.store(1.0f32.to_bits(), Relaxed);
    }
}

fn target(upscaler: u32, ratio: f32, drop: u32) -> f32 {
    use crate::dlss::{DLSS, FSR, XESS};
    if matches!(upscaler, DLSS | FSR | XESS) && drop == 0 && ratio > 0.0 && ratio < 1.0 {
        ratio.recip().min(2.0)
    } else {
        1.0
    }
}

/// Account for placements and heap growth since the DXGI sample. Respect
/// both the configured watermark and the reserve that cardmem::tight keeps.
fn room(f: crate::cardmem::Figures, watermark: u64, reserve: u64) -> u64 {
    watermark
        .min(f.target().saturating_sub(reserve))
        .saturating_sub(f.used)
}

struct Climb {
    factor: f32,
    rise_at: Option<u64>,
    settled_at: Option<u64>,
    retry_at: u64,
    rest: u64,
}

impl Climb {
    const NEW: Self = Self {
        factor: 1.0,
        rise_at: None,
        settled_at: None,
        retry_at: 0,
        rest: REST_MS,
    };

    // Mode changes must not cancel an outstanding memory cooldown.
    fn idle(&mut self) {
        self.factor = 1.0;
        self.rise_at = None;
        self.settled_at = None;
    }

    fn go(&mut self, now: u64, target: f32, room: Option<u64>, pressure: bool) -> f32 {
        if pressure || (target > 1.0 && room.is_none_or(|v| v <= TO_STAY)) {
            if self.factor > 1.0 {
                self.retry_at = now.saturating_add(self.rest);
                self.rest = (self.rest * 2).min(MAX_REST_MS);
            }
            self.idle();
        } else if target <= 1.0 {
            self.idle();
        } else if self.factor >= target {
            self.factor = target;
            self.rise_at = None;
            if now.saturating_sub(*self.settled_at.get_or_insert(now)) >= SETTLED_MS {
                self.rest = REST_MS;
            }
        } else {
            self.settled_at = None;
            if now < self.retry_at || room.is_none_or(|v| v < TO_RISE) {
                self.rise_at = None;
            } else if self.rise_at.is_none() {
                self.rise_at = Some(now.saturating_add(RISE_MS));
            } else if self.rise_at.is_some_and(|at| now >= at) {
                // A quarter of the desired LOD shift each step. Bound the
                // increase even when dynamic resolution changes at the top.
                let next = self.factor * target.sqrt().sqrt();
                self.factor = if next >= target - 1e-6 { target } else { next };
                self.rise_at = Some(now.saturating_add(RISE_MS));
                if self.factor == target {
                    self.settled_at = Some(now);
                }
            }
        }
        self.factor
    }
}

pub(crate) fn tick() {
    let Some(word) = FACTOR.get() else { return };
    // Never force upscaler selection or an extra DXGI query before the
    // first dispatch. Consume the sample under the reset lock.
    let pending = RATIO.load(Relaxed) != 0;
    let upscaler = if pending {
        crate::dlss::upscaler()
    } else {
        crate::dlss::OWN
    };
    let figures = pending.then(crate::cardmem::projected_figures).flatten();
    let room = figures.map(|f| room(f, f.watermark(), f.reserve()));
    let mut climb = CLIMB.lock().unwrap_or_else(|e| e.into_inner());
    let ratio = if pending {
        f32::from_bits(RATIO.swap(0, Relaxed))
    } else {
        0.0
    };
    let target = target(upscaler, ratio, crate::cardmem::texture_drop());
    let pressure = REFUSED.swap(false, Relaxed) || crate::cardmem::pressure_level() > 0;
    let before = climb.factor;
    let new = climb.go(crate::host::now_ms(), target, room, pressure);
    word.store(new.to_bits(), Relaxed);
    // A pager thread can signal a refusal during this tick.
    if REFUSED.load(Relaxed) {
        word.store(1.0f32.to_bits(), Relaxed);
    }
    drop(climb);
    if (before > 1.0) != (new > 1.0) {
        tracing::info!(factor = new, target, room_mib = ?room.map(|v| v >> 20), pressure, "screen textures");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dlss::{DITTO, DLSS, FSR, OWN, XESS};

    #[test]
    fn actual_both_axis_ratio_and_one_mip_limit() {
        let ratio = crate::mip_bias::ratio_from_dimensions;
        for up in [DLSS, FSR, XESS] {
            let r = ratio([2560, 1440], [3840, 2160]).unwrap();
            assert_eq!(target(up, r, 0), 1.5);
            assert_eq!(target(up, 0.25, 0), 2.0);
            let rounded = ratio([1920, 1104], [3840, 2160]).unwrap();
            assert!(target(up, rounded, 0) < 2.0);
            for drop in [1, 2] {
                assert_eq!(target(up, 0.5, drop), 1.0);
            }
            for bad in [0.0, -1.0, 1.0, 1.5, f32::INFINITY, f32::NAN] {
                assert_eq!(target(up, bad, 0), 1.0);
            }
        }
        for other in [OWN, DITTO, u32::MAX] {
            assert_eq!(target(other, 0.5, 0), 1.0);
        }
    }

    #[test]
    fn room_respects_both_limits_and_never_wraps() {
        use crate::cardmem::Figures;
        let f = Figures {
            budget: 8 << 30,
            system: 16 << 30,
            used: 6 << 30,
        };
        let w = f.watermark_at(80);
        assert_eq!(room(f, w, 0), w - f.used);
        assert_eq!(room(f, f.target(), 1 << 30), f.target() - (7 << 30));
        for used in [w, w + 1, u64::MAX] {
            assert_eq!(room(Figures { used, ..f }, w, 0), 0);
        }
        assert_eq!(room(f, w, u64::MAX), 0);
    }

    fn full(now: u64, target: f32, c: &mut Climb) {
        let mut prev = c.go(now, target, Some(TO_RISE), false);
        assert_eq!(prev, 1.0);
        for i in 1..=4 {
            let at = now + RISE_MS * i;
            assert_eq!(c.go(at - 1, target, Some(TO_RISE), false), prev);
            let cur = c.go(at, target, Some(TO_RISE), false);
            assert!(cur > prev && cur <= target);
            prev = cur;
        }
        assert_eq!(prev, target);
    }

    #[test]
    fn growth_needs_continuous_room_and_never_catches_up_in_one_frame() {
        let mut c = Climb::NEW;
        c.go(0, 2.0, Some(TO_RISE), false);
        assert_eq!(c.go(RISE_MS, 2.0, Some(TO_RISE - 1), false), 1.0);
        full(RISE_MS + 1, 1.5, &mut c);
        assert_eq!(c.go(20_000, 2.0, Some(TO_STAY + 1), false), 1.5);
        assert_eq!(c.go(30_000, 2.0, Some(TO_RISE), false), 1.5);
        let step = c.go(60_000, 2.0, Some(TO_RISE), false);
        assert!(step > 1.5 && step < 2.0);
        assert_eq!(c.go(60_001, 1.2, Some(TO_RISE), false), 1.2);
        assert_eq!(c.go(60_002, 1.0, Some(TO_RISE), false), 1.0);
    }

    #[test]
    fn a_missing_dispatch_or_a_reset_requires_a_fresh_climb() {
        let mut c = Climb::NEW;
        full(0, 1.5, &mut c);
        assert_eq!(c.go(8_001, 1.0, None, false), 1.0);
        full(8_002, 2.0, &mut c);
        c.idle();
        assert_eq!(c.factor, 1.0);
        assert_eq!(c.go(16_003, 2.0, Some(TO_RISE), false), 1.0);
    }

    #[test]
    fn missing_figures_low_room_and_pressure_each_drop_all_steps_immediately() {
        for (room, pressure) in [
            (None, false),
            (Some(TO_STAY), false),
            (Some(0), false),
            (Some(TO_RISE), true),
        ] {
            let mut c = Climb::NEW;
            full(0, 2.0, &mut c);
            assert_eq!(c.go(8_001, 2.0, room, pressure), 1.0);
            assert_eq!(c.go(8_002, 2.0, room, pressure), 1.0);
            c.idle();
            assert_eq!(c.retry_at, 8_001 + REST_MS);
            assert_eq!(c.go(c.retry_at - 1, 2.0, Some(TO_RISE), false), 1.0);
            full(c.retry_at, 2.0, &mut c);
        }
    }

    #[test]
    fn repeated_shortages_back_off_once_each_and_recover_after_stability() {
        let mut c = Climb::NEW;
        for rest in [30_000, 60_000, 120_000, 240_000, 300_000, 300_000] {
            full(c.retry_at, 2.0, &mut c);
            let now = c.retry_at + 8_001;
            c.go(now, 2.0, None, true);
            assert_eq!(c.retry_at, now + rest);
        }
        full(c.retry_at, 2.0, &mut c);
        let at = c.retry_at + 8_000 + SETTLED_MS;
        c.go(at - 1, 2.0, Some(TO_RISE), false);
        assert_eq!(c.rest, MAX_REST_MS);
        c.go(at, 2.0, Some(TO_RISE), false);
        assert_eq!(c.rest, REST_MS);
    }
}
