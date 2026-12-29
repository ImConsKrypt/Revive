//! First-fit streamed-buffer ranges with the longest-run memo from VCRR
//! (sh4rron/vcrr), via Xiaohu's pieces.rs (GPL-3.0-or-later).

use std::collections::BTreeMap;

pub(super) struct FreeUnits {
    runs: BTreeMap<u32, u32>,
    // Upper bound after a successful cut. A failed walk refreshes it to the
    // exact maximum, so repeat misses of this size or larger cost O(1).
    longest: u32,
}

impl FreeUnits {
    pub(super) fn new(units: u32) -> Self {
        Self { runs: BTreeMap::from([(0, units)]), longest: units }
    }

    pub(super) fn take(&mut self, n: u32) -> Option<u32> {
        if n > self.longest {
            return None;
        }
        let mut longest = 0;
        let found = self.runs.iter().find(|&(_, &len)| {
            longest = longest.max(len);
            len >= n
        });
        let Some((&first, &len)) = found else {
            self.longest = longest;
            return None;
        };
        self.runs.remove(&first);
        if len > n {
            self.runs.insert(first + n, len - n);
        }
        Some(first)
    }

    pub(super) fn give(&mut self, mut first: u32, mut n: u32) {
        if let Some((&before, &len)) = self.runs.range(..first).next_back()
            && before + len == first
        {
            self.runs.remove(&before);
            first = before;
            n += len;
        }
        if let Some(len) = self.runs.remove(&(first + n)) {
            n += len;
        }
        self.runs.insert(first, n);
        self.longest = self.longest.max(n);
    }
}

#[cfg(test)]
mod tests {
    use super::FreeUnits;

    #[test]
    fn repeat_misses_and_coalescence() {
        let mut free = FreeUnits::new(32);
        assert_eq!(free.take(32), Some(0));
        assert_eq!(free.take(1), None);
        assert_eq!(free.longest, 0);
        free.give(4, 4);
        free.give(12, 4);
        for _ in 0..64 {
            assert_eq!(free.take(5), None);
            assert_eq!(free.longest, 4);
        }
        free.give(8, 4);
        assert_eq!(free.longest, 12);
        assert_eq!(free.take(12), Some(4));
        assert_eq!(free.take(1), None);
    }

    #[test]
    fn randomized_first_fit_matches_a_bitmap() {
        for seed in 1..=64u32 {
            let capacity = 32 + seed as usize * 7;
            let mut rng = seed ^ 0x9e37_79b9;
            let mut next = |limit: usize| {
                rng ^= rng << 13;
                rng ^= rng >> 17;
                rng ^= rng << 5;
                rng as usize % limit
            };
            let mut free = FreeUnits::new(capacity as u32);
            let mut bitmap = vec![true; capacity];
            let mut allocated: Vec<(usize, usize)> = Vec::new();
            for _ in 0..4_096 {
                if !allocated.is_empty() && next(3) == 0 {
                    let (at, n) = allocated.swap_remove(next(allocated.len()));
                    assert!(bitmap[at..at + n].iter().all(|&b| !b));
                    bitmap[at..at + n].fill(true);
                    free.give(at as u32, n as u32);
                } else {
                    let n = 1 + next(if allocated.len() % 5 == 0 { capacity + 4 } else { capacity / 8 });
                    let mut run = 0;
                    let want = bitmap.iter().enumerate().find_map(|(i, &b)| {
                        run = if b { run + 1 } else { 0 };
                        (run == n).then(|| i + 1 - n)
                    });
                    assert_eq!(free.take(n as u32).map(|at| at as usize), want);
                    if let Some(at) = want {
                        bitmap[at..at + n].fill(false);
                        allocated.push((at, n));
                    }
                }
                let mut actual = vec![false; capacity];
                let mut longest = 0;
                for (&at, &n) in &free.runs {
                    let span = &mut actual[at as usize..(at + n) as usize];
                    assert!(span.iter().all(|&b| !b));
                    span.fill(true);
                    longest = longest.max(n);
                }
                assert_eq!(actual, bitmap);
                assert!(free.longest >= longest);
            }
        }
    }
}
