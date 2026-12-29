// SPDX-License-Identifier: GPL-3.0-or-later
//! Final PSO link for translated SM 6.6 shaders. Adapted from Tequila 0.8.1 /
//! Xiaohu, native/crates/xiaohu-native-pc/src/render/meshtrim.rs (GPL-3.0-or-later).
//! The bitstream reader, writer and paired signature edits come from that port.
//! Keep the indexed ABI of the shared shader cache intact. Only the two local
//! containers handed to D3D12 change, or neither does.

use std::borrow::Cow;
use std::collections::BTreeMap;
use std::ops::Range;

use rustc_hash::FxHashMap as Map;
use vx_shader::emit::container_digest;
use vx_shader::{Container, FourCC};

const ISG1: FourCC = FourCC::ISG1;
const OSG1: FourCC = FourCC::OSG1;
const PSG1: FourCC = FourCC::PSG1;
const DXIL: FourCC = FourCC::DXIL;
const PSV0: FourCC = FourCC::PSV0;
const HASH: FourCC = FourCC::HASH;

const PS: u8 = 0;
const VS: u8 = 1;
const MS: u8 = 13;

// Limit the format to vx_shader::emit::shader::finish. In particular we don't
// know how to update debug/reflection chunks or a non-placeholder HASH.
fn parse(bytes: &[u8]) -> Option<Container<'_>> {
    let c = Container::parse(bytes).ok()?;
    let kind = stage(&c)?;
    let names = [FourCC::SFI0, ISG1, OSG1, PSG1, PSV0, HASH, DXIL];
    if c.raw.len() != bytes.len()
        || !c
            .parts
            .iter()
            .map(|p| p.fourcc)
            .eq(names.into_iter().filter(|&n| n != PSG1 || kind == MS))
        || part(&c, HASH)? != [0; 20]
        || c.digest != container_digest(bytes)
    {
        return None;
    }
    Some(c)
}

fn stage(c: &Container) -> Option<u8> {
    let dxil = part(c, DXIL)?;
    let psv = part(c, PSV0)?;
    let info = psv.get(4..52)?;
    let kind = info[24];
    (word(psv, 0)? == 48
        && info[25] == 0
        && word(dxil, 0)? == (u32::from(kind) << 16 | 0x66)
        && word(dxil, 4)? as usize * 4 == dxil.len()
        && dxil.get(8..12)? == b"DXIL"
        && word(dxil, 12)? == 0x106)
        .then_some(kind)
}

pub(super) fn trim(upstream: &[u8], pixel: Option<&[u8]>) -> Option<[Vec<u8>; 2]> {
    let pixel = pixel?;
    let (producer, consumer) = (parse(upstream)?, parse(pixel)?);
    let kind = stage(&producer)?;
    // Dropping the last sample-frequency input can change PS invocation count.
    if !matches!(kind, MS | VS) || stage(&consumer)? != PS || part(&consumer, PSV0)?[5] != 0 {
        return None;
    }
    let vertices = rows(part(&producer, OSG1)?)?;
    let prims = producer
        .part(PSG1)
        .map_or(Some(Vec::new()), |p| rows(p.data))?;
    if vertices.iter().any(|v| prims.iter().any(|p| p.same(v))) {
        return None;
    }
    // A primitive signature has its own ID space. Re-read the first result
    // when both spaces change so all subsequent references are to the new IDs.
    let mut result = link(&producer, &consumer, &vertices, 1)?;
    if prims.iter().any(|r| !r.protected()) {
        let second = match &result {
            Some([m, p]) => link(&parse(m)?, &parse(p)?, &prims, 2)?,
            None => link(&producer, &consumer, &prims, 2)?,
        };
        result = second.or(result);
    }
    result
}

// None means unsupported. Some(None) means this signature is already live.
fn link(
    producer: &Container,
    consumer: &Container,
    outputs: &[Row],
    side: usize,
) -> Option<Option<[Vec<u8>; 2]>> {
    let inputs = rows(part(consumer, ISG1)?)?;
    let vertex = stage(producer)? == VS;
    // An ambiguous VS link might refer to a register under a different
    // semantic. Leave the entire pair alone in that case.
    if vertex
        && inputs.iter().any(|i| {
            !i.protected()
                && !outputs.iter().any(|o| {
                    i.same(o)
                        && (i.register(), i.mask(), i.at(16)) == (o.register(), o.mask(), o.at(16))
                })
        })
    {
        return None;
    }
    let mut keep: Vec<u8> = outputs.iter().map(Row::mask).collect();
    let mut paired = vec![None; outputs.len()];
    for (n, out) in outputs.iter().enumerate() {
        if out.protected() {
            continue;
        }
        let Some(i) = inputs.iter().position(|row| row.same(out)) else {
            keep[n] = 0;
            continue;
        };
        let input = &inputs[i];
        // MS links by semantic. For VS also require identical packed locations.
        if input.protected()
            || input.at(16) != out.at(16)
            || input.mask().count_ones() != out.mask().count_ones()
        {
            continue;
        }
        paired[n] = Some(i);
        keep[n] = moved(input.used(), input, out);
    }
    if outputs.iter().map(Row::mask).eq(keep.iter().copied()) {
        return Some(None);
    }
    let p = Program::read(consumer, 0, &inputs)?;
    let m = Program::read(producer, side, outputs)?;
    // ISG1 alone can under-report manually interpolated attributes. Union it
    // with every actual read, including eval* and attributeAtVertex.
    let mut read: Vec<_> = inputs.iter().map(Row::used).collect();
    for u in &p.uses {
        let row = p.elements[u.element].1;
        read[row] |= 1 << (inputs[row].first() + u.column);
    }
    for (n, &input) in paired.iter().enumerate() {
        if let Some(i) = input {
            let (out, input) = (&outputs[n], &inputs[i]);
            let used = moved(read[i], input, out);
            // Never introduce new module constants (that would change SSA IDs).
            keep[n] = if used == 0 || m.can_keep(out, used) && p.can_keep(input, read[i]) {
                used
            } else {
                out.mask()
            };
        }
    }
    let dropped = |u: &Use| {
        let n = m.elements[u.element].1;
        keep[n] & (1 << (outputs[n].first() + u.column)) == 0
    };
    if !m.uses.iter().any(dropped) {
        return Some(None);
    }
    let mut keep_inputs: Vec<u8> = inputs.iter().map(Row::mask).collect();
    for (n, &input) in paired.iter().enumerate() {
        if let Some(i) = input {
            keep_inputs[i] = moved(keep[n], &outputs[n], &inputs[i]);
        }
    }
    Some(Some([m.without(&keep)?, p.without(&keep_inputs)?]))
}

// PSO variants often repeat the same pair. Share in-flight links and cache
// no-ops too. Never retain source shaders. A key covers the entire consumer,
// since equal ISG1 masks do not imply equal reads.
type Pair = std::sync::Arc<[Vec<u8>; 2]>;

pub(super) fn cached(upstream: &[u8], pixel: &[u8]) -> Option<Pair> {
    use parking_lot::Mutex;
    use std::collections::VecDeque;
    use std::sync::{Arc, LazyLock, OnceLock};

    type Slot = ([blake3::Hash; 2], Arc<OnceLock<Option<Pair>>>);
    static RECENT: LazyLock<Mutex<VecDeque<Slot>>> = LazyLock::new(Default::default);
    if upstream.len() + pixel.len() > 512 << 10 {
        return trim(upstream, Some(pixel)).map(Arc::new);
    }
    let key = [blake3::hash(upstream), blake3::hash(pixel)];
    let slot = {
        let mut recent = RECENT.lock();
        if let Some((_, slot)) = recent.iter().find(|(k, _)| *k == key) {
            slot.clone()
        } else {
            if recent.len() == 32 {
                recent.pop_front();
            }
            let slot = Arc::new(OnceLock::new());
            recent.push_back((key, slot.clone()));
            slot
        }
    };
    slot.get_or_init(|| trim(upstream, Some(pixel)).map(Arc::new))
        .clone()
}

fn word(data: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_le_bytes(data.get(at..at + 4)?.try_into().ok()?))
}

fn put(data: &mut [u8], at: usize, value: u32) {
    data[at..at + 4].copy_from_slice(&value.to_le_bytes());
}

fn part<'a>(container: &Container<'a>, name: FourCC) -> Option<&'a [u8]> {
    Some(container.part(name)?.data)
}

/// Columns of one row as those of another that has as many.
fn moved(columns: u8, from: &Row, to: &Row) -> u8 {
    columns >> from.first() << to.first()
}

/// The columns `bits` in the numbering of the columns `kept`.
fn gather(bits: u8, kept: u8) -> u8 {
    let columns = (0..8).filter(|c| kept >> c & 1 != 0);
    columns
        .enumerate()
        .fold(0, |out, (to, from)| out | (bits >> from & 1) << to)
}

/// The strings of `table` at the places `used`, in their order, and where they start now.
fn strings(
    table: &[u8],
    used: impl Iterator<Item = u32>,
    start: usize,
) -> Option<(Vec<u8>, BTreeMap<u32, u32>)> {
    let mut places: BTreeMap<u32, u32> = used.map(|at| (at, 0)).collect();
    let mut out = Vec::new();
    for (&from, to) in &mut places {
        *to = (start + out.len()) as u32;
        let text = table.get(from as usize..)?;
        out.extend_from_slice(&text[..=text.iter().position(|&b| b == 0)?]);
    }
    Some((out, places))
}

/// A row of a signature part: an element of one register.
struct Row<'a> {
    bytes: &'a [u8; 32],
    name: &'a [u8],
}

fn rows(part: &[u8]) -> Option<Vec<Row<'_>>> {
    let row = |i: usize| {
        let bytes: &[u8; 32] = part.get(8 + 32 * i..40 + 32 * i)?.try_into().ok()?;
        let name = part.get(word(bytes, 4)? as usize..)?;
        let name = &name[..name.iter().position(|&b| b == 0)?];
        Some(Row { bytes, name })
            .filter(|r| (1..16).contains(&r.mask()) && r.narrowed(r.mask()) == r.mask())
    };
    let count = word(part, 0)? as usize;
    if word(part, 4)? != 8 || count > 128 {
        return None;
    }
    let mut result = Vec::with_capacity(count);
    for i in 0..count {
        let r = row(i)?;
        if r.at(0) != 0
            || r.at(28) != 0
            || r.name.is_empty()
            || r.register().is_none() && !r.protected()
            || result.iter().any(|other: &Row| {
                other.same(&r)
                    || r.register().is_some()
                        && r.register() == other.register()
                        && r.mask() & other.mask() != 0
            })
        {
            return None;
        }
        result.push(r);
    }
    Some(result)
}

impl Row<'_> {
    fn at(&self, at: usize) -> u32 {
        word(self.bytes, at).unwrap_or_default()
    }

    fn index(&self) -> u32 {
        self.at(8)
    }

    fn same(&self, other: &Self) -> bool {
        self.name.eq_ignore_ascii_case(other.name) && self.index() == other.index()
    }

    /// The system value, 0 for one of the program's own.
    fn system(&self) -> u32 {
        self.at(12)
    }

    fn protected(&self) -> bool {
        self.system() != 0
            || self
                .name
                .get(..3)
                .is_some_and(|s| s.eq_ignore_ascii_case(b"SV_"))
    }

    /// The register, none for a system value kept elsewhere.
    fn register(&self) -> Option<usize> {
        Some(self.at(20) as usize).filter(|&r| r < 32)
    }

    fn mask(&self) -> u8 {
        self.bytes[24]
    }

    /// Of an input, the columns the program reads.
    fn used(&self) -> u8 {
        self.bytes[25] & self.mask()
    }

    fn first(&self) -> u32 {
        self.mask().trailing_zeros()
    }

    /// The columns that `kept` of them are in the end.
    fn narrowed(&self, kept: u8) -> u8 {
        ((1 << kept.count_ones()) - 1) << self.first()
    }
}

/// Bits of LLVM bitcode, read.
struct Bits<'a> {
    data: &'a [u8],
    at: usize,
}

impl Bits<'_> {
    /// `width` is 32 at most.
    fn fixed(&mut self, width: u32) -> Option<u64> {
        let data = self.data.get(self.at / 8..)?;
        let bytes = if let Some(word) = data.first_chunk::<8>() {
            *word
        } else {
            let mut last = [0; 8];
            last[..data.len()].copy_from_slice(data);
            last
        };
        let value = u64::from_le_bytes(bytes) >> (self.at % 8) & ((1 << width) - 1);
        self.at += width as usize;
        (self.at <= self.data.len() * 8).then_some(value)
    }

    fn vbr(&mut self, width: u32) -> Option<u64> {
        let more = 1 << width.checked_sub(1)?;
        let (mut value, mut shift) = (0, 0);
        loop {
            let chunk = self.fixed(width)?;
            value |= (chunk & (more - 1)).checked_shl(shift)?;
            if chunk & more == 0 {
                return Some(value);
            }
            shift += width - 1;
        }
    }

    fn align(&mut self) {
        self.at = self.at.next_multiple_of(32);
    }

    fn abbreviation(&mut self) -> Option<Vec<Op>> {
        let mut ops = Vec::new();
        for _ in 0..self.vbr(5)? {
            ops.push(if self.fixed(1)? != 0 {
                Op::Literal(self.vbr(8)?)
            } else {
                match self.fixed(3)? {
                    1 => Op::Fixed(self.vbr(5)? as u32),
                    2 => Op::Vbr(self.vbr(5)? as u32),
                    3 => Op::Array,
                    4 => Op::Character,
                    _ => return None,
                }
            });
        }
        let known = |op: &Op| !matches!(op, Op::Fixed(33..) | Op::Vbr(0 | 1 | 33..));
        ops.iter().all(known).then_some(ops)
    }

    fn operand(&mut self, op: &Op) -> Option<u64> {
        match *op {
            Op::Literal(value) => Some(value),
            Op::Fixed(width) => self.fixed(width),
            Op::Vbr(width) => self.vbr(width),
            Op::Character => {
                let set = b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._";
                Some(set[self.fixed(6)? as usize].into())
            }
            Op::Array => None,
        }
    }

    /// Appends the record's code and operands to `out`.
    fn record(&mut self, abbreviation: Option<&[Op]>, out: &mut Vec<u64>) -> Option<()> {
        let Some(ops) = abbreviation else {
            out.push(self.vbr(6)?);
            for _ in 0..self.vbr(6)? {
                out.push(self.vbr(6)?);
            }
            return Some(());
        };
        let mut ops = ops.iter();
        while let Some(op) = ops.next() {
            if let Op::Array = op {
                let each = ops.next()?;
                let count = self.vbr(6)?;
                if matches!(each, Op::Literal(_) | Op::Fixed(0))
                    || count > self.data.len() as u64 * 8
                {
                    return None;
                }
                for _ in 0..count {
                    out.push(self.operand(each)?);
                }
            } else {
                out.push(self.operand(op)?);
            }
        }
        Some(())
    }
}

/// An operand of an abbreviation.
#[derive(Clone)]
enum Op {
    Literal(u64),
    Fixed(u32),
    Vbr(u32),
    Array,
    Character,
}

/// Bits of LLVM bitcode, written.
#[derive(Default)]
struct Out {
    bytes: Vec<u8>,
    held: u64,
    count: u32,
}

impl Out {
    fn fixed(&mut self, value: u64, width: u32) {
        self.held |= value << self.count;
        self.count += width;
        if self.count >= 32 {
            self.bytes
                .extend_from_slice(&(self.held as u32).to_le_bytes());
            self.held >>= 32;
            self.count -= 32;
        }
    }

    fn vbr(&mut self, mut value: u64, width: u32) {
        let more = 1 << (width - 1);
        while value >= more {
            self.fixed(value & (more - 1) | more, width);
            value >>= width - 1;
        }
        self.fixed(value, width);
    }

    fn align(&mut self) {
        if self.count != 0 {
            self.fixed(0, 32 - self.count);
        }
    }

    fn copy(&mut self, data: &[u8], bits: &Range<usize>) {
        let mut from = Bits {
            data,
            at: bits.start,
        };
        while from.at < bits.end {
            let width = (bits.end - from.at).min(32) as u32;
            self.fixed(from.fixed(width).unwrap_or_default(), width);
        }
    }

    /// `record` is the code and the operands.
    fn record(&mut self, record: &[u64], width: u32) {
        self.fixed(3, width);
        self.vbr(record[0], 6);
        self.vbr(record.len() as u64 - 1, 6);
        for &operand in &record[1..] {
            self.vbr(operand, 6);
        }
    }
}

// The blocks of a module.
const INFO: u32 = 0;
const MODULE: u32 = 8;
const CONSTANTS: u32 = 11;
const FUNCTION: u32 = 12;
const SYMBOLS: u32 = 14;
const METADATA: u32 = 15;
const ATTACHMENTS: u32 = 16;
const TYPES: u32 = 17;
const USELIST: u32 = 18;

enum What {
    Enter,
    Leave,
    /// Its place in [`Module::records`].
    Record(Range<usize>),
    /// Nothing that matters here.
    Other,
}

struct Item {
    what: What,
    /// The block it stands in, or the one entered.
    block: u32,
    /// Of the abbreviation numbers around it.
    width: u32,
    bits: Range<usize>,
}

/// The bitcode as a list, in its order.
struct Module<'a> {
    data: &'a [u8],
    items: Vec<Item>,
    records: Vec<u64>,
}

/// What stands in the place of an item: records, each its code and operands.
type Edits = Map<usize, Vec<Vec<u64>>>;

impl<'a> Module<'a> {
    fn parse(data: &'a [u8]) -> Option<Self> {
        struct Open {
            block: u32,
            width: u32,
            end: usize,
            abbreviations: Vec<Vec<Op>>,
        }
        let mut bits = Bits { data, at: 0 };
        if bits.fixed(32)? != 0xdec0_4342 {
            return None;
        }
        let (mut items, mut records) = (
            Vec::with_capacity(data.len() / 8),
            Vec::with_capacity(data.len() / 2),
        );
        // The abbreviations an info block gives to the blocks of a kind.
        let mut shared: Map<u32, Vec<Vec<Op>>> = Map::default();
        let mut about = 0;
        let mut open: Vec<Open> = Vec::new();
        loop {
            let from = bits.at;
            let (block, width) = open.last().map_or((INFO, 2), |o| (o.block, o.width));
            let what = match bits.fixed(width)? {
                0 => {
                    bits.align();
                    if open.pop()?.end != bits.at {
                        return None;
                    }
                    What::Leave
                }
                1 => {
                    let (block, inner) = (bits.vbr(8)? as u32, bits.vbr(4)? as u32);
                    let header = from..bits.at;
                    bits.align();
                    let end = bits.fixed(32)? as usize * 32 + bits.at;
                    let known = matches!(block, INFO | MODULE..=FUNCTION | SYMBOLS..=USELIST);
                    if !known
                        || block == USELIST && open.is_empty()
                        || open
                            .last()
                            .is_some_and(|parent| parent.block == USELIST || end > parent.end)
                        || end > data.len() * 8
                        || open.len() >= 8
                        || !(2..=32).contains(&inner)
                        || open.is_empty() != (block == MODULE)
                    {
                        return None;
                    }
                    let abbreviations = shared.get(&block).cloned().unwrap_or_default();
                    open.push(Open {
                        block,
                        width: inner,
                        end,
                        abbreviations,
                    });
                    items.push(Item {
                        what: What::Enter,
                        block,
                        width,
                        bits: header,
                    });
                    continue;
                }
                2 => {
                    let abbreviation = bits.abbreviation()?;
                    match block {
                        INFO => shared.entry(about).or_default().push(abbreviation),
                        _ => open.last_mut()?.abbreviations.push(abbreviation),
                    }
                    What::Other
                }
                number => {
                    let first = records.len();
                    let abbreviations = &open.last()?.abbreviations;
                    let abbreviation = match number {
                        3 => None,
                        n => Some(&abbreviations.get(n as usize - 4)?[..]),
                    };
                    bits.record(abbreviation, &mut records)?;
                    if block == INFO {
                        if let [1, block] = records[first..] {
                            about = block as u32;
                        }
                        What::Other
                    } else {
                        What::Record(first..records.len())
                    }
                }
            };
            items.push(Item {
                what,
                block,
                width,
                bits: from..bits.at,
            });
            if open.is_empty() {
                return (bits.at == data.len() * 8).then_some(Self {
                    data,
                    items,
                    records,
                });
            }
        }
    }

    /// The code and the operands of the record `item`.
    fn record(&self, item: usize) -> &[u64] {
        match &self.items[item].what {
            What::Record(place) => &self.records[place.clone()],
            _ => &[],
        }
    }

    fn with(&self, edits: &Edits) -> Option<Vec<u8>> {
        let mut out = Out {
            bytes: Vec::with_capacity(self.data.len()),
            ..Out::default()
        };
        let mut lengths = Vec::new();
        out.fixed(0xdec0_4342, 32);
        for (i, item) in self.items.iter().enumerate() {
            // LLVM's optional use-list permutations are stale after changing
            // call operands, deleting stores or adding metadata.
            if item.block == USELIST {
                continue;
            }
            match (&item.what, edits.get(&i)) {
                (What::Enter, _) => {
                    out.copy(self.data, &item.bits);
                    out.align();
                    lengths.push(out.bytes.len());
                    out.fixed(0, 32);
                }
                (What::Leave, _) => {
                    out.fixed(0, item.width);
                    out.align();
                    let at = lengths.pop()?;
                    let words = (out.bytes.len() - at) / 4 - 1;
                    put(&mut out.bytes, at, words as u32);
                }
                (_, Some(records)) => records.iter().for_each(|r| out.record(r, item.width)),
                _ => out.copy(self.data, &item.bits),
            }
        }
        Some(out.bytes)
    }
}

fn signature_address(operand: impl Fn(usize) -> Option<i64>) -> Option<(usize, u32)> {
    if operand(7)? != 0 {
        return None;
    }
    Some((operand(6)?.try_into().ok()?, operand(8)?.try_into().ok()?))
}

/// A call that names an element of the signature.
struct Use {
    item: usize,
    /// The number of the value made next: operands count back from it.
    next: u64,
    element: usize,
    column: u32,
}

/// A program, seen from one of its signatures.
struct Program<'a> {
    container: &'a Container<'a>,
    /// 0 = pixel input, 1 = vertex output, 2 = primitive output.
    side: usize,
    rows: &'a [Row<'a>],
    module: Module<'a>,
    /// The records of the types' number, of the types and of the numbered metadata.
    type_count: usize,
    types: Vec<usize>,
    metadata: Vec<usize>,
    /// The record of each metadata name's content.
    named: Map<Vec<u64>, usize>,
    /// Type and record of each constant.
    constants: Map<u64, (u64, usize)>,
    /// The constants outside of the function, by width and value.
    shared: Map<(u64, i64), u64>,
    /// The metadata and the row of each element, by its number.
    elements: Vec<(u64, usize)>,
    uses: Vec<Use>,
    body: Vec<Inst>,
    declarations: Vec<(u64, usize)>,

    /// The entry's metadata and that of its signatures.
    entry: u64,
    signatures: u64,
}

impl<'a> Program<'a> {
    fn read(container: &'a Container<'a>, side: usize, rows: &'a [Row<'a>]) -> Option<Self> {
        let dxil = part(container, DXIL)?;
        if word(dxil, 16)? != 16 || word(dxil, 20)? as usize + 24 != dxil.len() {
            return None;
        }
        let module = Module::parse(&dxil[24..])?;
        let mut p = Self {
            container,
            side,
            rows,
            module,
            type_count: 0,
            types: Vec::new(),
            metadata: Vec::new(),
            named: Map::default(),
            constants: Map::default(),
            shared: Map::default(),
            elements: Vec::with_capacity(rows.len()),
            uses: Vec::with_capacity(rows.len()),
            body: Vec::new(),
            declarations: Vec::new(),

            entry: 0,
            signatures: 0,
        };
        p.scan()?;
        p.find_elements()?;
        Some(p)
    }

    /// Counts the values, types, metadata and instructions as a reader of the module does.
    fn scan(&mut self) -> Option<()> {
        let module = &self.module;
        let mut functions: Map<u64, String> = Map::default();
        let mut calls = Vec::new();
        let mut relative_ids = false;
        let (mut values, mut kind, mut name, mut instruction) = (0, 0, &[][..], 0);
        // The values of the function, which start with those of the module.
        let (mut inside, mut own, mut bodies) = (false, 0, 0);
        for (i, item) in module.items.iter().enumerate() {
            if let (What::Enter | What::Leave, FUNCTION) = (&item.what, item.block) {
                inside = matches!(item.what, What::Enter);
                own = values;
                bodies += usize::from(inside);
            }
            let r = module.record(i);
            let next = if inside { &mut own } else { &mut values };
            match (item.block, r) {
                (_, []) => {}
                (TYPES, [1, _]) => self.type_count = i,
                // The name of the structure that follows.
                (TYPES, [19, ..]) => {}
                (TYPES, _) => self.types.push(i),
                // Operands that count back from the next value.
                (MODULE, [1, 1]) => relative_ids = true,
                (MODULE, [1, ..]) => return None,
                (MODULE, [7, ..]) => *next += 1,
                (MODULE, [9 | 14, ..]) => return None,
                (MODULE, [8, kind, _, declared, ..]) => {
                    // A function with a body takes nothing: its values start with its constants.
                    if *declared != 0 {
                        self.declarations.push((*next, i));
                    }
                    if *declared == 0 && module.record(*self.types.get(*kind as usize)?).len() != 3
                    {
                        return None;
                    }
                    *next += 1;
                }
                (CONSTANTS, [1, of]) => kind = *of,
                (CONSTANTS, r) => {
                    self.constants.insert(*next, (kind, i));
                    if let (false, [7, width], Some(value)) = (
                        inside,
                        module.record(*self.types.get(kind as usize)?),
                        integer(r),
                    ) {
                        self.shared.entry((*width, value)).or_insert(*next);
                    }
                    *next += 1;
                }
                (METADATA, _) if inside => return None,
                (METADATA, [1 | 2 | 3 | 5, ..]) => self.metadata.push(i),
                (METADATA, [4, text @ ..]) => name = text,
                (METADATA, [10, ..]) => _ = self.named.insert(name.to_vec(), i),
                (METADATA, [6, ..]) => {}
                (METADATA, _) => return None,
                (SYMBOLS, [1, value, text @ ..]) if !inside => {
                    functions.insert(*value, text.iter().map(|&c| char::from(c as u8)).collect());
                }
                (SYMBOLS, [1 | 2, ..]) => {}
                (SYMBOLS, _) => return None,
                // The number of blocks, and places in a source.
                (FUNCTION, [1 | 33 | 35, ..]) => {}
                (FUNCTION, [code, ..]) => {
                    let makes = match (code, r) {
                        (34, [_, _, flags, of, _, ..])
                            if flags >> 15 & 1 != 0 && flags >> 17 & 1 == 0 =>
                        {
                            calls.push((i, instruction, *next));
                            let &[21, _, returns, ..] =
                                module.record(*self.types.get(*of as usize)?)
                            else {
                                return None;
                            };
                            module.record(*self.types.get(returns as usize)?) != [2]
                        }
                        (2 | 3 | 16 | 19 | 20 | 26 | 28 | 29 | 38 | 43 | 46, _) => true,
                        (10 | 11 | 12 | 44, _) => false,
                        _ => return None,
                    };
                    if self.side != 0 {
                        self.body.push(Inst {
                            item: i,
                            next: *next,
                            defines: makes,
                            pure: matches!(code, 2 | 3 | 16 | 26 | 28 | 29 | 43)
                                || matches!(r, [20, _, _, _, 0]),
                        });
                    }
                    *next += u64::from(makes);
                    instruction += 1;
                }
                _ => {}
            }
        }
        let kind = stage(self.container)?;
        for (item, instruction, next) in calls {
            let r = module.record(item);
            let function = next.checked_sub(r[4])?;
            let name = functions
                .get(&function)?
                .strip_prefix("dx.op.")?
                .split('.')
                .next()?;
            let operand = |at: usize| {
                integer(module.record(self.constants.get(&next.checked_sub(*r.get(at)?)?)?.1))
            };
            let opcode = operand(5)?;
            if self.side != 0
                && matches!(
                    name,
                    "loadInput"
                        | "unary"
                        | "unaryBits"
                        | "binary"
                        | "tertiary"
                        | "dot2"
                        | "dot3"
                        | "dot4"
                        | "legacyF16ToF32"
                        | "legacyF32ToF16"
                        | "cbufferLoadLegacy"
                        | "bufferLoad"
                        | "rawBufferLoad"
                        | "createHandleFromBinding"
                        | "createHandleFromHeap"
                        | "annotateHandle"
                )
            {
                let inst = self.body.get_mut(instruction as usize)?;
                inst.pure = inst.defines;
            }
            let access = match (name, opcode) {
                ("loadInput", 4)
                | ("evalSnapped", 87)
                | ("evalSampleIndex", 88)
                | ("evalCentroid", 89)
                | ("attributeAtVertex", 137) => 0,
                ("storeOutput", 5) if kind == VS => 1,
                ("storeVertexOutput", 171) if kind == MS => 1,
                ("storePrimitiveOutput", 172) if kind == MS => 2,
                ("storeOutput", 5) if kind == PS => continue,
                (_, 4 | 5 | 87..=89 | 137 | 171 | 172) => return None,
                _ => continue,
            };
            if access != self.side {
                continue;
            }
            // Only single-row signature elements are understood here. Dynamic
            // element, row or column indexing abandons the entire transaction.
            let (element, column) = signature_address(operand)?;
            self.uses.push(Use {
                item,
                next,
                element,
                column,
            });
        }
        (relative_ids && bodies == 1).then_some(())
    }

    fn find_elements(&mut self) -> Option<()> {
        let &[10, entry] = self
            .module
            .record(*self.named.get(&text("dx.entryPoints"))?)
        else {
            return None;
        };
        self.entry = entry.checked_add(1)?;
        self.signatures = *self.meta(self.entry)?.get(3)?;
        let list = match *self.meta(self.signatures)?.get(1 + self.side)? {
            0 => Vec::new(),
            list => self.meta(list)?[1..].to_vec(),
        };
        for (number, element) in list.into_iter().enumerate() {
            let &[
                3,
                id,
                name,
                _,
                kind,
                indices,
                _,
                height,
                width,
                register,
                first,
                _,
            ] = self.meta(element)?
            else {
                return None;
            };
            let ([1, name @ ..], &[_, index]) = (self.meta(name)?, self.meta(indices)?) else {
                return None;
            };
            let index = self.meta_integer(index)?;
            let row = self.rows.iter().position(|r| {
                i64::from(r.index()) == index
                    && r.name
                        .iter()
                        .map(|&b| u64::from(b))
                        .eq(name.iter().copied())
            })?;
            let r = &self.rows[row];
            if self.meta_integer(id)? != number as i64
                || self.meta_integer(height)? != 1
                || self.meta_integer(width)? != i64::from(r.mask().count_ones())
                || self.meta_integer(kind)? != 0 && !r.protected()
                || self.meta_integer(register)? as u32 != r.at(20)
                || r.register().is_some() && self.meta_integer(first)? != i64::from(r.first())
                || self.elements.iter().any(|e| e.1 == row)
            {
                return None;
            }
            self.elements.push((element, row));
        }
        let known = |u: &Use| {
            self.elements
                .get(u.element)
                .is_some_and(|e| u.column < self.rows[e.1].mask().count_ones())
        };
        (self.elements.len() == self.rows.len() && self.uses.iter().all(known)).then_some(())
    }

    fn integer(&self, value: u64) -> Option<i64> {
        integer(self.module.record(self.constants.get(&value)?.1))
    }

    /// The metadata record that `reference`, its number and one, names.
    fn meta(&self, reference: u64) -> Option<&[u64]> {
        Some(
            self.module
                .record(*self.metadata.get(reference.checked_sub(1)? as usize)?),
        )
    }

    fn meta_integer(&self, reference: u64) -> Option<i64> {
        match *self.meta(reference)? {
            [2, _, value] => self.integer(value),
            _ => None,
        }
    }

    /// A metadata record for a constant of the module.
    fn meta_constant(&self, width: u64, value: u32) -> Option<Vec<u64>> {
        let value = *self.shared.get(&(width, value.into()))?;
        Some(vec![2, self.constants.get(&value)?.0, value])
    }

    /// Of an output the columns the program writes, of an input those it reads.
    fn used(&self, row: &Row) -> u8 {
        if self.side == 0 {
            row.used()
        } else {
            !row.bytes[25] & row.mask()
        }
    }

    /// Whether the module has the constants that name the columns `kept` of `row`.
    fn can_keep(&self, row: &Row, kept: u8) -> bool {
        let has = |width, value: u32| self.shared.contains_key(&(width, value.into()));
        let count = kept.count_ones();
        kept == row.mask()
            || has(8, count)
                && has(32, gather(self.used(row), kept).into())
                && (kept == row.narrowed(kept) || (0..count).all(|c| has(8, c)))
    }

    /// The columns of the packed signature with `keep` of each row.
    fn columns(&self, keep: &[u8]) -> usize {
        let rows = self.rows.iter().zip(keep).filter(|&(_, &kept)| kept != 0);
        let end = |(r, &kept): (&Row, &u8)| {
            Some(r.register()? * 4 + 8 - r.narrowed(kept).leading_zeros() as usize)
        };
        rows.filter_map(end).max().unwrap_or(0)
    }

    /// `table`, which has `each` entries for a column of the packed signature, for its `columns`
    /// columns with `keep` of each row.
    fn moved<T: Copy + Default>(
        &self,
        keep: &[u8],
        table: &[T],
        each: usize,
        columns: usize,
    ) -> Option<Vec<T>> {
        let mut new = vec![T::default(); each * columns];
        for (row, &kept) in self.rows.iter().zip(keep) {
            let Some(register) = row.register() else {
                continue;
            };
            let from = (0..4).filter(|c| kept >> c & 1 != 0);
            for (to, from) in from.enumerate() {
                let (to, from) = (
                    register * 4 + row.first() as usize + to,
                    register * 4 + from,
                );
                new.get_mut(each * to..each * (to + 1))?
                    .copy_from_slice(table.get(each * from..each * (from + 1))?);
            }
        }
        Some(new)
    }

    // Each VS input scalar has a bit set per dependent output scalar. Apply
    // the same column permutation to every row of both dependency tables.
    fn move_outputs(
        &self,
        keep: &[u8],
        table: &[u64],
        inputs: usize,
        outputs: usize,
    ) -> Option<Vec<u64>> {
        let old = outputs.div_ceil(32);
        let new = self.columns(keep).div_ceil(32);
        if table.len() != old * inputs {
            return None;
        }
        let mut result = vec![0; inputs * new];
        for (r, &mask) in self.rows.iter().zip(keep) {
            let start = 4 * r.register()?;
            for (to, from) in (0..4).filter(|c| mask >> c & 1 != 0).enumerate() {
                let (to, from) = (start + r.first() as usize + to, start + from);
                if from >= outputs {
                    return None;
                }
                for i in 0..inputs {
                    let bit = table[i * old + from / 32] >> (from % 32) & 1;
                    result[i * new + to / 32] |= bit << (to % 32);
                }
            }
        }
        Some(result)
    }

    /// The container with the columns `keep` of each row of the signature.
    fn without(&self, keep: &[u8]) -> Option<Vec<u8>> {
        if self.rows.iter().map(Row::mask).eq(keep.iter().copied()) {
            return Some(self.container.raw.to_vec());
        }
        let mut dxil = part(self.container, DXIL)?[..24].to_vec();
        let code = self.module.with(&self.edits(keep)?)?;

        put(&mut dxil, 4, ((24 + code.len()) / 4) as u32);
        put(&mut dxil, 20, code.len() as u32);
        dxil.extend(code);
        let signature = [ISG1, OSG1, PSG1][self.side];
        let mut parts = Vec::with_capacity(self.container.parts.len());
        for p in &self.container.parts {
            parts.push((
                p.fourcc,
                match p.fourcc {
                    DXIL => Cow::Owned(std::mem::take(&mut dxil)),
                    PSV0 => Cow::Owned(self.validation(p.data, keep)?),

                    name if name == signature => Cow::Owned(self.signature(p.data, keep)?),
                    _ => Cow::Borrowed(p.data),
                },
            ));
        }
        Some(whole(&parts))
    }

    /// The changes to the bitcode.
    fn edits(&self, keep: &[u8]) -> Option<Edits> {
        let mut edits = Edits::default();
        // The new number of each element.
        let numbers: Vec<usize> = self
            .elements
            .iter()
            .scan(0, |n, e| {
                Some(std::mem::replace(n, *n + usize::from(keep[e.1] != 0)))
            })
            .collect();
        for u in &self.uses {
            let row = self.elements[u.element].1;
            let (kept, place) = (keep[row], 1 << (self.rows[row].first() + u.column));
            if kept & place == 0 {
                // The signature does not list this read.
                if self.side == 0 {
                    return None;
                }
                edits.insert(u.item, Vec::new());
                continue;
            }
            let mut call = self.module.record(u.item).to_vec();
            let (number, column) = (numbers[u.element], (kept & (place - 1)).count_ones());
            if number != u.element {
                call[6] = u.next - self.shared.get(&(32, number as i64))?;
            }
            if column != u.column {
                call[8] = u.next - self.shared.get(&(8, column.into()))?;
            }
            if (number, column) != (u.element, u.column) {
                edits.insert(u.item, vec![call]);
            }
        }
        self.edit_view_state(keep, &mut edits)?;

        // The elements that change, their list and what leads to it are written anew behind the
        // old ones, which nothing names any more.
        let mut new: Vec<Vec<u64>> = Vec::new();
        let mut add = |record: Vec<u64>| {
            new.push(record);
            (self.metadata.len() + new.len()) as u64
        };
        let mut list = vec![3];
        for (old, &(reference, row)) in self.elements.iter().enumerate() {
            let (row, kept) = (&self.rows[row], keep[row]);
            if kept == 0 {
                continue;
            }
            let mut element = self.meta(reference)?.to_vec();
            if numbers[old] != old {
                element[1] = add(self.meta_constant(32, numbers[old] as u32)?);
            }
            if kept != row.mask() {
                element[8] = add(self.meta_constant(8, kept.count_ones())?);
                if element[11] != 0 {
                    // Tag 3, the columns used.
                    let &[code, tag, _] = self.meta(element[11])? else {
                        return None;
                    };
                    if self.meta_integer(tag)? != 3 {
                        return None;
                    }
                    let used = add(self.meta_constant(32, gather(self.used(row), kept).into())?);
                    element[11] = add(vec![code, tag, used]);
                }
            }
            list.push(if numbers[old] == old && kept == row.mask() {
                reference
            } else {
                add(element)
            });
        }
        let mut signatures = self.meta(self.signatures)?.to_vec();
        signatures[1 + self.side] = if list.len() == 1 { 0 } else { add(list) };
        let mut entry = self.meta(self.entry)?.to_vec();
        entry[3] = add(signatures);
        let entry = add(entry);
        edits.insert(
            *self.named.get(&text("dx.entryPoints"))?,
            vec![vec![10, entry - 1]],
        );
        self.append(&mut edits, *self.metadata.last()?, new);
        if self.side != 0 {
            self.eliminate(&mut edits)?;
        }
        Some(edits)
    }

    /// Puts `new` behind the record `item`.
    fn append(&self, edits: &mut Edits, item: usize, new: Vec<Vec<u64>>) {
        edits
            .entry(item)
            .or_insert_with(|| vec![self.module.record(item).to_vec()])
            .extend(new);
    }

    /// The array that says which outputs depend on which inputs: how many columns there are of
    /// both, then a set of outputs for each input. It gets a length of its own, and so a type.
    fn edit_view_state(&self, keep: &[u8], edits: &mut Edits) -> Option<()> {
        let &named = self.named.get(&text("dx.viewIdState"))?;
        let &[10, node] = self.module.record(named) else {
            return None;
        };
        let &[_, reference] = self.meta(node.checked_add(1)?)? else {
            return None;
        };
        let &[2, kind, value] = self.meta(reference)? else {
            return None;
        };
        let &[11, length, of] = self.module.record(*self.types.get(kind as usize)?) else {
            return None;
        };
        if length > 514 || self.module.record(*self.types.get(of as usize)?) != [7, 32] {
            return None;
        }
        let constant = self.constants.get(&value)?.1;
        let old: Vec<u64> = match self.module.record(constant) {
            [2] => vec![0; length as usize],
            [22, words @ ..] => words.to_vec(),
            [7, values @ ..] => values
                .iter()
                .map(|&v| Some(self.integer(v)? as u32 as u64))
                .collect::<Option<_>>()?,
            _ => return None,
        };
        if old.len() != length as usize {
            return None;
        }
        let columns = self.columns(keep);
        let new = match (&old[..], self.side) {
            ([0, _, prims], 1) if stage(self.container)? == MS => vec![0, columns as u64, *prims],
            ([0, vertices, _], 2) => vec![0, *vertices, columns as u64],
            ([inputs @ 0..=128, outputs @ 0..=128, table @ ..], 1) => {
                let table = self.move_outputs(keep, table, *inputs as usize, *outputs as usize)?;
                [vec![*inputs, columns as u64], table].concat()
            }
            ([inputs @ 0..=128, outputs @ 0..=128, table @ ..], 0) => {
                let each = outputs.div_ceil(32) as usize;
                if table.len() != *inputs as usize * each {
                    return None;
                }
                [
                    vec![columns as u64, *outputs],
                    self.moved(keep, table, each, columns)?,
                ]
                .concat()
            }
            _ => return None,
        };
        if new == old {
            return Some(());
        }
        let array = [11, new.len() as u64, of];
        let number = self
            .types
            .iter()
            .position(|&t| self.module.record(t) == array)
            .unwrap_or(self.types.len()) as u64;
        if number == self.types.len() as u64 {
            edits.insert(self.type_count, vec![vec![1, number + 1]]);
            self.append(edits, *self.types.last()?, vec![array.to_vec()]);
        }
        edits.insert(
            constant,
            vec![vec![1, number], [vec![22], new].concat(), vec![1, kind]],
        );
        edits.insert(
            self.metadata[reference as usize - 1],
            vec![vec![2, number, value]],
        );
        Some(())
    }

    /// The signature part.
    fn signature(&self, old: &[u8], keep: &[u8]) -> Option<Vec<u8>> {
        let kept: Vec<_> = self
            .rows
            .iter()
            .zip(keep)
            .filter(|&(_, &kept)| kept != 0)
            .collect();
        let (names, places) = strings(old, kept.iter().map(|(r, _)| r.at(4)), 8 + 32 * kept.len())?;
        let mut out = [(kept.len() as u32).to_le_bytes(), 8u32.to_le_bytes()].concat();
        for (row, &kept) in kept {
            let mut bytes = *row.bytes;
            put(&mut bytes, 4, *places.get(&row.at(4))?);
            if kept != row.mask() {
                let used = gather(self.used(row), kept) << row.first();
                bytes[24] = row.narrowed(kept);
                bytes[25] = if self.side == 0 { used } else { !used & 15 };
            }
            out.extend_from_slice(&bytes);
        }
        out.extend(names);
        Some(out)
    }

    /// The part with what the runtime checks a pipeline by.
    fn validation(&self, old: &[u8], keep: &[u8]) -> Option<Vec<u8>> {
        let size = word(old, 0)? as usize;
        let mut info = old.get(4..4 + size)?.to_vec();
        // From version 1 on; no use of the view's number.
        if size < 36 || info[25] != 0 {
            return None;
        }
        let mut at = 4 + size;
        let mut take = |n: usize| {
            at = at.checked_add(n)?;
            old.get(at - n..at)
        };
        let count = word(take(4)?, 0)? as usize;
        let mut resources = (count as u32).to_le_bytes().to_vec();
        if count != 0 {
            let each = take(4)?;
            resources.extend_from_slice(each);
            if word(each, 0)? != 24 {
                return None;
            }
            resources.extend_from_slice(take(count * 24)?);
        }
        let length = word(take(4)?, 0)? as usize;
        let texts = take(length)?;
        let length = word(take(4)?, 0)? as usize;
        let indices = take(4 * length)?;
        let counts = [info[28], info[29], info[30]].map(usize::from);
        let count: usize = counts.iter().sum();
        if count != 0 && word(take(4)?, 0)? != 16 {
            return None;
        }
        if counts[self.side] != self.elements.len() {
            return None;
        }
        let first = counts[..self.side].iter().sum::<usize>();
        let mut elements = Vec::with_capacity(count);
        for (i, element) in take(16 * count)?.chunks_exact(16).enumerate() {
            // The emitter produces exactly one row per element. A dynamic
            // index mask or nonzero stream is outside this representation.
            if element[8] != 1 || element[14] != 0 {
                return None;
            }
            let mut element = element.to_vec();
            if (first..first + counts[self.side]).contains(&i) {
                let kept = keep[self.elements.get(i - first)?.1];
                if kept == 0 {
                    continue;
                }
                element[10] = element[10] & 0xf0 | kept.count_ones() as u8;
            }
            elements.push(element);
        }
        let registers = |keep: &[u8]| self.columns(keep).div_ceil(4);
        let vectors = usize::from(info[31]);
        let outputs = usize::from(info[32]) * 4;
        let each = outputs.div_ceil(32) * 4;
        let table = &old[at..];
        if table.len() != vectors * 4 * each {
            return None;
        }
        let table = match self.side {
            0 => self.moved(keep, table, each, registers(keep) * 4)?,
            1 if info[24] == VS => {
                let words = table
                    .chunks_exact(4)
                    .map(|w| word(w, 0).map(u64::from))
                    .collect::<Option<Vec<_>>>()?;
                self.move_outputs(keep, &words, vectors * 4, outputs)?
                    .into_iter()
                    .flat_map(|w| (w as u32).to_le_bytes())
                    .collect()
            }
            1 | 2 if vectors == 0 => Vec::new(),
            _ => return None,
        };
        let slot = [31, 32, 26][self.side];
        info[slot] = registers(keep) as u8;
        info[28 + self.side] = keep.iter().filter(|&&kept| kept != 0).count() as u8;

        // The names and lists of indices still in use, in their order.
        let used = elements.iter().map_while(|e| word(e, 0)).chain([0]);
        let (mut texts, places) = strings(texts, used, 0)?;
        texts.resize(texts.len().next_multiple_of(4), 0);
        let mut lists: BTreeMap<(u32, u8), u32> = elements
            .iter()
            .map_while(|e| Some(((word(e, 4)?, e[8]), 0)))
            .collect();
        let mut new = Vec::new();
        for (&(from, rows), to) in &mut lists {
            *to = new.len() as u32 / 4;
            new.extend_from_slice(
                indices.get(from as usize * 4..(from as usize + usize::from(rows)) * 4)?,
            );
        }
        for e in &mut elements {
            let list = lists[&(word(e, 4)?, e[8])];
            let name = places[&word(e, 0)?];
            put(e, 0, name);
            put(e, 4, list);
        }
        let mut out = old[..4].to_vec();
        out.extend(info);
        out.extend(resources);
        out.extend((texts.len() as u32).to_le_bytes());
        out.extend(texts);
        out.extend((new.len() as u32 / 4).to_le_bytes());
        out.extend(new);
        if !elements.is_empty() {
            out.extend(16u32.to_le_bytes());
            out.extend(elements.concat());
        }
        out.extend(table);
        Some(out)
    }
}

/// A container of `parts`.
fn whole(parts: &[(FourCC, Cow<'_, [u8]>)]) -> Vec<u8> {
    let mut out = b"DXBC".to_vec();
    out.extend([0; 16]);
    // The version, the size, the number of parts.
    for word in [1, 0, parts.len() as u32] {
        out.extend(word.to_le_bytes());
    }
    let mut at = 32 + 4 * parts.len();
    for (_, data) in parts {
        out.extend((at as u32).to_le_bytes());
        at += 8 + data.len();
    }
    put(&mut out, 24, at as u32);
    for (name, data) in parts {
        out.extend(name.0);
        out.extend((data.len() as u32).to_le_bytes());
        out.extend_from_slice(data);
    }
    // The retail signature covers bytes [20..], after offsets, lengths
    // and all payloads are final. HASH is the emitter's zero placeholder.
    let digest = container_digest(&out);
    out[4..20].copy_from_slice(&digest);
    out
}

/// The value of an integer constant's record.
fn integer(record: &[u64]) -> Option<i64> {
    match *record {
        [2] => Some(0),
        [4, value] => Some((value >> 1) as i64 * if value & 1 == 0 { 1 } else { -1 }),
        _ => None,
    }
}

fn text(text: &str) -> Vec<u64> {
    text.bytes().map(u64::from).collect()
}

// LLVM 3.7 relative value IDs in vx_shader::emit::bitcode::Module::write.
// Labels, predicates, literal indices, alignments and type IDs are not values.
// Only PHI incoming values use signed deltas and can be forward references.
struct Inst {
    item: usize,
    next: u64,
    defines: bool,
    pure: bool,
}

fn operands(r: &[u64]) -> Option<impl Iterator<Item = usize>> {
    let (range, stride) = match r {
        [2 | 28, _, _, _, ..] | [38 | 44, _, _, ..] => (1..3, 1),
        [3, _, _, _] | [20, _, _, _, _] | [26, _, _, ..] => (1..2, 1),
        [29, _, _, _] | [46, _, _, _, ..] => (1..4, 1),
        [10] | [11, _] => (0..0, 1),
        [11, _, _, _] => (3..4, 1),
        [16, _, _, _, ..] if r.len() % 2 == 0 => (2..r.len(), 2),
        [34, _, _, _, _, _, ..] => (4..r.len(), 1),
        [43, _, _, _, ..] => (3..r.len(), 1),
        _ => return None,
    };
    Some(range.step_by(stride))
}

fn absolute(next: u64, operand: u64, phi: bool) -> Option<u64> {
    if !phi {
        return next.checked_sub(operand);
    }
    if operand & 1 == 0 {
        next.checked_sub(operand >> 1)
    } else {
        next.checked_add(operand >> 1)
    }
}

fn relative(next: u64, value: u64, phi: bool) -> Option<u64> {
    if phi {
        Some(next.abs_diff(value) * 2 + u64::from(value > next))
    } else {
        next.checked_sub(value)
    }
}

impl Program<'_> {
    // Mark from control flow, memory effects and every call not explicitly
    // known pure. In particular count/index exports, barriers, wave ops, UAV
    // updates and atomics stay rooted. This never changes surviving arithmetic.
    fn eliminate(&self, edits: &mut Edits) -> Option<()> {
        let body = &self.body;
        let end = body.last()?.next as usize + 1;
        let mut def = vec![None; end];
        let mut work = Vec::new();
        let mut live = vec![false; body.len()];
        for (i, inst) in body.iter().enumerate() {
            if inst.defines {
                def[inst.next as usize] = Some(i);
            }
            if !inst.pure && !edits.get(&inst.item).is_some_and(Vec::is_empty) {
                work.push(i);
            }
        }
        let mut used = vec![false; end];
        while let Some(i) = work.pop() {
            if std::mem::replace(&mut live[i], true) {
                continue;
            }
            let inst = &body[i];
            // Edits so far replace only constant signature IDs/columns.
            let r = self.module.record(inst.item);
            for k in operands(r)? {
                let id = absolute(inst.next, r[k], r[0] == 16)? as usize;
                *used.get_mut(id)? = true;
                if let Some(input) = def[id] {
                    work.push(input);
                }
            }
        }

        // DXIL disallows uncalled dx.op declarations. Their IDs precede
        // constants, which in turn precede the instruction results.
        let mut removed = vec![false; end];
        for &(id, item) in &self.declarations {
            if !*used.get(id as usize)? {
                removed[id as usize] = true;
                edits.insert(item, Vec::new());
            }
        }
        let renumber_module = removed.iter().any(|&v| v);
        let mut gone = Vec::new();
        for (i, inst) in body.iter().enumerate() {
            if !live[i] {
                gone.push(i as u64);
                if inst.defines {
                    removed[inst.next as usize] = true;
                }
                edits.insert(inst.item, Vec::new());
            }
        }
        let ids: Vec<_> = removed
            .iter()
            .scan(0u64, |n, &drop| {
                let id = *n;
                *n += u64::from(!drop);
                Some(id)
            })
            .collect();

        for (i, inst) in body.iter().enumerate() {
            if !live[i] {
                continue;
            }
            let r = match edits.get(&inst.item) {
                Some(records) => records.first()?.as_slice(),
                None => self.module.record(inst.item),
            };
            let mut changed = None;
            let phi = r[0] == 16;
            for k in operands(r)? {
                let value = absolute(inst.next, r[k], phi)? as usize;
                if *removed.get(value)? {
                    return None;
                }
                let delta = relative(ids[inst.next as usize], ids[value], phi)?;
                if delta != r[k] {
                    changed.get_or_insert_with(|| r.to_vec())[k] = delta;
                }
            }
            if let Some(new) = changed {
                edits.insert(inst.item, vec![new]);
            }
        }
        for (i, item) in self.module.items.iter().enumerate() {
            let r = self.module.record(i);
            if r.is_empty() {
                continue;
            }
            if item.block == ATTACHMENTS && r.len() % 2 == 0 {
                let new = match gone.binary_search(&r[1]) {
                    Ok(_) => Vec::new(),
                    Err(before) => vec![[&[r[0], r[1] - before as u64], &r[2..]].concat()],
                };
                edits.insert(i, new);
            }
            if item.block != SYMBOLS
                && (!renumber_module || !matches!(item.block, MODULE | CONSTANTS | METADATA))
            {
                continue;
            }
            // Absolute references include the new signature metadata and any
            // replacement view-ID constant already queued by edits().
            let id = |v: u64| (!*removed.get(v as usize)?).then_some(ids[v as usize]);
            if let (SYMBOLS, [1, v, ..]) = (item.block, r)
                && *removed.get(*v as usize)?
            {
                edits.insert(i, Vec::new());
                continue;
            }
            let mut records = edits.remove(&i).unwrap_or_else(|| vec![r.to_vec()]);
            for record in &mut records {
                match (item.block, record.as_mut_slice()) {
                    (MODULE, [7, _, _, init, ..]) if *init != 0 => *init = id(*init - 1)? + 1,
                    (METADATA, [2, _, value]) | (SYMBOLS, [1, value, ..]) => *value = id(*value)?,
                    (CONSTANTS, [7, values @ ..]) => {
                        for value in values {
                            *value = id(*value)?;
                        }
                    }
                    (CONSTANTS, [1..=4 | 6 | 22, ..]) => {}
                    (CONSTANTS, _) | (MODULE, [9 | 14, ..]) => return None,
                    _ => {}
                }
            }
            if records.len() != 1 || records[0] != r {
                edits.insert(i, records);
            }
        }
        Some(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use vx_shader::emit::host::{passthrough_vs, stub_ps};

    fn signature(items: &[(&str, u32)]) -> Vec<u8> {
        let mut buf = vec![0; 8 + items.len() * 32];
        put(&mut buf, 0, items.len() as u32);
        put(&mut buf, 4, 8);
        for (i, &(name, system)) in items.iter().enumerate() {
            let at = 8 + i * 32;
            let name_at = buf.len() as u32;
            put(&mut buf, at + 4, name_at);
            put(&mut buf, at + 12, system);
            put(&mut buf, at + 16, 3);
            put(&mut buf, at + 20, i as u32);
            buf[at + 24] = 15;
            buf.extend(name.as_bytes());
            buf.push(0);
        }
        buf
    }

    #[test]
    fn rasterizer_semantics_are_protected_by_kind_and_by_name() {
        for (name, kind) in [
            ("SV_Position", 1),
            ("SV_ClipDistance", 2),
            ("SV_CullDistance", 3),
            ("SV_RenderTargetArrayIndex", 4),
            ("SV_ViewportArrayIndex", 5),
            ("SV_PrimitiveID", 7),
            ("SV_CullPrimitive", 25),
        ] {
            for (semantic, code) in [(name, 0), ("unknown", kind)] {
                assert!(rows(&signature(&[(semantic, code)])).unwrap()[0].protected());
            }
        }
        assert!(rows(&signature(&[("sv_position", 0)])).unwrap()[0].protected());
        assert!(!rows(&signature(&[("COLOR", 0)])).unwrap()[0].protected());
    }

    #[test]
    fn vs_discards_only_dead_stores_and_their_private_loads() {
        // Use the host test emitter to build an actual VS from a synthetic
        // input layout. The paired stub PS has no input signature elements.
        let ps = stub_ps();
        let mut layout = ps.clone();
        let original = Container::parse(&ps.dxil).unwrap();
        let sig = signature(&[("SV_Position", 1), ("TEXCOORD", 0), ("SV_ClipDistance", 2)]);
        layout.dxil = whole(
            &original
                .parts
                .iter()
                .map(|p| {
                    (
                        p.fourcc,
                        Cow::Borrowed(if p.fourcc == ISG1 {
                            sig.as_slice()
                        } else {
                            p.data
                        }),
                    )
                })
                .collect::<Vec<_>>(),
        );
        let vs = passthrough_vs(&layout).unwrap().0.dxil;
        assert!(trim(&vs, None).is_none());
        let pair = cached(&vs, &ps.dxil).unwrap();
        assert_eq!(pair[1], ps.dxil);
        let counts = |bytes: &[u8]| {
            let c = parse(bytes).unwrap();
            let outputs = rows(part(&c, OSG1).unwrap()).unwrap();
            let p = Program::read(&c, 1, &outputs).unwrap();
            (
                outputs.iter().map(Row::system).collect::<Vec<_>>(),
                p.uses.len(),
                p.body.len(),
            )
        };
        let (before, stores, instructions) = counts(&vs);
        let (after, kept, remaining) = counts(&pair[0]);
        assert_eq!(before, [1, 0, 2]);
        assert_eq!(after, [1, 2]);
        assert_eq!((stores, kept), (12, 8));
        assert_eq!(instructions - remaining, 8); // four stores and four loads
        assert!(trim(&pair[0], Some(&pair[1])).is_none());
        assert_eq!(container_digest(&pair[0]), pair[0][4..20]);
        let mut broken = vs;
        broken[4] ^= 1;
        assert!(cached(&broken, &ps.dxil).is_none());
    }

    #[test]
    fn unresolved_signature_indices_abandon_the_pair() {
        let address = |id, row, col| signature_address(|i| [id, row, col][i - 6]);
        assert_eq!(address(Some(7), Some(0), Some(1)), Some((7, 1)));
        assert_eq!(address(None, Some(0), Some(1)), None);
        assert_eq!(address(Some(7), None, Some(1)), None);
        assert_eq!(address(Some(7), Some(1), Some(1)), None);
        assert_eq!(address(Some(7), Some(0), None), None);
    }

    #[test]
    fn phi_deltas_and_packed_masks_round_trip() {
        for value in [4, 13, 27] {
            let delta = relative(13, value, true).unwrap();
            assert_eq!(absolute(13, delta, true), Some(value));
        }
        assert_eq!(relative(13, 27, false), None);
        assert_eq!(gather(0b1000, 0b1011), 0b0100);
        assert_eq!(gather(0b1100, 0b1100), 0b0011);
    }
}
