//! Strips `!dx.precise` metadata attachments from DXC-compiled replacement
//! shaders in memory for AMD Radeon fused FMA execution.
//!
//! Replacement shaders (`runtime/apps/victory/build.rs`) are compiled with DXC
//! `-Gis` (IEEE strictness). `-Gis` has two independent effects:
//! 1. It keeps LLVM fast-math flags (`nnan`, `ninf`, `nsz`, `arcp`, `contract`,
//!    `afn`, `reassoc`) OFF on float operations — essential so `isnan`, `isinf`,
//!    signed-zero comparisons, and `mul_legacy` (`0 * Inf/NaN -> 0`) guards stay
//!    intact.
//! 2. It attaches `!dx.precise` metadata to float operations (including `FMad`),
//!    forcing AMD's `amdxc64.dll` to split `mad(a, b, c)` into separate
//!    `v_mul_f32` + `v_add_f32` instructions (2 instructions, 2 roundings),
//!    whereas Xbox Series X (RDNA 2) executes single-instruction fused
//!    `v_fma_f32` / `v_fmac_f32` (1 instruction, 1 rounding).
//!
//! DXC has no flag for (1) without (2). Removing `!dx.precise` pairs from each
//! function's `METADATA_ATTACHMENT` bitcode block while leaving all fast-math
//! flags OFF restores single-instruction fused FMA on Radeon while keeping 100%
//! IEEE NaN/Inf/signed-zero safety. The `HASH` part and the DXBC retail
//! container digest (`vx_shader::emit::container_digest`) are recomputed so the
//! resulting container passes both `dxil.dll` validation and retail D3D12 PSO
//! creation unchanged.
//!
//! Ported and adapted from `xiaohu` `apps/xiaohu/build_support/dxil_fused.rs`
//! (GPL-3.0-or-later).

use std::collections::BTreeMap;

type Res<T> = Result<T, String>;

const BLOCKINFO_BLOCK: u32 = 0;
const MODULE_BLOCK: u32 = 8;
const FUNCTION_BLOCK: u32 = 12;
const METADATA_BLOCK: u32 = 15;
const ATTACHMENT_BLOCK: u32 = 16;
const BLOCKINFO_SETBID: u64 = 1;
const KIND_RECORD: u64 = 6;
const ATTACHMENT_RECORD: u64 = 11;

/// Standard RFC 1321 MD5 sine constants (`floor(|sin(i + 1)| * 2^32)`).
const MD5_K: [u32; 64] = [
    0xd76a_a478, 0xe8c7_b756, 0x2420_70db, 0xc1bd_ceee,
    0xf57c_0faf, 0x4787_c62a, 0xa830_4613, 0xfd46_9501,
    0x6980_98d8, 0x8b44_f7af, 0xffff_5bb1, 0x895c_d7be,
    0x6b90_1122, 0xfd98_7193, 0xa679_438e, 0x49b4_0821,
    0xf61e_2562, 0xc040_b340, 0x265e_5a51, 0xe9b6_c7aa,
    0xd62f_105d, 0x0244_1453, 0xd8a1_e681, 0xe7d3_fbc8,
    0x21e1_cde6, 0xc337_07d6, 0xf4d5_0d87, 0x455a_14ed,
    0xa9e3_e905, 0xfcef_a3f8, 0x676f_02d9, 0x8d2a_4c8a,
    0xfffa_3942, 0x8771_f681, 0x6d9d_6122, 0xfde5_380c,
    0xa4be_ea44, 0x4bde_cfa9, 0xf6bb_4b60, 0xbebf_bc70,
    0x289b_7ec6, 0xeaa1_27fa, 0xd4ef_3085, 0x0488_1d05,
    0xd9d4_d039, 0xe6db_99e5, 0x1fa2_7cf8, 0xc4ac_5665,
    0xf429_2244, 0x432a_ff97, 0xab94_23a7, 0xfc93_a039,
    0x655b_59c3, 0x8f0c_cc92, 0xffef_f47d, 0x8584_5dd1,
    0x6fa8_7e4f, 0xfe2c_e6e0, 0xa301_4314, 0x4e08_11a1,
    0xf753_7e82, 0xbd3a_f235, 0x2ad7_d2bb, 0xeb86_d391,
];

/// Returns `file` (a DXBC container emitted by DXC) with every `!dx.precise`
/// metadata attachment removed, together with the count of attachments removed.
///
/// When the program contains no `!dx.precise` attachments, returns a clone of
/// `file` and `0` without rewriting the container.
pub(super) fn without_precise(file: &[u8]) -> Res<(Vec<u8>, usize)> {
    let word = |at: usize| -> Res<usize> {
        let b = file.get(at..at + 4).ok_or("cut short")?;
        Ok(u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as usize)
    };
    if file.get(..4) != Some(b"DXBC") || word(24)? != file.len() {
        return Err("no DXBC container".into());
    }
    let part_count = word(28)?;
    let mut parts: Vec<([u8; 4], Vec<u8>)> = Vec::with_capacity(part_count);
    let mut taken = 0usize;
    let mut saw_dxil = false;
    for part in 0..part_count {
        let at = word(32 + 4 * part)?;
        let plen = word(at + 4)?;
        let data = file.get(at + 8..at + 8 + plen).ok_or("cut short")?;
        let name = [file[at], file[at + 1], file[at + 2], file[at + 3]];
        if &name == b"DXIL" {
            // Program header: version, total uint32 words, "DXIL", DXIL version,
            // bitcode offset from "DXIL" (16), and bitcode byte length.
            if data.get(8..12) != Some(b"DXIL") || data.get(16..20) != Some(&[16, 0, 0, 0]) {
                return Err("an unknown program header".into());
            }
            saw_dxil = true;
            let (code, n) = strip_module(&data[24..])?;
            taken = n;
            if n == 0 {
                return Ok((file.to_vec(), 0));
            }
            let total_words = u32::try_from((24 + code.len()) / 4).map_err(|_| "DXIL part too large")?;
            let code_len = u32::try_from(code.len()).map_err(|_| "DXIL bitcode too large")?;
            let mut new_data = Vec::with_capacity(24 + code.len());
            new_data.extend_from_slice(&data[..24]);
            new_data[4..8].copy_from_slice(&total_words.to_le_bytes());
            new_data[20..24].copy_from_slice(&code_len.to_le_bytes());
            new_data.extend_from_slice(&code);
            parts.push((name, new_data));
        } else {
            parts.push((name, data.to_vec()));
        }
    }
    if !saw_dxil {
        return Err("no program".into());
    }
    // Recompute the shader's own HASH part (flags + 16-byte standard MD5 of
    // bitcode) so it matches the stripped bitcode.
    let program = parts.iter().find(|p| &p.0 == b"DXIL").ok_or("no program")?;
    let digest = md5_plain(&program.1[24..]);
    if let Some(hash_part) = parts.iter_mut().find(|p| &p.0 == b"HASH" && p.1.len() == 20) {
        hash_part.1[4..].copy_from_slice(&digest);
    }
    let mut at = 32 + 4 * parts.len();
    let total = at + parts.iter().map(|(_, d)| 8 + d.len()).sum::<usize>();
    let total_u32 = u32::try_from(total).map_err(|_| "DXBC container too large")?;
    let mut out = Vec::with_capacity(total);
    out.extend_from_slice(&file[..32]);
    for (_, data) in &parts {
        out.extend_from_slice(&(at as u32).to_le_bytes());
        at += 8 + data.len();
    }
    out[24..28].copy_from_slice(&total_u32.to_le_bytes());
    for (name, data) in &parts {
        out.extend_from_slice(name);
        out.extend_from_slice(&(data.len() as u32).to_le_bytes());
        out.extend_from_slice(data);
    }
    let container_hash = vx_shader::emit::container_digest(&out);
    out[4..20].copy_from_slice(&container_hash);
    Ok((out, taken))
}

/// One LLVM bitstream abbreviation operand.
#[derive(Clone, Copy, Debug)]
enum Op {
    Literal(u64),
    Fixed(u32),
    Vbr(u32),
    Array,
    Char6,
    Blob,
}

/// Buffered 64-bit little-endian bitstream reader over 32-bit word-aligned bitcode.
struct Reader<'a> {
    words: &'a [[u8; 4]],
    word_idx: usize,
    buf: u64,
    fill: u32,
}

impl<'a> Reader<'a> {
    fn new(code: &'a [u8], start_word: usize) -> Self {
        let (words, rem) = code.as_chunks::<4>();
        debug_assert!(rem.is_empty());
        Self { words, word_idx: start_word, buf: 0, fill: 0 }
    }

    #[inline(always)]
    fn bit_pos(&self) -> usize {
        self.word_idx * 32 - self.fill as usize
    }

    #[inline(always)]
    fn total_bits(&self) -> usize {
        self.words.len() * 32
    }

    #[inline(always)]
    fn seek_word(&mut self, word: usize) {
        self.word_idx = word;
        self.buf = 0;
        self.fill = 0;
    }

    #[inline(always)]
    fn ensure(&mut self, bits: u32) -> Res<()> {
        debug_assert!(bits <= 32);
        if self.fill < bits {
            let w = *self.words.get(self.word_idx).ok_or("bitcode cut short")?;
            self.buf |= u64::from(u32::from_le_bytes(w)) << self.fill;
            self.fill += 32;
            self.word_idx += 1;
        }
        Ok(())
    }

    #[inline(always)]
    fn fixed32(&mut self, bits: u32) -> Res<u64> {
        if bits == 0 {
            return Ok(0);
        }
        if bits > 32 {
            return Err("fixed32 width > 32".into());
        }
        self.ensure(bits)?;
        let mask = (1u64 << bits) - 1;
        let v = self.buf & mask;
        self.buf >>= bits;
        self.fill -= bits;
        Ok(v)
    }

    #[inline(always)]
    fn fixed(&mut self, bits: u32) -> Res<u64> {
        if bits <= 32 {
            self.fixed32(bits)
        } else if bits <= 64 {
            let lo = self.fixed32(32)?;
            let hi = self.fixed32(bits - 32)?;
            Ok(lo | (hi << 32))
        } else {
            Err("fixed width > 64".into())
        }
    }

    #[inline(always)]
    fn skip_bits(&mut self, bits: usize) -> Res<()> {
        if bits <= self.fill as usize {
            let b = bits as u32;
            if b == 64 {
                self.buf = 0;
            } else {
                self.buf >>= b;
            }
            self.fill -= b;
            return Ok(());
        }
        let target = self.bit_pos().checked_add(bits).ok_or("bit offset overflow")?;
        if target > self.total_bits() {
            return Err("bitcode cut short".into());
        }
        let word = target / 32;
        let rem = (target % 32) as u32;
        if rem == 0 {
            self.seek_word(word);
        } else {
            let w = u32::from_le_bytes(self.words[word]);
            self.word_idx = word + 1;
            self.buf = u64::from(w) >> rem;
            self.fill = 32 - rem;
        }
        Ok(())
    }

    #[inline(always)]
    fn vbr(&mut self, bits: u32) -> Res<u64> {
        if !(2..=32).contains(&bits) {
            return Err(format!("invalid vbr width {bits}"));
        }
        let low_mask = (1u64 << (bits - 1)) - 1;
        let cont = 1u64 << (bits - 1);
        let chunk = self.fixed32(bits)?;
        if chunk & cont == 0 {
            return Ok(chunk);
        }
        let mut v = chunk & low_mask;
        let mut shift = bits - 1;
        loop {
            if shift > 63 {
                return Err("a number too long".into());
            }
            let chunk = self.fixed32(bits)?;
            v |= (chunk & low_mask) << shift;
            if chunk & cont == 0 {
                return Ok(v);
            }
            shift += bits - 1;
        }
    }

    #[inline(always)]
    fn skip_vbr(&mut self, bits: u32) -> Res<()> {
        if !(2..=32).contains(&bits) {
            return Err(format!("invalid vbr width {bits}"));
        }
        let cont = 1u64 << (bits - 1);
        let mut shift = 0u32;
        loop {
            let chunk = self.fixed32(bits)?;
            if chunk & cont == 0 {
                return Ok(());
            }
            shift += bits - 1;
            if shift > 63 {
                return Err("a number too long".into());
            }
        }
    }

    #[inline(always)]
    fn align(&mut self) {
        let drop = self.fill & 31;
        if drop != 0 {
            self.buf >>= drop;
            self.fill -= drop;
        }
    }

    fn one(&mut self, op: Op) -> Res<u64> {
        match op {
            Op::Literal(v) => Ok(v),
            Op::Fixed(0) | Op::Vbr(0) => Ok(0),
            Op::Fixed(n) => self.fixed(n),
            Op::Vbr(n) => self.vbr(n),
            Op::Char6 => self.fixed32(6),
            Op::Array | Op::Blob => Err("an array in an array".into()),
        }
    }

    fn definition(&mut self) -> Res<Vec<Op>> {
        let count = self.vbr(5)?;
        let mut ops = Vec::with_capacity(count as usize);
        for _ in 0..count {
            ops.push(if self.fixed32(1)? == 1 {
                Op::Literal(self.vbr(8)?)
            } else {
                match self.fixed32(3)? {
                    1 => Op::Fixed(self.vbr(5)? as u32),
                    2 => Op::Vbr(self.vbr(5)? as u32),
                    3 => Op::Array,
                    4 => Op::Char6,
                    5 => Op::Blob,
                    n => return Err(format!("encoding {n}")),
                }
            });
        }
        Ok(ops)
    }

    /// Skips a record without allocating (used while scanning `MODULE_BLOCK`
    /// and `FUNCTION_BLOCK` for `METADATA_ATTACHMENT` subblocks).
    #[inline]
    fn skip_record(&mut self, id: u64, abbreviations: &[Vec<Op>]) -> Res<()> {
        if id == 3 {
            self.skip_vbr(6)?;
            let n = self.vbr(6)?;
            for _ in 0..n {
                self.skip_vbr(6)?;
            }
            return Ok(());
        }
        let ops = abbreviations
            .get((id as usize).checked_sub(4).ok_or("bad abbreviation id")?)
            .ok_or("an unknown abbreviation")?;
        let mut i = 0;
        while i < ops.len() {
            match ops[i] {
                Op::Literal(_) | Op::Fixed(0) | Op::Vbr(0) => {}
                Op::Fixed(n) => self.skip_bits(n as usize)?,
                Op::Vbr(n) => self.skip_vbr(n)?,
                Op::Char6 => self.skip_bits(6)?,
                Op::Array => {
                    let each = *ops.get(i + 1).ok_or("an array of nothing")?;
                    let n = self.vbr(6)? as usize;
                    match each {
                        Op::Literal(_) | Op::Fixed(0) | Op::Vbr(0) => {}
                        Op::Fixed(bits) => {
                            self.skip_bits(n.checked_mul(bits as usize).ok_or("array overflow")?)?;
                        }
                        Op::Char6 => {
                            self.skip_bits(n.checked_mul(6).ok_or("array overflow")?)?;
                        }
                        Op::Vbr(bits) => {
                            for _ in 0..n {
                                self.skip_vbr(bits)?;
                            }
                        }
                        Op::Array | Op::Blob => return Err("an array in an array".into()),
                    }
                    i += 1;
                }
                Op::Blob => {
                    let n = self.vbr(6)? as usize;
                    self.align();
                    self.skip_bits(n.checked_mul(8).ok_or("blob overflow")?)?;
                    self.align();
                }
            }
            i += 1;
        }
        Ok(())
    }

    /// Reads a record's code and operand values into `out`.
    fn record(&mut self, id: u64, abbreviations: &[Vec<Op>], out: &mut Vec<u64>) -> Res<()> {
        out.clear();
        if id == 3 {
            out.push(self.vbr(6)?);
            let n = self.vbr(6)? as usize;
            out.reserve(n);
            for _ in 0..n {
                out.push(self.vbr(6)?);
            }
            return Ok(());
        }
        let ops = abbreviations
            .get((id as usize).checked_sub(4).ok_or("bad abbreviation id")?)
            .ok_or("an unknown abbreviation")?;
        let mut i = 0;
        while i < ops.len() {
            match ops[i] {
                Op::Array => {
                    let each = *ops.get(i + 1).ok_or("an array of nothing")?;
                    let n = self.vbr(6)? as usize;
                    out.reserve(n);
                    for _ in 0..n {
                        out.push(self.one(each)?);
                    }
                    i += 1;
                }
                Op::Blob => {
                    let n = self.vbr(6)? as usize;
                    self.align();
                    self.skip_bits(n.checked_mul(8).ok_or("blob overflow")?)?;
                    self.align();
                }
                op => out.push(self.one(op)?),
            }
            i += 1;
        }
        Ok(())
    }
}

#[derive(Default)]
struct Writer {
    words: Vec<u32>,
    bits: usize,
}

impl Writer {
    #[inline]
    fn fixed(&mut self, v: u64, bits: u32) {
        let mut rem = bits;
        let mut val = v;
        while rem > 0 {
            let bit_off = (self.bits & 31) as u32;
            if bit_off == 0 {
                self.words.push(0);
            }
            let take = rem.min(32 - bit_off);
            let mask = if take == 32 { u32::MAX } else { (1u32 << take) - 1 };
            let chunk = (val as u32) & mask;
            *self.words.last_mut().unwrap() |= chunk << bit_off;
            self.bits += take as usize;
            val >>= take;
            rem -= take;
        }
    }

    #[inline]
    fn vbr(&mut self, mut v: u64, bits: u32) {
        let low = (1u64 << (bits - 1)) - 1;
        while v > low {
            self.fixed((v & low) | (low + 1), bits);
            v >>= bits - 1;
        }
        self.fixed(v, bits);
    }
}

/// State collected during a walk over a DXIL LLVM bitcode module.
#[derive(Default)]
struct Found {
    /// Per block id: the abbreviations defined for it in `BLOCKINFO`.
    known: BTreeMap<u32, Vec<Vec<Op>>>,
    /// Metadata kind ID for `"dx.precise"`, learned from `METADATA_BLOCK`.
    precise: Option<u64>,
    /// Rewritten attachment blocks: `(start_word, old_len_words, new_words)`.
    anew: Vec<(usize, usize, Vec<u32>)>,
    /// Enclosing blocks: `(length_word_index, end_word_index)`.
    around: Vec<(usize, usize)>,
    taken: usize,
    scratch: Vec<u64>,
}

fn strip_module(code: &[u8]) -> Res<(Vec<u8>, usize)> {
    if code.get(..4) != Some(&[0x42, 0x43, 0xc0, 0xde]) || !code.len().is_multiple_of(4) {
        return Err("no bitcode".into());
    }
    let mut found = Found::default();
    let mut r = Reader::new(code, 1);
    while r.bit_pos() + 32 <= r.total_bits() {
        if r.fixed32(2)? != 1 {
            return Err("no block at the top".into());
        }
        block(&mut r, &mut found)?;
    }
    if found.taken == 0 {
        return Ok((Vec::new(), 0));
    }
    let mut words: Vec<u32> = code
        .chunks_exact(4)
        .map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]))
        .collect();
    // Every block's contents begin and end on a 32-bit word boundary.
    // Use signed deltas so an attachment block that grows slightly when
    // re-encoded unabbreviated updates enclosing lengths without underflow.
    for &(start, len, ref new) in &found.anew {
        let delta = i64::try_from(new.len()).map_err(|_| "block too large")?
            - i64::try_from(len).map_err(|_| "block too large")?;
        words[start - 1] = u32::try_from(new.len()).map_err(|_| "block too large")?;
        for &(at, end) in &found.around {
            if at < start && start + len <= end {
                let updated = i64::from(words[at]) + delta;
                words[at] = u32::try_from(updated).map_err(|_| "parent block size overflow")?;
            }
        }
    }
    for (start, len, new) in found.anew.iter().rev() {
        words.splice(*start..start + len, new.iter().copied());
    }
    let mut out = Vec::with_capacity(words.len() * 4);
    for w in words {
        out.extend_from_slice(&w.to_le_bytes());
    }
    Ok((out, found.taken))
}

/// Reads a block whose `ENTER_SUBBLOCK` id (`1`) was already consumed.
fn block(r: &mut Reader<'_>, found: &mut Found) -> Res<()> {
    let id = r.vbr(8)? as u32;
    let width = r.vbr(4)? as u32;
    if !(1..=32).contains(&width) {
        return Err(format!("invalid abbrev width {width} in block {id}"));
    }
    r.align();
    let len = r.fixed32(32)? as usize;
    let start = r.bit_pos() / 32;
    let end = start.checked_add(len).ok_or("block end overflow")?;
    if end > r.words.len() {
        return Err(format!("block {id} extends past end of bitcode"));
    }
    // `METADATA_KIND` records in `METADATA_BLOCK` precede every `FUNCTION_BLOCK`
    // in LLVM 3.7 / DXIL bitcode.
    if id == ATTACHMENT_BLOCK {
        if let Some(precise) = found.precise {
            let taken = found.taken;
            let mut w = Writer::default();
            let mut kept = found.known.get(&id).cloned().unwrap_or_default();
            let mut new_rec = Vec::new();
            loop {
                match r.fixed32(width)? {
                    0 => break,
                    1 => return Err("a block among the marks".into()),
                    2 => kept.push(r.definition()?),
                    n => {
                        r.record(n, &kept, &mut found.scratch)?;
                        let v = &found.scratch;
                        if v.first().copied() != Some(ATTACHMENT_RECORD) {
                            return Err("an unknown record among the marks".into());
                        }
                        // Odd operand count: instruction index first, then (kind, node) pairs.
                        // Even operand count: function-level (kind, node) pairs only.
                        let lead = (v.len() - 1) & 1;
                        new_rec.clear();
                        new_rec.extend_from_slice(&v[..1 + lead]);
                        for pair in v[1 + lead..].chunks_exact(2) {
                            if pair[0] == precise {
                                found.taken += 1;
                            } else {
                                new_rec.extend_from_slice(pair);
                            }
                        }
                        if new_rec.len() > 1 + lead {
                            w.fixed(3, width);
                            w.vbr(new_rec[0], 6);
                            w.vbr(new_rec.len() as u64 - 1, 6);
                            for &val in &new_rec[1..] {
                                w.vbr(val, 6);
                            }
                        }
                    }
                }
            }
            r.align();
            w.fixed(0, width);
            if found.taken != taken {
                found.anew.push((start, len, w.words));
            }
        } else {
            r.seek_word(end);
        }
    } else if id == BLOCKINFO_BLOCK
        || id == MODULE_BLOCK
        || id == METADATA_BLOCK
        || (id == FUNCTION_BLOCK && found.precise.is_some())
    {
        found.around.push((start - 1, end));
        let mut about = None;
        let mut own = found.known.get(&id).cloned().unwrap_or_default();
        loop {
            match r.fixed32(width)? {
                0 => break,
                1 => block(r, found)?,
                2 => {
                    let ops = r.definition()?;
                    match about {
                        Some(of) if id == BLOCKINFO_BLOCK => found.known.entry(of).or_default().push(ops),
                        _ => own.push(ops),
                    }
                }
                n => {
                    if id == BLOCKINFO_BLOCK || id == METADATA_BLOCK {
                        r.record(n, &own, &mut found.scratch)?;
                        let v = &found.scratch;
                        if id == BLOCKINFO_BLOCK && v.first().copied() == Some(BLOCKINFO_SETBID) {
                            about = v.get(1).map(|&of| of as u32);
                        }
                        if id == METADATA_BLOCK
                            && v.first().copied() == Some(KIND_RECORD)
                            && v.len() >= 2
                        {
                            let name = v[2..].iter().map(|&c| c as u8);
                            if name.eq(b"dx.precise".iter().copied()) {
                                found.precise = Some(v[1]);
                            }
                        }
                    } else {
                        r.skip_record(n, &own)?;
                    }
                }
            }
        }
        r.align();
    } else {
        r.seek_word(end);
    }
    if r.bit_pos() != end * 32 {
        return Err(format!("block {id} ends elsewhere"));
    }
    Ok(())
}

/// Standard RFC 1321 MD5 digest for the DXIL `HASH` part.
fn md5_plain(data: &[u8]) -> [u8; 16] {
    let whole = (data.len() / 64) * 64;
    let left = &data[whole..];
    let mut tail = [0u8; 128];
    let tail_len = if left.len() < 56 {
        tail[..left.len()].copy_from_slice(left);
        tail[left.len()] = 0x80;
        tail[56..64].copy_from_slice(&((data.len() as u64) << 3).to_le_bytes());
        64
    } else {
        tail[..left.len()].copy_from_slice(left);
        tail[left.len()] = 0x80;
        tail[120..128].copy_from_slice(&((data.len() as u64) << 3).to_le_bytes());
        128
    };
    const TURN: [[u32; 4]; 4] = [
        [7, 12, 17, 22],
        [5, 9, 14, 20],
        [4, 11, 16, 23],
        [6, 10, 15, 21],
    ];
    let mut state = [0x6745_2301u32, 0xefcd_ab89, 0x98ba_dcfe, 0x1032_5476];
    for block in data[..whole].chunks_exact(64).chain(tail[..tail_len].chunks_exact(64)) {
        let mut x = [0u32; 16];
        for (dst, w) in x.iter_mut().zip(block.chunks_exact(4)) {
            *dst = u32::from_le_bytes([w[0], w[1], w[2], w[3]]);
        }
        let [mut a, mut b, mut c, mut d] = state;
        for i in 0..64 {
            let (f, g) = match i / 16 {
                0 => ((b & c) | (!b & d), i),
                1 => ((d & b) | (!d & c), (5 * i + 1) & 15),
                2 => (b ^ c ^ d, (3 * i + 5) & 15),
                _ => (c ^ (b | !d), (7 * i) & 15),
            };
            let r = a
                .wrapping_add(f)
                .wrapping_add(MD5_K[i])
                .wrapping_add(x[g])
                .rotate_left(TURN[i / 16][i & 3]);
            (a, b, c, d) = (d, b.wrapping_add(r), b, c);
        }
        state[0] = state[0].wrapping_add(a);
        state[1] = state[1].wrapping_add(b);
        state[2] = state[2].wrapping_add(c);
        state[3] = state[3].wrapping_add(d);
    }
    let mut out = [0u8; 16];
    for (o, s) in out.chunks_exact_mut(4).zip(state) {
        o.copy_from_slice(&s.to_le_bytes());
    }
    out
}

#[cfg(test)]
pub(super) fn synthetic_precise_container_for_test() -> Vec<u8> {
    fn write_block(w: &mut Writer, outer_width: u32, id: u32, inner_width: u32, body: impl FnOnce(&mut Writer)) {
        w.fixed(1, outer_width);
        w.vbr(u64::from(id), 8);
        w.vbr(u64::from(inner_width), 4);
        let pad = (32 - (w.bits & 31)) & 31;
        if pad > 0 {
            w.fixed(0, pad as u32);
        }
        let len_word = w.words.len();
        w.fixed(0, 32);
        let body_start = w.words.len();
        body(w);
        w.fixed(0, inner_width);
        let pad = (32 - (w.bits & 31)) & 31;
        if pad > 0 {
            w.fixed(0, pad as u32);
        }
        let body_len = (w.words.len() - body_start) as u32;
        w.words[len_word] = body_len;
    }

    fn write_unabbrev(w: &mut Writer, width: u32, code: u64, ops: &[u64]) {
        w.fixed(3, width);
        w.vbr(code, 6);
        w.vbr(ops.len() as u64, 6);
        for &op in ops {
            w.vbr(op, 6);
        }
    }

    let mut w = Writer::default();
    w.words.push(u32::from_le_bytes([0x42, 0x43, 0xc0, 0xde]));
    w.bits = 32;
    write_block(&mut w, 2, MODULE_BLOCK, 3, |w| {
        write_block(w, 3, METADATA_BLOCK, 3, |w| {
            // Kind 7 = "dx.precise", kind 8 = "dx.controlflow.hints"
            let mut rec1 = vec![7u64];
            rec1.extend(b"dx.precise".iter().map(|&b| u64::from(b)));
            write_unabbrev(w, 3, KIND_RECORD, &rec1);
            let mut rec2 = vec![8u64];
            rec2.extend(b"dx.controlflow.hints".iter().map(|&b| u64::from(b)));
            write_unabbrev(w, 3, KIND_RECORD, &rec2);
        });
        write_block(w, 3, FUNCTION_BLOCK, 4, |w| {
            // Dummy instruction record skipped by skip_record.
            write_unabbrev(w, 4, 2, &[1, 2, 3]);
            write_block(w, 4, ATTACHMENT_BLOCK, 4, |w| {
                // Inst 0: only !dx.precise -> entire record removed (1 mark)
                write_unabbrev(w, 4, ATTACHMENT_RECORD, &[0, 7, 10]);
                // Inst 1: !dx.precise AND !dx.controlflow.hints -> keeps hints (1 mark)
                write_unabbrev(w, 4, ATTACHMENT_RECORD, &[1, 7, 10, 8, 11]);
                // Function-level attachment (even operand count): !dx.precise (1 mark)
                write_unabbrev(w, 4, ATTACHMENT_RECORD, &[7, 10]);
            });
        });
    });

    let bitcode: Vec<u8> = w.words.iter().flat_map(|word| word.to_le_bytes()).collect();
    let mut dxil_part = Vec::with_capacity(24 + bitcode.len());
    // Compute shader 6.6 program version: (5 << 16) | 0x66
    dxil_part.extend_from_slice(&((5u32 << 16) | 0x0066).to_le_bytes());
    dxil_part.extend_from_slice(&(((24 + bitcode.len()) / 4) as u32).to_le_bytes());
    dxil_part.extend_from_slice(b"DXIL");
    dxil_part.extend_from_slice(&0x0001_0006u32.to_le_bytes());
    dxil_part.extend_from_slice(&16u32.to_le_bytes());
    dxil_part.extend_from_slice(&(bitcode.len() as u32).to_le_bytes());
    dxil_part.extend_from_slice(&bitcode);

    let mut hash_part = Vec::with_capacity(20);
    hash_part.extend_from_slice(&0u32.to_le_bytes());
    hash_part.extend_from_slice(&md5_plain(&bitcode));

    let parts: [(&[u8; 4], &[u8]); 2] = [(b"HASH", &hash_part), (b"DXIL", &dxil_part)];
    let table = 32 + 4 * parts.len();
    let total = table + parts.iter().map(|(_, d)| 8 + d.len()).sum::<usize>();
    let mut out = Vec::with_capacity(total);
    out.extend_from_slice(b"DXBC");
    out.extend_from_slice(&[0u8; 16]);
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&(total as u32).to_le_bytes());
    out.extend_from_slice(&(parts.len() as u32).to_le_bytes());
    let mut at = table;
    for (_, d) in &parts {
        out.extend_from_slice(&(at as u32).to_le_bytes());
        at += 8 + d.len();
    }
    for (name, d) in &parts {
        out.extend_from_slice(*name);
        out.extend_from_slice(&(d.len() as u32).to_le_bytes());
        out.extend_from_slice(d);
    }
    let digest = vx_shader::emit::container_digest(&out);
    out[4..20].copy_from_slice(&digest);
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use vx_shader::{Container, DxilProgram, FourCC};

    #[test]
    fn md5_of_known_texts() {
        let hex = |b: [u8; 16]| b.iter().map(|b| format!("{b:02x}")).collect::<String>();
        assert_eq!(hex(md5_plain(b"")), "d41d8cd98f00b204e9800998ecf8427e");
        assert_eq!(hex(md5_plain(b"message digest")), "f96b697d7cb7938d525a2f31aaf161d0");
        let long =
            b"12345678901234567890123456789012345678901234567890123456789012345678901234567890";
        assert_eq!(hex(md5_plain(long)), "57edf4a22be3c955ac49da2e2107b67a");
    }

    #[test]
    fn numbers_come_back_as_written_and_skip_matches_read() {
        let mut w = Writer::default();
        let values = [0u64, 1, 31, 32, 33, 1000, 1 << 20, (1 << 32) + 5];
        for v in values {
            w.fixed(5, 3);
            w.vbr(v, 6);
        }
        w.fixed(0x1_2345_6789_u64, 37);
        let bytes: Vec<u8> = w.words.iter().flat_map(|w| w.to_le_bytes()).collect();
        let mut r = Reader::new(&bytes, 0);
        for v in values {
            assert_eq!((r.fixed32(3).unwrap(), r.vbr(6).unwrap()), (5, v));
        }
        assert_eq!(r.fixed(37).unwrap(), 0x1_2345_6789_u64);
        let end_pos = r.bit_pos();

        let mut s = Reader::new(&bytes, 0);
        for _ in values {
            s.skip_bits(3).unwrap();
            s.skip_vbr(6).unwrap();
        }
        s.skip_bits(37).unwrap();
        assert_eq!(s.bit_pos(), end_pos);
    }

    #[test]
    fn what_is_no_program_is_refused() {
        assert!(without_precise(b"").is_err());
        assert!(without_precise(&[0; 64]).is_err());
    }

    #[test]
    fn strips_precise_marks_preserves_other_metadata_and_is_idempotent() {
        let orig = synthetic_precise_container_for_test();
        let (stripped, count) = without_precise(&orig).expect("strip synthetic container");
        assert_eq!(count, 3, "should strip all 3 !dx.precise pairs");
        assert!(stripped.len() < orig.len());

        // Retail DXBC container digest and structure must remain valid.
        assert_eq!(&stripped[4..20], &vx_shader::emit::container_digest(&stripped));
        let parsed = Container::parse(&stripped).expect("DXBC container parses");
        assert_eq!(parsed.size, stripped.len());
        let dxil = parsed.part(FourCC::DXIL).expect("DXIL part present");
        let prog = DxilProgram::parse(dxil.data).expect("DXIL program header parses");
        assert_eq!(prog.bitcode, &dxil.data[24..]);
        let hash_part = parsed.part(FourCC::HASH).expect("HASH part present");
        assert_eq!(&hash_part.data[4..20], &md5_plain(prog.bitcode));

        // Running a second time is a no-op with 0 marks removed and identical bytes.
        let (again, count2) = without_precise(&stripped).expect("second pass succeeds");
        assert_eq!(count2, 0);
        assert_eq!(again, stripped);
    }
}
