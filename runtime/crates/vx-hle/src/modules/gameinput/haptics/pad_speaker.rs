//! Adapted from PengVIn (GPLv3), crates/pengvin-game/src/pad_speaker.rs
//! at 1962ea0ed180024a77f0e4b977ea7b239a667334. ReVIve supplies the Windows
//! loader and the sink state. Both scanner voice sites share one handler.
//!
//! The mixer normally sends controller voices to the main output (route 2).
//! The controller speaker uses route 6 and its own mono group. Route 7 always
//! remains separate for the actuators.

use super::{GROUP_SIZE, GROUPS, IMAGE, MANAGER, output_active};
use std::sync::atomic::{AtomicU32, AtomicUsize, Ordering};

const MAKER_CALL: usize = 0x1d2_dd9d;
const PAD_HAPTICS_MAKER: usize = 0x5cb_2fd0;
const ROUTE_LOOKUP: usize = 0x4de_7250;
const ROUTE_CALLS: [usize; 2] = [0x4de_66e9, 0x4de_6ab3];
const VOICE_MIX_CALL: usize = 0x4de_67fd;
const VOICE_MIX: usize = 0x4de_6a20;
const ADD_SEND: usize = 0x4de_7060;
const VOICE_ROUTE_LOAD: usize = 0x4de_6766;
const VOICE_ROUTE: usize = 0x52e;
const MAKE_GROUP: usize = 0x180_e380;
const GROUP_INDEX: usize = 0x4ee_f150;
const ADD_GROUP: usize = 0x58f_baa0;
const SCANNER_VOICE_CALL: usize = 0xb9_a41c;
const SCANNER_POSITIONAL_VOICE_CALL: usize = 0xb9_a36c;
const MAKE_VOICE: usize = 0x4a_75b0;

const PAD_ID: usize = 0xaa3_6942;

const SPEAKER_ROUTE: i32 = 6;
const FALLBACK_ROUTE: i32 = 2;

type Maker = extern "win64" fn();
type MakeGroup = extern "win64" fn(usize, *const u8, i32, u8, u8, i32) -> usize;
type GroupIndex = extern "win64" fn(usize, usize) -> u32;
type AddGroup = extern "win64" fn(usize, usize) -> u64;
type MakeVoice = extern "win64" fn(usize, usize, usize, usize) -> usize;
type RouteLookup = extern "win64" fn(usize, i32, u8) -> i32;
type VoiceMix = extern "win64" fn(usize, usize, usize, usize, usize, i32, f32, f32, f32, usize);
type AddSend = extern "win64" fn(i32, f32, *const f32, usize);

static INDEX: AtomicU32 = AtomicU32::new(u32::MAX);
static GROUP: AtomicUsize = AtomicUsize::new(0);

extern "win64" fn scanner_voice(
    engine: usize,
    sound: usize,
    handle: usize,
    settings: usize,
) -> usize {
    if active_index().is_some() && settings != 0 {
        // SAFETY: the verified call passes the title's initialized settings;
        // the corresponding PS5 field is the byte at +0x394.
        unsafe { std::ptr::write((settings + 0x394) as *mut u8, SPEAKER_ROUTE as u8) };
    }
    // SAFETY: the title's voice maker, whose call `install` redirected here once `IMAGE` was set.
    let make_voice: MakeVoice = unsafe { at(MAKE_VOICE) };
    make_voice(engine, sound, handle, settings)
}

fn active_index() -> Option<i32> {
    if !output_active() {
        return None;
    }
    let index = INDEX.load(Ordering::Acquire);
    (index != u32::MAX).then_some(index as i32)
}

fn voice_route(route: i32, source: i32, output_active: bool) -> i32 {
    match (route, source, output_active) {
        (FALLBACK_ROUTE, SPEAKER_ROUTE, true) => SPEAKER_ROUTE,
        (SPEAKER_ROUTE, _, false) => FALLBACK_ROUTE,
        _ => route,
    }
}

fn room_for_send(count: u32, matrices: u32) -> bool {
    count < 15 && matrices < 15
}

extern "win64" fn voice_mix(
    engine: usize,
    voice: usize,
    matrix: usize,
    other: usize,
    params: usize,
    route: i32,
    gain: f32,
    haptic_gain: f32,
    factor: f32,
    sends: usize,
) {
    let index = active_index();
    let source = if route == FALLBACK_ROUTE && index.is_some() && voice != 0 {
        // SAFETY: the verified caller read the same byte from this voice before calling.
        i32::from(unsafe { std::ptr::read_volatile((voice + VOICE_ROUTE) as *const i8) })
    } else {
        route
    };
    let route = voice_route(route, source, index.is_some());
    // SAFETY: the title's voice mix, whose call `install` redirected here once `IMAGE` was set.
    let voice_mix: VoiceMix = unsafe { at(VOICE_MIX) };
    voice_mix(
        engine,
        voice,
        matrix,
        other,
        params,
        route,
        gain,
        haptic_gain,
        factor,
        sends,
    );
    let Some(index) = index else { return };
    if route != SPEAKER_ROUTE || sends == 0 {
        return;
    }
    // The title's send builder uses two fixed arrays of 15 entries, with
    // counts at +4 and +0x54. Only append when both have room.
    // SAFETY: `sends` is the non-null send builder the title just gave its own voice mix, on its
    // thread; `ADD_SEND` is the title's function that appends to it, called only with room left.
    unsafe {
        let count = std::ptr::read_unaligned((sends + 4) as *const u32);
        let matrices = std::ptr::read_unaligned((sends + 0x54) as *const u32);
        if !room_for_send(count, matrices) {
            return;
        }
        let mut mono = [0.0f32; 16];
        mono[0] = 2.0;
        at::<AddSend>(ADD_SEND)(index, gain, mono.as_ptr(), sends);
    }
}

/// # Safety
/// `T` is the function pointer type of the title function at `offset`, and the image is
/// installed at `IMAGE`.
unsafe fn at<T: Copy>(offset: usize) -> T {
    const { assert!(size_of::<T>() == size_of::<usize>()) };
    let addr = IMAGE.load(Ordering::Relaxed) + offset;
    // SAFETY: per the caller, `T` is a function pointer, the size of `addr` (asserted above).
    unsafe { std::mem::transmute_copy(&addr) }
}

pub(super) fn group() -> Option<usize> {
    active_index()?;
    match GROUP.load(Ordering::Relaxed) {
        0 => None,
        g => Some(g),
    }
}

fn valid_group(pool: usize, group: usize, index: u32) -> bool {
    pool != 0
        && index < u32::from(u16::MAX)
        && pool.checked_add(index as usize * GROUP_SIZE) == Some(group)
}

extern "win64" fn makers() {
    // Drop any previous group's identity before an audio-engine restart.
    INDEX.store(u32::MAX, Ordering::Release);
    GROUP.store(0, Ordering::Relaxed);
    // SAFETY: the title's `PadHaptics` maker, whose call `install` redirected here once `IMAGE`
    // was set.
    let maker: Maker = unsafe { at(PAD_HAPTICS_MAKER) };
    maker();
    let base = IMAGE.load(Ordering::Relaxed);
    // SAFETY: the title's start, on its thread, right after it made
    // `PadHaptics` with the same calls; the manager is its global.
    unsafe {
        let manager = *((base + MANAGER) as *const usize);
        if manager == 0 {
            tracing::warn!("DualSense speaker: no mix group manager; the Pad group is not made");
            return;
        }
        let group = at::<MakeGroup>(MAKE_GROUP)(manager, c"Pad".as_ptr().cast(), 1, 1, 0, -1);
        if group == 0 {
            tracing::warn!("DualSense speaker: the title made no Pad group");
            return;
        }
        let pool = *((manager + GROUPS) as *const usize);
        if pool == 0 {
            return;
        }
        let index = at::<GroupIndex>(GROUP_INDEX)(pool, group) & 0xffff;
        if !valid_group(pool, group, index) {
            tracing::warn!(
                group = format_args!("{group:#x}"),
                index,
                "DualSense speaker: the Pad group is not where its index says; not used"
            );
            return;
        }
        *((base + PAD_ID) as *mut u16) = index as u16;
        at::<AddGroup>(ADD_GROUP)(manager, group);
        GROUP.store(group, Ordering::Relaxed);
        INDEX.store(index, Ordering::Release);
        tracing::info!(
            index,
            group = format_args!("{group:#x}"),
            "DualSense speaker: the Pad group is ready"
        );
    }
}

extern "win64" fn route(engine: usize, route: i32, flag: u8) -> i32 {
    let index = active_index();
    let routed = voice_route(route, route, index.is_some());
    match index {
        Some(index) if route == SPEAKER_ROUTE => index,
        _ => {
            // SAFETY: the title's route lookup, whose call `install` redirected here once `IMAGE`
            // was set.
            let lookup: RouteLookup = unsafe { at(ROUTE_LOOKUP) };
            lookup(engine, routed, flag)
        }
    }
}

/// Reject a different build before changing any of the audio calls.
fn matches_call(code: &[u8; 5], site: usize, target: usize, size: usize) -> bool {
    site.checked_add(code.len()).is_some_and(|end| end <= size)
        && target < size
        && vx_loader::callhook::is_call_to(code, site, target)
}

/// # Safety
/// The image of `size` bytes at `base` is build 1.0.2.1 by its hash (the call
/// sites are compared below; the helpers called and the global written are
/// not), stays mapped, and nothing of it runs yet. The caller has set `IMAGE`.
pub(super) unsafe fn install(base: usize, size: usize) -> bool {
    let calls = [
        (ROUTE_CALLS[0], ROUTE_LOOKUP, route as *const () as usize),
        (ROUTE_CALLS[1], ROUTE_LOOKUP, route as *const () as usize),
        (VOICE_MIX_CALL, VOICE_MIX, voice_mix as *const () as usize),
        (
            SCANNER_VOICE_CALL,
            MAKE_VOICE,
            scanner_voice as *const () as usize,
        ),
        (
            SCANNER_POSITIONAL_VOICE_CALL,
            MAKE_VOICE,
            scanner_voice as *const () as usize,
        ),
        // Install last so no group can be registered after a partial failure.
        (MAKER_CALL, PAD_HAPTICS_MAKER, makers as *const () as usize),
    ];
    if VOICE_ROUTE_LOAD + 7 > size
        || MANAGER + size_of::<usize>() > size
        || PAD_ID + size_of::<u16>() > size
        || [MAKE_GROUP, GROUP_INDEX, ADD_GROUP, ADD_SEND]
            .iter()
            .any(|&rva| rva >= size)
    {
        return false;
    }
    // SAFETY: this read lies inside the idle image.
    let route_load = unsafe { ((base + VOICE_ROUTE_LOAD) as *const [u8; 7]).read() };
    if route_load != [0x0f, 0xbe, 0xbe, 0x2e, 5, 0, 0] {
        tracing::warn!("DualSense speaker: unexpected title voice route load");
        return false;
    }
    let mut sites = Vec::with_capacity(calls.len());
    for (site, target, handler) in calls {
        if site + 5 > size {
            return false;
        }
        let at = base + site;
        // SAFETY: the whole instruction is inside the idle mapped image.
        let original = unsafe { (at as *const [u8; 5]).read() };
        if !matches_call(&original, site, target, size) {
            tracing::warn!(
                site,
                "DualSense speaker: incompatible mixer, keeping main audio"
            );
            return false;
        }
        sites.push((at, original, handler));
    }
    for (i, &(at, original, handler)) in sites.iter().enumerate() {
        // SAFETY: each handler has the signature of the checked callee, and
        // the loader rechecks the expected instruction before installing it.
        if let Err(error) = unsafe { vx_loader::call_site(at, &original, handler) } {
            tracing::warn!(%error, "DualSense speaker: could not install audio routing");
            for &(site, old, _) in sites[..i].iter().rev() {
                // SAFETY: these five bytes are the call we just installed, still idle.
                let current = unsafe { (site as *const [u8; 5]).read() };
                // SAFETY: restore the verified original call before the title runs.
                if let Err(error) = unsafe { vx_loader::patch(site, &current, &old) } {
                    tracing::error!(%error, "DualSense speaker: could not restore audio call");
                }
            }
            return false;
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_pad_voices_follow_a_live_speaker() {
        assert_eq!(voice_route(2, 6, true), 6);
        assert_eq!(voice_route(2, 6, false), 2);
        assert_eq!(voice_route(6, 6, true), 6);
        assert_eq!(voice_route(6, 6, false), 2);
        for active in [true, false] {
            assert_eq!(voice_route(7, 7, active), 7);
            assert_eq!(voice_route(2, 2, active), 2);
            assert_eq!(voice_route(2, 7, active), 2);
            assert_eq!(voice_route(3, 6, active), 3);
        }
    }

    #[test]
    fn dynamic_pad_group_and_send_capacity_are_checked() {
        let pool = 0x2000;
        let group = pool + 33 * GROUP_SIZE;
        assert!(valid_group(pool, group, 33));
        assert!(!valid_group(pool, group, 32));
        assert!(!valid_group(0, 0, 0));
        assert!(!valid_group(pool, pool + 65535 * GROUP_SIZE, 65535));
        assert!(!valid_group(usize::MAX, 0, 1));
        assert!(room_for_send(14, 14));
        assert!(!room_for_send(15, 0));
        assert!(!room_for_send(0, 15));
    }

    #[test]
    fn mixer_calls_require_matching_target_opcode_and_image_bounds() {
        let code = [0xe8, 5, 0, 0, 0];
        assert!(matches_call(&code, 10, 20, 21));
        assert!(!matches_call(&code, 10, 21, 22));
        assert!(!matches_call(&code, 10, 20, 20));
        assert!(!matches_call(&[0xe9, 5, 0, 0, 0], 10, 20, 21));
        assert!(!matches_call(&[0xe8, 0xfb, 0xff, 0xff, 0xff], 10, 10, 14));
    }
}
