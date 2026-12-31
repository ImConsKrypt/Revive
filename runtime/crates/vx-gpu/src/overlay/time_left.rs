//! How long the pipelines made while the title is held at the start still take, for their progress
//! panel: rounded to minutes, and steady rather than exact.

use std::collections::VecDeque;
use std::time::{Duration, Instant};

/// The rate is the one of this last stretch: long enough that a few slow pipelines do not move the
/// answer, short enough to follow when the cached ones end and the compiles begin.
const WINDOW: Duration = Duration::from_secs(45);
/// No answer from less than this.
const LEAST: Duration = Duration::from_secs(8);
/// Samples closer than this are left out.
const STEP: Duration = Duration::from_millis(900);
/// From this many minutes on the time is told in steps of [`LONG_STEP`]: no rate is that exact.
const LONG: u32 = 20;
const LONG_STEP: u32 = 5;

/// How far the time may be from the `n` minutes shown before another number is: half a step, and a
/// little over it (more for a longer time, whose guess moves more) so it does not flip to and fro.
fn slack(n: u32) -> f64 {
    let step = if n >= LONG { LONG_STEP } else { 1 };
    f64::from(step) / 2.0 + 0.15 + 0.05 * f64::from(n)
}

/// What the panel says.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Shown {
    Estimating,
    Minutes(u32),
    UnderMinute,
}

impl Shown {
    pub(crate) fn text(self) -> String {
        match self {
            Shown::Estimating => vx_core::i18n::text("overlay.time_left.estimating").to_owned(),
            Shown::Minutes(n) => vx_core::i18n::format("overlay.time_left.minutes", &[&n]),
            Shown::UnderMinute => vx_core::i18n::text("overlay.time_left.under_minute").to_owned(),
        }
    }
}

/// The estimate of one hold.
pub(crate) struct TimeLeft {
    /// When, and how many were made by then, oldest first.
    samples: VecDeque<(Instant, u64)>,
    shown: Shown,
}

impl TimeLeft {
    pub(crate) const fn new() -> Self {
        Self { samples: VecDeque::new(), shown: Shown::Estimating }
    }

    /// `made` pipelines are made and `waiting` are not, at `now`.
    pub(crate) fn update(&mut self, now: Instant, made: u64, waiting: u64) -> Shown {
        if self.samples.back().is_none_or(|&(at, _)| now.duration_since(at) >= STEP) {
            self.samples.push_back((now, made));
        }
        // One sample as old as the window, or older, stays: the stretch is never shorter than it.
        while self.samples.get(1).is_some_and(|&(at, _)| now.duration_since(at) >= WINDOW) {
            self.samples.pop_front();
        }
        if let Some(seconds) = self.seconds(now, made, waiting) {
            self.shown = rounded(self.shown, seconds / 60.0);
        }
        self.shown
    }

    /// `None` until enough is known, and while none was made in the window (the answer shown stays).
    fn seconds(&self, now: Instant, made: u64, waiting: u64) -> Option<f64> {
        let &(from, made_then) = self.samples.front()?;
        let took = now.duration_since(from);
        let done = made.saturating_sub(made_then);
        (took >= LEAST && done > 0).then(|| waiting as f64 * took.as_secs_f64() / done as f64)
    }
}

/// `minutes` as the panel says it, `was` kept while the time is close to it.
fn rounded(was: Shown, minutes: f64) -> Shown {
    let keep = match was {
        Shown::Estimating => false,
        // (Never "about 1 min" for less than one.)
        Shown::Minutes(n) => minutes >= 1.0 && (minutes - f64::from(n)).abs() <= slack(n),
        Shown::UnderMinute => minutes < 1.15,
    };
    if keep {
        was
    } else if minutes < 1.0 {
        Shown::UnderMinute
    } else {
        let n = minutes.round() as u32;
        Shown::Minutes(if n >= LONG { (n + LONG_STEP / 2) / LONG_STEP * LONG_STEP } else { n })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Makes `total` pipelines at `rate(seconds)` a second, asked four times a second as the
    /// progress thread does. Gives (second, seconds really left, shown) at every look.
    fn run(total: u64, rate: impl Fn(f64) -> f64) -> Vec<(f64, f64, Shown)> {
        let start = Instant::now();
        let (mut left, mut made, mut t) = (TimeLeft::new(), 0.0f64, 0.0f64);
        let mut seen = Vec::new();
        while made < total as f64 {
            let now = start + Duration::from_secs_f64(t);
            let whole = made as u64;
            seen.push((t, left.update(now, whole, total - whole)));
            made += rate(t) * 0.25;
            t += 0.25;
        }
        seen.into_iter().map(|(at, shown)| (at, t - at, shown)).collect()
    }

    #[test]
    fn a_steady_build_counts_down_a_minute_at_a_time() {
        let seen = run(90_000, |_| 180.0);
        assert!(seen.iter().take_while(|s| s.0 < 8.0).all(|s| s.2 == Shown::Estimating));
        let mut said: Vec<Shown> = seen.iter().map(|s| s.2).collect();
        said.dedup();
        let want: Vec<Shown> = std::iter::once(Shown::Estimating)
            .chain((1..=8).rev().map(Shown::Minutes))
            .chain([Shown::UnderMinute])
            .collect();
        assert_eq!(said, want);
        for (at, really, shown) in seen {
            match shown {
                Shown::Estimating => {}
                Shown::Minutes(n) => assert!((really / 60.0 - f64::from(n)).abs() < slack(n) + 0.1, "{at} s: {shown:?}, really {really} s"),
                Shown::UnderMinute => assert!(really < 62.0, "{at} s: {really} s"),
            }
        }
    }

    /// The rate is measured, not assumed: a PC many times slower or faster is told as well.
    #[test]
    fn a_slow_and_a_fast_pc_each_get_their_own_time() {
        for (rate, minutes) in [(15.0, 100.0), (60.0, 25.0), (180.0, 8.3), (1000.0, 1.5)] {
            let seen = run(90_000, |_| rate);
            let first = seen.iter().find(|s| s.2 != Shown::Estimating).expect("an answer");
            assert!(first.0 <= 9.0, "{rate} a second: first said after {} s", first.0);
            for &(at, really, shown) in seen.iter().filter(|s| s.1 > 62.0) {
                let n = match shown {
                    Shown::Estimating => continue,
                    Shown::Minutes(n) => n,
                    Shown::UnderMinute => panic!("{rate} a second, {at} s: {really} s left"),
                };
                assert!((really / 60.0 - f64::from(n)).abs() < slack(n) + 0.1 + really / 60.0 * 0.03, "{rate} a second, {at} s: {n}, really {really} s");
            }
            assert!((seen.last().unwrap().0 / 60.0 - minutes).abs() < 0.2);
        }
        // A cached start is over before there is much to say.
        assert!(run(4_000, |_| 900.0).iter().all(|s| matches!(s.2, Shown::Estimating | Shown::UnderMinute)));
    }

    /// Slow and fast pipelines in turn, as the real ones come: the minutes do not flip to and fro.
    #[test]
    fn an_uneven_build_does_not_flicker() {
        let seen = run(90_000, |t| if (t / 3.0) as u64 % 2 == 0 { 300.0 } else { 60.0 });
        let mut said: Vec<Shown> = seen.iter().map(|s| s.2).collect();
        said.dedup();
        assert!(said.len() <= 12, "{said:?}");
    }

    /// The cached ones first, then the compiles: the answer is right again within the window.
    #[test]
    fn it_follows_a_change_of_pace() {
        let seen = run(60_000, |t| if t < 20.0 { 1500.0 } else { 100.0 });
        for (at, really, shown) in seen.into_iter().filter(|s| s.0 > 67.0 && s.1 > 90.0) {
            let Shown::Minutes(n) = shown else { panic!("{at} s: {shown:?}, really {really} s") };
            assert!((really / 60.0 - f64::from(n)).abs() < slack(n) + 0.1, "{at} s: {n}, really {really} s");
        }
    }

    #[test]
    fn nothing_made_says_nothing_new() {
        let start = Instant::now();
        let at = |s: u64| start + Duration::from_secs(s);
        let mut left = TimeLeft::new();
        assert!((0..60).all(|s| left.update(at(s), 0, 500) == Shown::Estimating));
        let mut left = TimeLeft::new();
        for s in 0..=20 {
            left.update(at(s), s * 10, 1200);
        }
        let was = left.update(at(21), 210, 1200);
        assert_eq!(was, Shown::Minutes(2));
        // Stuck: the window runs dry and the last answer stays; no division by nothing.
        for s in 60..120 {
            left.update(at(s), 210, 1200);
        }
        assert!(matches!(left.update(at(121), 210, 1200), Shown::Minutes(_)));
    }

    #[test]
    fn the_edges_are_steady() {
        assert_eq!(rounded(Shown::Estimating, 0.99), Shown::UnderMinute);
        assert_eq!(rounded(Shown::Estimating, 1.0), Shown::Minutes(1));
        assert_eq!(rounded(Shown::Minutes(1), 0.99), Shown::UnderMinute);
        assert_eq!(rounded(Shown::UnderMinute, 1.1), Shown::UnderMinute);
        assert_eq!(rounded(Shown::UnderMinute, 1.2), Shown::Minutes(1));
        assert_eq!(rounded(Shown::Minutes(6), 5.1), Shown::Minutes(6));
        assert_eq!(rounded(Shown::Minutes(6), 5.0), Shown::Minutes(5));
        assert_eq!(rounded(Shown::Estimating, 19.4), Shown::Minutes(19));
        assert_eq!(rounded(Shown::Estimating, 22.4), Shown::Minutes(20));
        assert_eq!(rounded(Shown::Estimating, 101.0), Shown::Minutes(100));
    }
}
