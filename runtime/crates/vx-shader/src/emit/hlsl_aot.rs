//! Offline HLSL emission from the same lowered program as the runtime.
//!
//! Use the original container when available. Run with strict translator
//! options, and set the normal host view limits before lowering direct heap
//! accesses. Compile both heap variants with `-HV 2021 -O3 -Gis -WX`.
//! The caller can keep runtime translation on any unsupported feature.
//!
//! Reading the final bitcode keeps this helper independent of private
//! optimizer internals and adds no work to runtime translation.
use super::{HostShader, container::SigElement};
use crate::{Container, FourCC, HwStage, NativeProgram, RootType};
use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write;

type Result<T> = std::result::Result<T, String>;

/// One SM 6.6 source and its matching replacement declarations. Omit
/// sidecar files whose strings are empty.
#[derive(Debug, Clone)]
pub struct AotHlslProgram {
    /// Standalone SM 6.6 source. Compile with -HV 2021 -O3 -Gis -WX.
    pub hlsl: String,
    /// DXC target profile.
    pub profile: &'static str,
    /// Root constant buffer promotions, or empty.
    pub cbvs: String,
    /// Root raw buffer promotions and their shift word, or empty.
    pub srvs: String,
    /// Descriptor table reads, or empty.
    pub tsrvs: String,
    /// Descriptor table writes, or empty.
    pub tuavs: String,
}

const UNSUPPORTED: &str = "stage not supported by AOT HLSL";

/// Translate a standalone compute record. For graphics or per-container rules
/// use [`translate_aot_hlsl_container`]. Native records omit semantic names,
/// unused signature rows, interpolation metadata and the container key.
pub fn translate_aot_hlsl(
    native: &crate::NativeProgram,
) -> std::result::Result<AotHlslProgram, String> {
    if native.stage != HwStage::Cs {
        return Err(UNSUPPORTED.into());
    }
    let bytes = super::container::build(&[]);
    let c = Container::parse(&bytes).map_err(|e| e.to_string())?;
    let p = crate::spill::build(native).map_err(|e| e.to_string())?;
    lower(native, || super::translate_built(&c, native, &p))
}

/// The container path keeps the exact runtime signature and all keyed rules.
pub fn translate_aot_hlsl_container(bytes: &[u8]) -> Result<AotHlslProgram> {
    let c = Container::parse(bytes).map_err(|e| e.to_string())?;
    let n = super::translated_program(&c).map_err(|e| e.to_string())?;
    lower(&n, || super::translate(bytes))
}

fn lower(
    native: &NativeProgram,
    run: impl Fn() -> std::result::Result<HostShader, crate::ShaderError>,
) -> Result<AotHlslProgram> {
    if !matches!(native.stage, HwStage::Cs | HwStage::Ps) {
        return Err(UNSUPPORTED.into());
    }
    if super::shader_opt() & (super::bitcode::opt::FAST_FP | super::FAST_MUL_LEGACY) != 0 {
        return Err("AOT requires strict float lowering".into());
    }
    let lists = super::with_list_bindings(&run).map_err(|e| e.to_string())?;
    if super::promote_bindings_enabled()
        && let Ok(promoted) = run()
        && promoted.has_promotions()
        && let Ok(output) = emit(&promoted, &lists, native)
    {
        return Ok(output);
    }
    emit(&lists, &lists, native)
}

// Read only the records written by bitcode::Module::write. The selected
// module may be a retry (different control flow, wave or binding plan).
// Reading the winning container avoids a second, divergent lowering path.
struct Bits<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl Bits<'_> {
    fn take(&mut self, n: usize) -> Result<u64> {
        if self.at + n > self.bytes.len() * 8 || n > 32 {
            return Err("invalid bitcode field".into());
        }
        let mut v = 0;
        for i in 0..n {
            v |= u64::from(self.bytes[self.at / 8] >> (self.at % 8) & 1) << i;
            self.at += 1;
        }
        Ok(v)
    }
    fn vbr(&mut self, n: usize) -> Result<u64> {
        let hi = 1 << (n - 1);
        let mut v = 0;
        for s in (0..64).step_by(n - 1) {
            let b = self.take(n)?;
            v |= (b & (hi - 1)) << s;
            if b < hi {
                return Ok(v);
            }
        }
        Err("invalid bitcode VBR".into())
    }
    // IDxcOptimizer can re-encode the same records with abbreviations.
    // Block-info definitions precede local definitions of the same block.
    fn atom(&mut self, field: (u64, u64)) -> Result<u64> {
        match field {
            (0, v) => Ok(v),
            (1, n) => self.take(n as usize),
            (2, n) if (2..=32).contains(&n) => self.vbr(n as usize),
            (4, _) => Ok(u64::from(
                b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._"
                    [self.take(6)? as usize],
            )),
            _ => Err("unsupported abbreviation field".into()),
        }
    }

    fn records(&mut self, mut visit: impl FnMut(u64, u64, &[u64]) -> Result<()>) -> Result<()> {
        type Abbrev = Vec<(u64, u64)>;
        let mut info = BTreeMap::<u64, Vec<Abbrev>>::new();
        let mut target = 0;
        let mut stack = vec![(u64::MAX, 2, Vec::<Abbrev>::new())];
        let mut fields = Vec::new();
        while self.at < self.bytes.len() * 8 {
            let (id, width, defs) = stack.last_mut().ok_or("invalid block")?;
            let id = *id;
            fields.clear();
            match self.take(*width)? {
                0 => {
                    stack.pop();
                    self.at = self.at.next_multiple_of(32);
                    continue;
                }
                1 => {
                    let id = self.vbr(8)?;
                    let width = self.vbr(4)? as usize;
                    self.at = self.at.next_multiple_of(32);
                    let size = self.take(32)? as usize * 32;
                    if matches!(id, 0 | 8 | 11 | 12 | 14 | 15 | 17) {
                        stack.push((id, width, info.get(&id).cloned().unwrap_or_default()));
                    } else {
                        self.at += size;
                    }
                    continue;
                }
                2 => {
                    let mut def = Vec::new();
                    for _ in 0..self.vbr(5)? {
                        if self.take(1)? != 0 {
                            def.push((0, self.vbr(8)?));
                        } else {
                            let tag = self.take(3)?;
                            let n = if matches!(tag, 1 | 2) {
                                self.vbr(5)?
                            } else {
                                0
                            };
                            def.push((tag, n));
                        }
                    }
                    if id == 0 {
                        info.entry(target).or_default().push(def)
                    } else {
                        defs.push(def)
                    }
                    continue;
                }
                3 => {
                    fields.push(self.vbr(6)?);
                    for _ in 0..self.vbr(6)? {
                        fields.push(self.vbr(6)?);
                    }
                }
                n => {
                    let mut def = defs
                        .get(n as usize - 4)
                        .ok_or("unknown abbreviation")?
                        .iter()
                        .copied();
                    while let Some(field) = def.next() {
                        match field.0 {
                            3 => {
                                let field = def.next().ok_or("missing array field")?;
                                for _ in 0..self.vbr(6)? {
                                    fields.push(self.atom(field)?);
                                }
                            }
                            5 => {
                                let len = self.vbr(6)? as usize;
                                self.at = self.at.next_multiple_of(32);
                                for _ in 0..len {
                                    fields.push(self.take(8)?);
                                }
                                self.at = self.at.next_multiple_of(32);
                            }
                            _ => fields.push(self.atom(field)?),
                        }
                    }
                }
            }
            let (&code, r) = fields.split_first().ok_or("empty record")?;
            if id == 0 && code == 1 {
                target = r[0];
            } else {
                visit(id, code, r)?;
            }
        }
        Ok(())
    }
}

fn signed(v: u64) -> i64 {
    match v {
        1 => i64::MIN,
        v if v & 1 != 0 => -((v >> 1) as i64),
        _ => (v >> 1) as i64,
    }
}

#[derive(Clone, Debug)]
enum Type {
    Void,
    Bool,
    U32,
    U64,
    F32,
    F64,
    Tuple(Vec<usize>),
    Array(usize, usize),
    Fn(usize),
    Other,
}

impl Type {
    fn name(&self) -> Result<&'static str> {
        Ok(match self {
            Self::Bool => "bool",
            Self::U32 => "uint",
            Self::U64 => "uint64_t",
            Self::F32 => "float",
            Self::F64 => "double",
            _ => return Err(format!("unsupported scalar {self:?}")),
        })
    }
}

#[derive(Clone, Debug)]
enum Value {
    Constant(u64),
    Data(Vec<u32>),
    Element(usize, usize),
    Undef,
    Fields(Vec<usize>),
    Global(u64, usize),
    Function(String),
    Local,
}

#[derive(Default, Debug)]
struct Module {
    types: Vec<Type>,
    values: Vec<(usize, Value)>,
    blocks: Vec<Block>,
    early: bool,
}

#[derive(Default, Debug)]
struct Block {
    phi: Vec<(usize, Vec<(usize, usize)>)>,
    body: Vec<Inst>,
    exit: Exit,
}

#[derive(Clone, Copy, Debug, Default)]
enum Exit {
    #[default]
    Return,
    Go(usize),
    If(usize, usize, usize),
}

#[derive(Debug)]
struct Inst {
    id: usize,
    op: u64,
    args: Vec<usize>,
    code: usize,
}

impl Module {
    fn read(bc: &[u8]) -> Result<Self> {
        let mut m = Self::default();
        let mut ty = 0;
        let mut block = 0;
        let mut md = Vec::new();
        let mut entry = false;
        let mut bits = Bits { bytes: bc, at: 32 };
        bits.records(|id, code, r| {
            let u = |i: usize| r[i] as usize;
            match (id, code) {
                (17, 1 | 19) => {}
                (17, _) => m.types.push(match code {
                    2 => Type::Void,
                    3 => Type::F32,
                    4 => Type::F64,
                    7 => match r[0] {
                        1 => Type::Bool,
                        8 | 32 => Type::U32,
                        64 => Type::U64,
                        _ => Type::Other,
                    },
                    11 => Type::Array(u(0), u(1)),
                    18 | 20 => Type::Tuple(r[1..].iter().map(|&v| v as usize).collect()),
                    21 => Type::Fn(u(1)),
                    _ => Type::Other,
                }),
                (8, 7) => m.values.push((u(0), Value::Global(r[1], u(2)))),
                (8, 8) => m.values.push((u(0), Value::Function(String::new()))),
                (11, 1) => ty = u(0),
                (11, _) => m.values.push((
                    ty,
                    match code {
                        2 => Value::Constant(0),
                        22 => Value::Data(r.iter().map(|&x| x as u32).collect()),
                        3 => Value::Undef,
                        4 => Value::Constant(signed(r[0]) as u64),
                        6 => Value::Constant(r[0]),
                        20 if r.len() == 7
                            && m.constant(u(4))? == 0
                            && matches!(m.values[u(2)].1, Value::Global(..)) =>
                        {
                            Value::Element(u(2), u(6))
                        }
                        7 => Value::Fields(r.iter().map(|&x| x as usize).collect()),
                        _ => {
                            return Err(format!(
                                "unknown module constant {code} {:?}",
                                m.types[ty]
                            ));
                        }
                    },
                )),
                (14, 1) => {
                    if let Value::Function(name) = &mut m.values[u(0)].1 {
                        *name = r[1..].iter().map(|&c| c as u8 as char).collect();
                    }
                }
                (15, 1..=3) => md.push(r.to_vec()),
                (15, 4) => {
                    entry = r
                        .iter()
                        .copied()
                        .eq(b"dx.entryPoints".iter().copied().map(u64::from))
                }
                (15, 10) if entry => {
                    if let Some(&props) = md[u(0)].get(4).filter(|&&p| p != 0) {
                        let scalar = |i: u64| m.constant(md[i as usize - 1][1] as usize);
                        for pair in md[props as usize - 1].chunks_exact(2) {
                            if scalar(pair[0])? == 0 {
                                m.early = scalar(pair[1])? & 8 != 0;
                                break;
                            }
                        }
                    }
                }
                (12, 1) => m.blocks.resize_with(u(0), Block::default),
                (12, 10 | 11) => {
                    m.blocks[block].exit = match r {
                        [] => Exit::Return,
                        [_] => Exit::Go(u(0)),
                        [_, _, _] => Exit::If(m.values.len() - u(2), u(0), u(1)),
                        _ => return Err("invalid branch".into()),
                    };
                    block += 1;
                }
                (12, 16) => {
                    let id = m.values.len();
                    let incoming = r[1..]
                        .chunks_exact(2)
                        .map(|p| ((id as i64 - signed(p[0])) as usize, p[1] as usize))
                        .collect();
                    m.blocks[block].phi.push((id, incoming));
                    m.values.push((u(0), Value::Local));
                }
                (12, _) => m.instruction(block, code, r)?,
                _ => {}
            }
            Ok(())
        })?;
        if block == 0 || block != m.blocks.len() {
            return Err("incomplete function".into());
        }
        Ok(m)
    }

    fn instruction(&mut self, block: usize, op: u64, r: &[u64]) -> Result<()> {
        let id = self.values.len();
        // Only phis may use forward references in the emitter's layout.
        let arg = |k: usize| id.checked_sub(r[k] as usize).unwrap_or(usize::MAX);
        if matches!(op, 2 | 26 | 29) && arg(0) >= id
            || op == 38 && arg(1) >= id
            || op == 46 && arg(2) >= id
            || op == 43 && arg(3) >= id
        {
            return Err("forward reference outside phi".into());
        }
        let ty = |k| self.values[arg(k)].0;
        let (start, end, code, ret) = match op {
            2 if r.len() == 3
                || (r.len() == 4
                    && (r[3] == u64::from(super::bitcode::fmf::ARCP)
                        || !matches!(self.types[ty(0)], Type::F32 | Type::F64))) =>
            {
                (0, 2, r[2], ty(0))
            }
            3 => (0, 1, r[2], r[1] as usize),
            28 => (
                0,
                2,
                r[2],
                self.types
                    .iter()
                    .position(|t| matches!(t, Type::Bool))
                    .ok_or("missing i1")?,
            ),
            29 => (0, 3, 0, ty(0)),
            26 => {
                let field = match &self.types[ty(0)] {
                    Type::Tuple(fields) => fields[r[1] as usize],
                    Type::U32 if r[1] == 0 => ty(0), // cmpxchg old value
                    _ => return Err("invalid extract".into()),
                };
                (0, 1, r[1], field)
            }
            34 => {
                if r.len() < 5 || arg(3) >= id || arg(4) >= id || r[1] != (1 << 15) {
                    return Err("unsupported call layout".into());
                }
                let Type::Fn(ret) = self.types[r[2] as usize] else {
                    return Err("invalid call".into());
                };
                if self.constant(arg(4))? == 178
                    || matches!(&self.values[arg(3)].1,Value::Function(f) if f.contains("RayQuery"))
                {
                    return Err("inline ray queries are unsupported".into());
                }
                (5, r.len(), self.constant(arg(4))?, ret)
            }
            43 if r.len() == 5 && self.constant(arg(3))? == 0 => (2, 5, 0, r[1] as usize),
            20 => (0, 1, 0, r[1] as usize),
            44 => (
                0,
                2,
                0,
                self.types
                    .iter()
                    .position(|t| matches!(t, Type::Void))
                    .ok_or("missing void")?,
            ),
            38 => (0, 2, r[2], ty(1)),
            46 => (0, 3, 0, ty(2)),
            _ => return Err(format!("unsupported bitcode instruction {op}")),
        };
        let args = (start..end).map(arg).collect::<Vec<_>>();
        if args.iter().any(|&v| v >= id) {
            return Err("forward reference outside phi".into());
        }
        if !matches!(self.types[ret], Type::Void) {
            self.values.push((ret, Value::Local));
        }
        self.blocks[block].body.push(Inst {
            id,
            op,
            args,
            code: code as usize,
        });
        Ok(())
    }

    fn ty(&self, id: usize) -> &Type {
        &self.types[self.values[id].0]
    }
    fn constant(&self, id: usize) -> Result<u64> {
        match self.values[id].1 {
            Value::Constant(v) => Ok(v),
            _ => Err("expected a constant".into()),
        }
    }
    fn fields(&self, id: usize) -> Result<Vec<u32>> {
        if let Value::Data(v) = &self.values[id].1 {
            return Ok(v.clone());
        }
        if matches!(self.values[id].1, Value::Constant(0)) {
            match self.ty(id) {
                Type::Tuple(f) => return Ok(vec![0; f.len()]),
                Type::Array(n, _) => return Ok(vec![0; *n]),
                _ => {}
            }
        }
        let Value::Fields(ids) = &self.values[id].1 else {
            return Err("expected aggregate".into());
        };
        ids.iter().map(|&x| Ok(self.constant(x)? as u32)).collect()
    }
    fn undef(&self, id: usize) -> bool {
        matches!(self.values[id].1, Value::Undef)
    }
}

const PRELUDE: &str = r#"#ifndef HEAP_SLOTS
#define HEAP_SLOTS 1000000u
#endif
static const uint NULL_SLOT = HEAP_SLOTS - 1u;
static const uint TITLE_LIMIT = NULL_SLOT - 1u - (1u << 17u) - (1u << 18u);
static const uint HEAP_VIEW_SLOT = TITLE_LIMIT + 1u;
"#;

fn shape(kind: u8, uav: bool) -> Result<&'static str> {
    Ok(match kind {
        1 => "tex1d",
        129 => "tex1du",
        2 => "tex2d",
        130 => "tex2du",
        4 => "tex3d",
        132 => "tex3du",
        5 if !uav => "texcube",
        6 => "tex1darray",
        7 => "tex2darray",
        135 => "tex2darrayu",
        10 => "buf",
        138 if !uav => "bufu",
        11 if !uav => "raw",
        _ => return Err(format!("unrepresentable table shape {kind}")),
    })
}

#[derive(Default)]
struct User {
    // Map source dwords to the list-based interface that apply() extends.
    words: BTreeMap<u32, u32>,
    zero: Option<u32>,
    source_zero: Option<u32>,
    size: u32,
}

fn bindings(
    h: &HostShader,
    lists: &HostShader,
    native: &NativeProgram,
    out: &mut AotHlslProgram,
) -> Result<User> {
    use super::{SLOT_SHIFTS, SLOT_TABLES, USER_PROMOTED_SRV_SHIFTS, USER_ZERO};
    if native.used.iter().any(|u| u.root == RootType::ResourceHeap)
        && super::view_title_limit() == 0
    {
        return Err("direct heap translation requires configured view limits".into());
    }
    if h.packed_shifts
        || !h.promoted_samplers.is_empty()
        || !h.direct_constants.is_empty()
        || !h.half_views.is_empty()
    {
        return Err("unsupported replacement ABI".into());
    }
    let ps = h.stage == HwStage::Ps;
    let first = native
        .layout
        .iter()
        .map(|p| u32::from(p.user_data) + p.sgprs)
        .max()
        .unwrap_or(0)
        .saturating_sub(if crate::spill::is_spilled(native) {
            16
        } else {
            0
        });
    let mut occupied = BTreeSet::new();
    for u in &lists.user_data {
        if u.root != RootType::Other(USER_ZERO) {
            occupied.insert(u.index);
            if ps && matches!(u.root, RootType::Other(_)) {
                return Err("host-dependent pixel user-data order".into());
            }
        }
    }
    let mut user = User {
        size: occupied.last().map_or(0, |i| i + 1),
        ..Default::default()
    };
    // USER_ZERO is allocated after the console layout, even on a different
    // card from the one doing the offline translation.
    if ps && !occupied.is_empty() {
        occupied.insert(first);
    }
    let raw_table = h.promoted_table_srvs.iter().any(|e| e.3 == 11);
    let shift = if raw_table || !h.promoted_srvs.is_empty() {
        let src = h
            .user_data
            .iter()
            .find(|u| u.root == RootType::Other(USER_PROMOTED_SRV_SHIFTS))
            .ok_or("missing shift word")?
            .index;
        let dst = std::iter::once(src)
            .chain(0..32)
            .find(|d| *d < 32 && !occupied.contains(d))
            .ok_or("no portable shift word")?;
        user.size = user.size.max(dst + 1);
        occupied.insert(dst);
        user.words.insert(src, dst);
        Some(dst)
    } else {
        None
    };
    user.size = user.size.next_multiple_of(4);
    if ps && user.size != 0 {
        // Only a hole *inside* the smaller root constant range is zero on
        // every vendor. Never read a graphics-only extension of that range.
        user.zero = (0..user.size).find(|i| !occupied.contains(i));
        if user.zero.is_none() {
            return Err("no common graphics zero word".into());
        }
    }
    for u in &h.user_data {
        if u.root == RootType::Other(USER_ZERO) {
            user.source_zero = Some(u.index);
            continue;
        }
        if u.root == RootType::Other(USER_PROMOTED_SRV_SHIFTS) {
            continue;
        }
        let dst = lists
            .user_data
            .iter()
            .find(|l| (u.root, u.slot, u.dword) == (l.root, l.slot, l.dword))
            .ok_or("user-data binding absent from list interface")?;
        user.words.insert(u.index, dst.index);
    }
    let mut cbvs = lists.root_cbvs.clone();
    let mut srvs = lists.root_srvs.clone();
    srvs.retain(|s| !matches!(*s, SLOT_TABLES | SLOT_SHIFTS) || h.root_srvs.contains(s));
    if let Some(dw) = shift {
        if !h.promoted_srvs.is_empty() {
            writeln!(out.srvs, "shift {dw}").unwrap();
        }
        if raw_table {
            writeln!(out.tsrvs, "shift {dw}").unwrap();
        }
    }
    for &(r, s, e) in &h.promoted_cbvs {
        if r < super::PROMOTED_CBV_BASE || cbvs.contains(&r) {
            return Err("invalid promoted CBV".into());
        }
        cbvs.push(r);
        writeln!(out.cbvs, "{r} {s} {e}").unwrap();
    }
    for &(r, s, e, n) in &h.promoted_srvs {
        if !(128..144).contains(&r) || !(16..=65536).contains(&n) || srvs.contains(&r) {
            return Err("invalid promoted SRV".into());
        }
        srvs.push(r);
        writeln!(out.srvs, "{r} {s} {e} {n}").unwrap();
    }
    for &(r, s, e, k) in &h.promoted_table_srvs {
        if k == 11 && (r >= 16 || srvs.contains(&(143 - r))) {
            return Err("overlapping shift bits".into());
        }
        writeln!(out.tsrvs, "{r} {s} {e} {}", shape(k, false)?).unwrap();
    }
    if h.promoted_table_uavs.len() > 16 {
        return Err("too many table UAVs".into());
    }
    for &(r, s, e, k) in &h.promoted_table_uavs {
        writeln!(out.tuavs, "{r} {s} {e} {}", shape(k, true)?).unwrap();
    }
    // A replacement loses the translator's table bundle. Charge one table
    // per SRV even when the lowering happened to bundle several.
    let tables = super::promoted_tables_of(
        h.promoted_table_srvs.len(),
        0,
        0,
        h.promoted_table_uavs.len(),
    );
    let worst = occupied.last().map_or(0, |d| (d + 1).next_multiple_of(4));
    let cost = super::root_dwords_of(worst, &cbvs, &srvs, &lists.root_uavs, tables);
    if h.has_promotions() && cost > super::stage_root_cap(h.stage) {
        return Err("promotion budget exceeded".into());
    }
    if !h.root_srvs.iter().all(|s| srvs.contains(s))
        || !h.root_cbvs.iter().all(|s| cbvs.contains(s))
        || !h.root_uavs.iter().all(|s| lists.root_uavs.contains(s))
        || h.samplers != lists.samplers
        || h.static_samplers != lists.static_samplers
    {
        return Err("root binding mismatch".into());
    }
    Ok(user)
}

fn part<'a>(c: &Container<'a>, kind: FourCC) -> Result<&'a [u8]> {
    c.part(kind)
        .map(|p| p.data)
        .ok_or_else(|| format!("missing {kind}"))
}

fn word(d: &[u8], i: usize) -> Result<u32> {
    crate::dxbc::u32_at(d, i).map_err(|e| e.to_string())
}

// Module input/output ids follow PSV element order, while ISG1 and OSG1
// are sorted by register and component. Put them back into id order.
fn signature(c: &Container, input: bool) -> Result<Vec<SigElement>> {
    let sig = part(c, if input { FourCC::ISG1 } else { FourCC::OSG1 })?;
    let mut rows = super::signature(sig).map_err(|e| e.to_string())?;
    for (i, e) in rows.iter_mut().enumerate() {
        let mask = sig[word(sig, 4)? as usize + 32 * i + 25];
        e.usage = (if input { mask } else { !mask & 15 }) >> e.col;
    }
    if rows.is_empty() {
        return Ok(rows);
    }
    let d = part(c, FourCC::PSV0)?;
    let mut pos = 4 + word(d, 0)? as usize;
    let count = word(d, pos)? as usize;
    pos += 4;
    if count != 0 {
        pos += 4 + word(d, pos)? as usize * count;
    }
    pos += 4 + word(d, pos)? as usize;
    let indices = pos + 4;
    pos += 4 + word(d, pos)? as usize * 4;
    let size = word(d, pos)? as usize;
    pos += 4;
    if !input {
        pos += size * d[32] as usize;
    }
    let mut result = Vec::new();
    for i in 0..rows.len() {
        let p = &d[pos + i * size..];
        let index = word(d, indices + 4 * word(p, 4)? as usize)?;
        let row = (p[10] & 64 != 0).then_some(u32::from(p[9]));
        let col = (p[10] >> 4) & 3;
        let id = rows
            .iter()
            .position(|e| (e.index, e.kind, e.row, e.col) == (index, p[11], row, col))
            .ok_or("unmatched signature row")?;
        let mut e = rows.remove(id);
        e.interp = p[13];
        result.push(e);
    }
    Ok(result)
}

fn vector(ty: &str, n: usize) -> String {
    if n == 1 {
        ty.to_owned()
    } else {
        format!("{ty}{n}")
    }
}
fn component(n: usize) -> Result<char> {
    "xyzw"
        .chars()
        .nth(n)
        .ok_or_else(|| "unsupported component".into())
}

fn declaration(out: &mut String, rows: &[SigElement], input: bool) -> Result<()> {
    if rows.is_empty() {
        return Ok(());
    }
    let name = if input { "PSInput" } else { "PSOutput" };
    writeln!(out, "struct {name} {{").unwrap();
    let mut packed = Vec::<(u8, u8)>::new();
    for (i, e) in rows.iter().enumerate() {
        if !e
            .name
            .starts_with(|c: char| c.is_ascii_alphabetic() || c == '_')
            || !e
                .name
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '_')
            || e.name.ends_with(|c: char| c.is_ascii_digit())
        {
            return Err("invalid semantic".into());
        }
        if input && let Some(r) = e.row {
            let next = packed
                .iter()
                .position(|&(mode, n)| mode == e.interp && n + e.cols <= 4)
                .unwrap_or(packed.len());
            if next == packed.len() {
                packed.push((e.interp, 0));
            }
            if r as usize != next || e.col != packed[next].1 {
                return Err("pixel input cannot be packed in signature order".into());
            }
            packed[next].1 += e.cols;
        }
        if !input
            && (e.col != 0
                || (e.kind == 16 && e.row != Some(e.index))
                || e.usage != ((1 << e.cols) - 1))
        {
            return Err("partial pixel output".into());
        }
        let ty = match (e.kind, e.comp) {
            (13, _) => "bool",
            (_, 9) => "float",
            (_, 4) => "int",
            (_, 5) => "uint",
            _ => return Err("unsupported component type".into()),
        };
        let mode = match e.interp {
            0 | 2 => "",
            1 => "nointerpolation ",
            3 => "centroid ",
            4 => "noperspective ",
            5 => "noperspective centroid ",
            6 => "sample ",
            7 => "noperspective sample ",
            _ => return Err("unsupported interpolation".into()),
        };
        writeln!(
            out,
            "    {mode}{} f{i} : {}{};",
            vector(ty, e.cols as usize),
            e.name,
            e.index
        )
        .unwrap();
    }
    out.push_str("};\n");
    Ok(())
}

fn binary(op: usize, t: &Type, a: &str, b: &str) -> Result<String> {
    if matches!(t, Type::Bool) {
        return Ok(match op {
            10 => format!("{a} && {b}"),
            11 => format!("{a} || {b}"),
            12 => format!("{a} != {b}"),
            _ => return Err("unsupported bool arithmetic".into()),
        });
    }
    let sign = if matches!(t, Type::U64) {
        "int64_t"
    } else {
        "int"
    };
    if op == 9 {
        return Ok(format!("{}({sign}({a}) >> {b})", t.name()?));
    }
    if op == 4 && !matches!(t, Type::F32 | Type::F64) {
        return Ok(format!("{}({sign}({a}) / {sign}({b}))", t.name()?));
    }
    let sym = match op {
        0 => "+",
        1 => "-",
        2 => "*",
        3 | 4 => "/",
        5 => "%",
        7 => "<<",
        8 => ">>",
        10 => "&",
        11 => "|",
        12 => "^",
        _ => return Err("unsupported binary op".into()),
    };
    Ok(format!("{a} {sym} {b}"))
}

fn compare(p: usize, ty: &Type, a: &str, b: &str) -> Result<String> {
    let sym = match p {
        1 | 32 => "==",
        2 | 34 | 38 => ">",
        3 | 35 | 39 => ">=",
        4 | 36 | 40 => "<",
        5 | 37 | 41 => "<=",
        14 | 33 => "!=",
        6 => return Ok(format!("({a} < {b}) || ({a} > {b})")),
        7 => return Ok(format!("!isnan({a}) && !isnan({b})")),
        8 => return Ok(format!("isnan({a}) || isnan({b})")),
        9..=13 => return Ok(format!("!({})", compare(15 - p, ty, a, b)?)),
        _ => return Err(format!("unknown predicate {p}")),
    };
    Ok(if p >= 38 {
        let t = if matches!(ty, Type::U64) {
            "int64_t"
        } else {
            "int"
        };
        format!("{t}({a}) {sym} {t}({b})")
    } else {
        format!("{a} {sym} {b}")
    })
}

fn cast(code: usize, from: &Type, to: &Type, x: &str) -> Result<String> {
    let dst = to.name()?;
    Ok(match (code, from, to) {
        (0, _, Type::Bool) => format!("({x} & 1u) != 0u"),
        (0 | 1 | 3 | 5 | 7, _, _) => format!("{dst}({x})"),
        (2, Type::Bool, _) => format!("({x} ? ~{dst}(0) : {dst}(0))"),
        (2 | 6, Type::U32, _) => format!("{dst}(int({x}))"),
        (6, Type::U64, _) => format!("{dst}(int64_t({x}))"),
        (4, _, Type::U32) => format!("uint(int({x}))"),
        (4, _, Type::U64) => format!("uint64_t(int64_t({x}))"),
        (11, Type::U32, Type::F32) => format!("asfloat({x})"),
        (11, Type::F32, Type::U32) => format!("asuint({x})"),
        _ => return Err(format!("unsupported cast {code} {from:?} to {to:?}")),
    })
}

fn scalar(t: &Type, v: u64) -> Result<String> {
    Ok(match t {
        Type::Bool => (v != 0).to_string(),
        Type::U32 => format!("{}u", v as u32),
        Type::U64 => format!("0x{v:016x}ull"),
        Type::F32 => format!("asfloat(0x{:08x}u)", v as u32),
        _ => return Err("unsupported literal".into()),
    })
}

#[derive(Clone, Debug)]
struct Resource {
    name: String,
    kind: u32,
    props: u32,
    heap: Option<String>,
}
impl Resource {
    fn dimensions(&self) -> Result<(usize, usize)> {
        Ok(match self.kind & 255 {
            1 => (1, 1),
            2 | 3 => (2, 2),
            4 | 5 => (3, 3),
            6 => (2, 1),
            7 | 8 => (3, 2),
            9 => (4, 3),
            10..=12 => (1, 1),
            _ => return Err("unsupported resource dimension".into()),
        })
    }

    fn ty(&self) -> Result<String> {
        let kind = self.kind & 255;
        if kind == 14 {
            return Ok(if self.kind & 0x8000 != 0 {
                "SamplerComparisonState"
            } else {
                "SamplerState"
            }
            .into());
        }
        let mut s = if self.kind & 0x4000 != 0 {
            "globallycoherent "
        } else {
            ""
        }
        .to_owned();
        if self.kind & 0x2000 != 0 {
            s += "RasterizerOrdered"
        } else if self.kind & 0x1000 != 0 {
            s += "RW"
        }
        s += match kind {
            1 => "Texture1D",
            2 => "Texture2D",
            3 => "Texture2DMS",
            4 => "Texture3D",
            5 => "TextureCube",
            6 => "Texture1DArray",
            7 => "Texture2DArray",
            8 => "Texture2DMSArray",
            9 => "TextureCubeArray",
            10 => "Buffer",
            11 => "ByteAddressBuffer",
            12 => "StructuredBuffer",
            13 => return Ok("ConstantBuffer<ConstantRows>".into()),
            _ => return Err(format!("unsupported handle {kind}")),
        };
        if kind == 12 {
            if self.props == 0 || !self.props.is_multiple_of(4) {
                return Err("unsupported structured stride".into());
            }
            write!(s, "<Record{}>", self.props).unwrap();
        } else if kind != 11 {
            let scalar = match self.props & 255 {
                4 => "int",
                5 => "uint",
                7 => "uint64_t",
                9 => "float",
                _ => return Err("unsupported typed resource".into()),
            };
            let count = (self.props >> 8) & 255;
            if !(1..=4).contains(&count) {
                return Err("invalid resource components".into());
            }
            write!(s, "<{}>", vector(scalar, count as usize)).unwrap();
        }
        Ok(s)
    }
}

struct Emitter<'a> {
    m: &'a Module,
    user: User,
    inputs: Vec<SigElement>,
    outputs: Vec<SigElement>,
    globals: String,
    locals: String,
    resources: BTreeMap<usize, Resource>,
    declared: BTreeSet<String>,
    rows: BTreeMap<usize, u32>,
    // Original zero word, and row expressions with that zero added.
    offsets: BTreeMap<usize, u32>,
    ptrs: BTreeMap<usize, String>,
    needs_quad: bool,
    sequence: usize,
    uniform: BTreeSet<usize>,
}

impl Emitter<'_> {
    fn value(&self, i: usize) -> Result<String> {
        match self.m.values[i].1 {
            Value::Local | Value::Global(..) => Ok(format!("v{i}")),
            Value::Constant(v) => scalar(self.m.ty(i), v),
            Value::Undef => Ok("0".into()),
            _ => Err("expected scalar value".into()),
        }
    }

    fn local(&mut self, id: usize, t: &str) {
        writeln!(self.locals, "    {t} v{id} = ({t})0;").unwrap();
    }
    fn global_arrays(&mut self) -> Result<()> {
        for (i, (_, val)) in self.m.values.iter().enumerate() {
            if let Value::Element(array, index) = *val {
                self.ptrs
                    .insert(i, format!("v{array}[{}]", self.value(index)?));
            }
            let Value::Global(flags, init) = *val else {
                continue;
            };
            let Type::Array(n, t) = *self.m.ty(i) else {
                continue;
            };
            if flags >> 2 == 3 {
                writeln!(
                    self.globals,
                    "groupshared {} v{i}[{n}];",
                    self.m.types[t].name()?
                )
                .unwrap();
            } else if init != 0 {
                let v = self.m.fields(init - 1)?;
                let k = if flags & 1 != 0 {
                    "static const"
                } else {
                    "static"
                };
                let values = v
                    .iter()
                    .map(|x| format!("{x}u"))
                    .collect::<Vec<_>>()
                    .join(", ");
                writeln!(self.globals, "{k} uint v{i}[{n}] = {{ {values} }};").unwrap();
            }
        }
        Ok(())
    }

    fn handle(&mut self, id: usize, code: usize, a: &[usize]) -> Result<()> {
        let m = self.m;
        let mut res = Resource {
            name: format!("r{id}"),
            kind: 0,
            props: 0,
            heap: None,
        };
        match code {
            217 => {
                let bind = m.fields(a[0])?;
                let [r, last, space, kind] = bind[..] else {
                    return Err("invalid binding".into());
                };
                if r != last || m.constant(a[1])? != u64::from(r) {
                    return Err("dynamic root binding".into());
                }
                let class = "tubs"
                    .chars()
                    .nth(kind as usize)
                    .ok_or("invalid resource class")?;
                res.name = format!("{class}{r}_s{space}");
            }
            218 => {
                let index = self.value(a[0])?;
                let (heap, index) = if m.constant(a[1])? != 0 {
                    ("Sampler", index)
                } else {
                    ("Resource", format!("min({index}, NULL_SLOT)"))
                };
                let index = if m.constant(a[2])? != 0 {
                    format!("NonUniformResourceIndex({index})")
                } else {
                    index
                };
                res.heap = Some(format!("{heap}DescriptorHeap[{index}]"));
            }
            216 => {
                res = self.resources.get(&a[0]).ok_or("unknown handle")?.clone();
                let p = m.fields(a[1])?;
                res.kind = p[0];
                res.props = p[1];
                if res.kind & 255 == 13
                    && res.heap.is_some()
                    && self.declared.insert("ConstantRows".into())
                {
                    self.globals
                        .push_str("struct ConstantRows { uint4 data[4096]; };\n");
                }
                if res.kind & 255 == 12 && self.declared.insert(format!("Record{}", p[1])) {
                    writeln!(
                        self.globals,
                        "struct Record{} {{ uint d[{}]; }};",
                        p[1],
                        p[1] / 4
                    )
                    .unwrap();
                }
                if res.heap.is_none() {
                    let name = &res.name;
                    let (reg, space) = name.split_once("_s").ok_or("invalid register")?;
                    let decl = if res.kind & 255 == 13 {
                        let n = if name == "b0_s0" {
                            self.user.size / 4
                        } else {
                            res.props.div_ceil(16)
                        };
                        if n == 0 {
                            return Err("zero length cbuffer".into());
                        }
                        format!(
                            "cbuffer C{name} : register({reg}, space{space}) {{ uint4 {name}[{n}]; }}"
                        )
                    } else {
                        format!("{} {name} : register({reg}, space{space});", res.ty()?)
                    };
                    if self.declared.insert(decl.clone()) {
                        writeln!(self.globals, "{decl}").unwrap();
                    }
                }
            }
            _ => unreachable!(),
        }
        self.resources.insert(id, res);
        Ok(())
    }

    // Heap locals live exactly as long as the instruction using them. An
    // opaque handle cannot be loop-carried or assigned through an HLSL phi.
    fn resource(&mut self, id: usize, out: &mut String) -> Result<Resource> {
        let mut r = self
            .resources
            .get(&id)
            .ok_or("unsupported handle phi")?
            .clone();
        if let Some(heap) = &r.heap {
            self.sequence += 1;
            r.name = format!("view{}", self.sequence);
            writeln!(out, "{} {} = {heap};", r.ty()?, r.name).unwrap();
        }
        Ok(r)
    }

    fn instruction(&mut self, i: &Inst, out: &mut String) -> Result<()> {
        let &Inst {
            id,
            op,
            ref args,
            code,
        } = i;
        let m = self.m;
        let a = &args[..];
        // Constant-buffer dwords with constant rows, and pure expressions of
        // them, are identical across the wave. A redundant first-lane read
        // on such a sampler index would taint an implicit gradient in DXC.
        if (op == 26 && self.rows.contains_key(&a[0]))
            || (matches!(op, 2 | 3 | 26 | 28 | 29)
                && a.iter()
                    .all(|i| self.uniform.contains(i) || m.constant(*i).is_ok()))
        {
            self.uniform.insert(id);
        }
        let val = |n: usize| self.value(a[n]);
        let expr = match op {
            2 => {
                let expr = binary(code, m.ty(id), &val(0)?, &val(1)?)?;
                if code == 0 {
                    for (x, y) in [(0, 1), (1, 0)] {
                        if let Some(z) = self.offsets.get(&a[x])
                            && let Ok(v) = m.constant(a[y])
                        {
                            self.offsets.insert(id, z.wrapping_add(v as u32));
                        }
                    }
                }
                expr
            }
            3 => cast(code, m.ty(a[0]), m.ty(id), &val(0)?)?,
            28 => compare(code, m.ty(a[0]), &val(0)?, &val(1)?)?,
            29 => {
                let mut yes = val(0)?;
                let no = val(1)?;
                let slot = super::heap_view_slot() as u64;
                if m.constant(a[0]).ok() == Some(slot) {
                    if self.heap_select(a[1], a[2]) {
                        yes = "HEAP_VIEW_SLOT".into();
                    } else if slot >= 1024 {
                        return Err("unrecognized heap view slot select".into());
                    }
                } else if slot >= 1024 && m.constant(a[1]).ok() == Some(slot) {
                    return Err("unrecognized heap view slot select".into());
                }
                format!("{} ? {yes} : {no}", val(2)?)
            }
            26 => {
                if let Some(&row) = self.rows.get(&a[0]) {
                    let src = row * 4 + code as u32;
                    if Some(src) == self.user.source_zero {
                        self.offsets.insert(id, 0);
                        "0u".into()
                    } else {
                        let dst = *self.user.words.get(&src).ok_or("unmapped user dword")?;
                        let idx = if let Some(z) = self.user.zero {
                            format!(
                                "{}u + b0_s0[{}].{}",
                                dst / 4,
                                z / 4,
                                component((z % 4) as usize)?
                            )
                        } else {
                            (dst / 4).to_string()
                        };
                        format!("b0_s0[{idx}].{}", component((dst % 4) as usize)?)
                    }
                } else if matches!(m.ty(a[0]), Type::U32) && code == 0 {
                    val(0)?
                } else {
                    format!("{}.{}", val(0)?, component(code)?)
                }
            }
            43 => {
                self.ptrs.insert(id, format!("{}[{}]", val(0)?, val(2)?));
                return Ok(());
            }
            20 => self
                .ptrs
                .get(&a[0])
                .ok_or("unsupported load pointer")?
                .clone(),
            44 => {
                writeln!(
                    out,
                    "{} = {};",
                    self.ptrs.get(&a[0]).ok_or("unsupported store pointer")?,
                    val(1)?
                )
                .unwrap();
                return Ok(());
            }
            38 | 46 => {
                let ptr = self.ptrs.get(&a[0]).ok_or("unsupported atomic pointer")?;
                let name = if op == 46 {
                    "CompareExchange"
                } else {
                    match code {
                        0 => "Exchange",
                        1 | 2 => "Add",
                        3 => "And",
                        5 => "Or",
                        6 => "Xor",
                        9 => "Max",
                        10 => "Min",
                        _ => return Err("unsupported shared atomic".into()),
                    }
                };
                let mut rhs = val(1)?;
                if op == 46 {
                    write!(rhs, ", {}", val(2)?).unwrap();
                } else if code == 2 {
                    rhs = format!("0u - {rhs}");
                }
                writeln!(out, "Interlocked{name}({ptr}, {rhs}, v{id});").unwrap();
                self.local(id, "uint");
                return Ok(());
            }
            34 => return self.call(id, code, a, out),
            _ => return Err("unexpected instruction".into()),
        };
        self.local(id, m.ty(id).name()?);
        writeln!(out, "v{id} = {expr};").unwrap();
        Ok(())
    }

    // The heap view literal can also be an ordinary constant (in particular
    // 1 with no process heap configured). Match the tagged table selection
    // by its data dependency, never by global string/constant substitution.
    fn heap_select(&self, entry: usize, cond: usize) -> bool {
        let def = |id| {
            self.m
                .blocks
                .iter()
                .flat_map(|b| &b.body)
                .find(|i| i.id == id && i.op != 34)
        };
        let Some(test) = def(cond) else { return false };
        if test.op != 28 || self.m.constant(test.args[1]).ok() != Some(0) {
            return false;
        }
        let x = test.args[0];
        (test.code == 40 && x == entry)
            || (test.code == 33
                && def(x).is_some_and(|s| {
                    s.op == 2
                        && s.code == 8
                        && s.args[0] == entry
                        && self.m.constant(s.args[1]).ok() == Some(31)
                }))
    }

    fn call(&mut self, id: usize, op: usize, a: &[usize], out: &mut String) -> Result<()> {
        let m = self.m;
        self.needs_quad |= matches!(op,60|61|64|73|74|80|81|83..=86|110..=123|221);
        if matches!(op, 216..=218) {
            return self.handle(id, op, a);
        }
        if matches!(op,59..=69|72..=74|78|79|81|139|140) {
            return self.access(id, op, a, out);
        }
        let s = a
            .iter()
            .map(|&i| self.value(i))
            .collect::<Result<Vec<_>>>()?;
        let k = |n: usize| m.constant(a[n]).map(|v| v as usize);
        let x = |n: usize| s[n].as_str();
        let expr = match op {
            4 | 5 | 137 => {
                let idx = k(0)?;
                let e = if op == 5 { &self.outputs } else { &self.inputs }
                    .get(idx)
                    .ok_or("signature id")?;
                if k(1)? != 0 || k(2)? >= e.cols as usize {
                    return Err("signature subscript".into());
                }
                let f = format!("f{idx}.{}", component(k(2)?)?);
                if op == 5 {
                    let val = if e.comp == 4 {
                        format!("int({})", x(3))
                    } else {
                        x(3).to_owned()
                    };
                    writeln!(out, "result.{f} = {val};").unwrap();
                    return Ok(());
                }
                if op == 137 {
                    format!("GetAttributeAtVertex(pin.{f}, {})", x(3))
                } else if e.kind == 13 {
                    format!("uint(pin.{f})")
                } else if e.comp == 4 {
                    format!("asuint(pin.{f})")
                } else {
                    format!("pin.{f}")
                }
            }
            118 if self.uniform.contains(&a[0]) => s[0].clone(),
            6..=10 | 12..=31 | 83..=86 | 113..=118 | 122 | 130 | 131 | 101 => {
                let fun = match op {
                    6 => "abs",
                    7 => "saturate",
                    8 => "isnan",
                    9 => "isinf",
                    10 => "isfinite",
                    12 => "cos",
                    13 => "sin",
                    14 => "tan",
                    15 => "acos",
                    16 => "asin",
                    17 => "atan",
                    18 => "cosh",
                    19 => "sinh",
                    20 => "tanh",
                    21 => "exp2",
                    22 => "frac",
                    23 => "log2",
                    24 => "sqrt",
                    25 => "rsqrt",
                    26 => "round",
                    27 => "floor",
                    28 => "ceil",
                    29 => "trunc",
                    30 => "reversebits",
                    31 => "countbits",
                    83 => "ddx_coarse",
                    84 => "ddy_coarse",
                    85 => "ddx_fine",
                    86 => "ddy_fine",
                    101 => "asdouble",
                    113 => "WaveActiveAnyTrue",
                    114 => "WaveActiveAllTrue",
                    115 => "WaveActiveAllEqual",
                    116 => "WaveActiveBallot",
                    117 => "WaveReadLaneAt",
                    118 => "WaveReadLaneFirst",
                    122 => "QuadReadLaneAt",
                    130 => "f32tof16",
                    131 => "f16tof32",
                    _ => unreachable!(),
                };
                format!("{fun}({})", s.join(", "))
            }
            32 => format!("uint(firstbitlow({}))", x(0)),
            // DXIL FirstbitHi counts from the MSB, HLSL firstbithigh from the LSB.
            33 | 34 => {
                let v = if op == 34 {
                    format!("int({})", x(0))
                } else {
                    s[0].clone()
                };
                format!(
                    "(uint(firstbithigh({v})) == 0xffffffffu ? 0xffffffffu : 31u - uint(firstbithigh({v})))"
                )
            }
            40 if super::view_title_limit() != 0
                && m.constant(a[1]).ok() == Some(u64::from(super::view_title_limit())) =>
            {
                format!("min({}, TITLE_LIMIT)", x(0))
            }
            40 if super::view_heap_limit() != 0
                && m.constant(a[1]).ok() == Some(u64::from(super::view_heap_limit()))
                && m.blocks
                    .iter()
                    .flat_map(|b| &b.body)
                    .any(|i| i.op == 34 && i.code == 218 && i.args[0] == id) =>
            {
                format!("min({}, NULL_SLOT)", x(0))
            }
            35..=40 => {
                let fun = if !op.is_multiple_of(2) { "max" } else { "min" };
                if matches!(op, 37 | 38) {
                    format!("uint({fun}(int({}), int({})))", x(0), x(1))
                } else {
                    format!("{fun}({}, {})", x(0), x(1))
                }
            }
            46 => format!("mad({}, {}, {})", x(0), x(1), x(2)),
            48 | 49 => format!("{} * {} + {}", x(0), x(1), x(2)),
            51 | 52 => {
                let (w, o, v) = (x(0), x(1), x(2));
                let shift = format!("({o} & 31u)");
                let width = format!("min({w} & 31u, 32u - {shift})");
                if op == 52 {
                    format!("({v} >> {shift}) & ((1u << ({w} & 31u)) - 1u)")
                } else {
                    format!(
                        "({width} == 0u ? 0u : uint(int({v} << ((32u - {shift} - {width}) & 31u)) >> ((32u - {width}) & 31u)))"
                    )
                }
            }
            54..=56 => {
                let n = op - 52;
                format!(
                    "dot(float{n}({}), float{n}({}))",
                    s[..n].join(", "),
                    s[n..].join(", ")
                )
            }
            80 => {
                let name = match k(0)? {
                    2 => "DeviceMemoryBarrier",
                    3 => "DeviceMemoryBarrierWithGroupSync",
                    8 => "GroupMemoryBarrier",
                    9 => "GroupMemoryBarrierWithGroupSync",
                    10 => "AllMemoryBarrier",
                    11 => "AllMemoryBarrierWithGroupSync",
                    _ => return Err(format!("unsupported barrier {}", k(0)?)),
                };
                writeln!(out, "{name}();").unwrap();
                return Ok(());
            }
            82 => {
                writeln!(out, "if ({}) discard;", x(0)).unwrap();
                return Ok(());
            }
            93..=95 => format!(
                "{}.{}",
                ["dispatchId", "groupId", "localId"][op - 93],
                component(k(0)?)?
            ),
            96 => "localIndex".into(),
            102 => {
                self.local(id, "uint2");
                writeln!(out, "asuint({}, v{id}.x, v{id}.y);", x(0)).unwrap();
                return Ok(());
            }
            110 => "WaveIsFirstLane()".into(),
            111 => "WaveGetLaneIndex()".into(),
            112 => "WaveGetLaneCount()".into(),
            119 | 121 => {
                let name = match (op, k(1)?) {
                    (119, 0) => "WaveActiveSum",
                    (119, 1) => "WaveActiveProduct",
                    (119, 2) => "WaveActiveMin",
                    (119, 3) => "WaveActiveMax",
                    (121, 0) => "WavePrefixSum",
                    (121, 1) => "WavePrefixProduct",
                    _ => return Err("wave operation".into()),
                };
                if k(1)? >= 2 && k(2)? == 0 && matches!(m.ty(a[0]), Type::U32) {
                    format!("uint({name}(int({})))", x(0))
                } else {
                    format!("{name}({})", x(0))
                }
            }
            120 | 123 => {
                let name = if op == 120 {
                    ["WaveActiveBitAnd", "WaveActiveBitOr", "WaveActiveBitXor"]
                } else {
                    [
                        "QuadReadAcrossX",
                        "QuadReadAcrossY",
                        "QuadReadAcrossDiagonal",
                    ]
                };
                format!("{}({})", name.get(k(1)?).ok_or("invalid lane op")?, x(0))
            }
            221 => "IsHelperLane()".into(),
            _ => return Err(format!("unsupported dx.op {op}")),
        };
        self.local(id, if op == 116 { "uint4" } else { m.ty(id).name()? });
        writeln!(out, "v{id} = {expr};").unwrap();
        Ok(())
    }

    fn access(&mut self, id: usize, op: usize, a: &[usize], out: &mut String) -> Result<()> {
        let m = self.m;
        let r = self.resource(a[0], out)?;
        let name = &r.name;
        let kind = r.kind & 255;
        let uav = r.kind & 0x1000 != 0;
        if op == 59 {
            if name == "b0_s0" {
                let row = m
                    .constant(a[1])
                    .ok()
                    .map(|v| v as u32)
                    .or_else(|| self.offsets.get(&a[1]).copied())
                    .ok_or("dynamic user-data row")?;
                self.rows.insert(id, row);
            } else {
                self.local(id, "uint4");
                let field = if r.heap.is_some() { ".data" } else { "" };
                writeln!(out, "v{id} = {name}{field}[{}];", self.value(a[1])?).unwrap();
            }
            return Ok(());
        }
        let (dims, spatial) = r.dimensions()?;
        let v = |i: usize| self.value(a[i]);
        let k = |i: usize| m.constant(a[i]).map(|x| x as u32);
        let vec = |ty: &str, start: usize, n: usize| -> Result<String> {
            let args = (start..start + n)
                .map(v)
                .collect::<Result<Vec<_>>>()?
                .join(", ");
            Ok(format!("{}({args})", vector(ty, n)))
        };
        let mut ty = "float4".to_owned();
        let expr = match op {
            60..=65 | 73 | 74 | 81 => {
                let mut params = vec![vec("float", 2, if op == 81 { spatial } else { dims })?];
                let fun = match op {
                    60 => "Sample",
                    61 => {
                        params.push(v(9)?);
                        "SampleBias"
                    }
                    62 => {
                        params.push(v(9)?);
                        "SampleLevel"
                    }
                    63 => {
                        params.extend([vec("float", 9, spatial)?, vec("float", 12, spatial)?]);
                        "SampleGrad"
                    }
                    64 | 65 => {
                        params.push(v(9)?);
                        if op == 64 {
                            "SampleCmp"
                        } else {
                            "SampleCmpLevelZero"
                        }
                    }
                    73 => *["GatherRed", "GatherGreen", "GatherBlue", "GatherAlpha"]
                        .get(k(8)? as usize)
                        .ok_or("gather component")?,
                    74 => {
                        params.push(v(9)?);
                        "GatherCmp"
                    }
                    81 => {
                        ty = "float".into();
                        if k(5)? != 0 {
                            "CalculateLevelOfDetail"
                        } else {
                            "CalculateLevelOfDetailUnclamped"
                        }
                    }
                    _ => unreachable!(),
                };
                if op != 81 {
                    let offset = if matches!(kind, 5 | 9) { 0 } else { spatial };
                    let clamp = matches!(op, 60 | 61 | 63 | 64) && !m.undef(*a.last().unwrap());
                    if offset > 0
                        && (clamp || (6..6 + offset).any(|j| !m.undef(a[j]) && k(j) != Ok(0)))
                    {
                        params.push(vec("int", 6, offset)?);
                    }
                    if clamp {
                        params.push(v(a.len() - 1)?);
                    }
                }
                let sampler = self.resource(a[1], out)?;
                let call = format!("{name}.{fun}({}, {})", sampler.name, params.join(", "));
                if matches!(op, 64 | 65) {
                    format!("({call}).xxxx")
                } else {
                    call
                }
            }
            66 | 68 => {
                if r.props & 255 == 5 {
                    ty = "uint4".into();
                }
                let result = if op == 68 {
                    format!("{name}[{}]", v(1)?)
                } else if uav {
                    format!("{name}[{}]", vec("uint", 2, dims)?)
                } else if matches!(kind, 3 | 8) {
                    format!("{name}.Load({}, {})", vec("int", 2, dims)?, v(1)?)
                } else {
                    if a[5..]
                        .iter()
                        .any(|&i| !m.undef(i) && m.constant(i) != Ok(0))
                    {
                        return Err("texture load offset".into());
                    }
                    format!(
                        "{name}.Load(int{}({}, {}))",
                        dims + 1,
                        vec("int", 2, dims)?,
                        v(1)?
                    )
                };
                match (r.props >> 8) & 255 {
                    1 => format!("({result}).xxxx"),
                    4 => result,
                    _ => return Err("component count".into()),
                }
            }
            67 | 69 => {
                let (loc, start) = if op == 67 {
                    (vec("uint", 1, dims)?, 4)
                } else {
                    (v(1)?, 3)
                };
                let n = (r.props as usize >> 8) & 255;
                if !matches!(n, 1 | 4) || k(start + 4)? != (1 << n) - 1 {
                    return Err("partial typed store".into());
                }
                let ty = if r.props & 255 == 5 { "uint" } else { "float" };
                writeln!(out, "{name}[{loc}] = {};", vec(ty, start, n)?).unwrap();
                return Ok(());
            }
            72 => {
                let mut args = Vec::new();
                let ms = matches!(kind, 3 | 8);
                let mip = !uav && !ms && kind < 10 && !m.undef(a[1]);
                if mip {
                    args.push(v(1)?);
                }
                let n = match kind {
                    5 => 2,
                    9 => 3,
                    12 => 2,
                    _ => dims,
                };
                for c in 0..n {
                    args.push(format!("v{id}.{}", component(c)?));
                }
                if mip || ms {
                    args.push(format!("v{id}.w"));
                }
                self.local(id, "uint4");
                writeln!(out, "{name}.GetDimensions({});", args.join(", ")).unwrap();
                return Ok(());
            }
            78 | 79 => {
                let code = if op == 79 { 9 } else { k(1)? };
                let method = [
                    "Add",
                    "And",
                    "Or",
                    "Xor",
                    "Min",
                    "Max",
                    "Min",
                    "Max",
                    "Exchange",
                    "CompareExchange",
                ]
                .get(code as usize)
                .ok_or("atomic op")?;
                let start = if op == 79 { 1 } else { 2 };
                let wide = matches!(m.ty(id), Type::U64);
                let signed = matches!(code, 4 | 5);
                let arg = |i| -> Result<String> {
                    let s = v(i)?;
                    Ok(if signed { format!("int({s})") } else { s })
                };
                let rhs = if op == 79 {
                    format!("{}, {}", arg(4)?, arg(5)?)
                } else {
                    arg(5)?
                };
                let old = if signed {
                    format!("old{id}")
                } else {
                    format!("v{id}")
                };
                if signed {
                    writeln!(out, "int {old};").unwrap();
                }
                if kind == 11 {
                    let suffix = if wide { "64" } else { "" };
                    writeln!(
                        out,
                        "{name}.Interlocked{method}{suffix}({}, {rhs}, {old});",
                        v(start)?
                    )
                    .unwrap();
                } else {
                    if kind == 12 || signed != (r.props & 255 == 4) {
                        return Err("unsupported typed atomic".into());
                    }
                    writeln!(
                        out,
                        "Interlocked{method}({name}[{}], {rhs}, {old});",
                        vec("uint", start, dims)?
                    )
                    .unwrap();
                }
                self.local(id, m.ty(id).name()?);
                if signed {
                    writeln!(out, "v{id} = asuint({old});").unwrap();
                }
                return Ok(());
            }
            139 | 140 => {
                let mask = k(if op == 139 { 3 } else { 7 })?;
                let n = match mask {
                    1 => 1,
                    3 => 2,
                    7 => 3,
                    15 => 4,
                    _ => return Err("non-contiguous raw mask".into()),
                };
                let suffix = if n == 1 { String::new() } else { n.to_string() };
                let at = v(1)?;
                let indexed = |j| -> Result<String> {
                    Ok(format!("{name}[{at}].d[({} >> 2u) + {j}u]", v(2)?))
                };
                if op == 140 {
                    if kind == 11 {
                        writeln!(out, "{name}.Store{suffix}({at}, {});", vec("uint", 3, n)?)
                            .unwrap();
                    } else if kind == 12 {
                        for j in 0..n {
                            writeln!(out, "{} = {};", indexed(j)?, v(3 + j)?).unwrap();
                        }
                    } else {
                        return Err("raw store type".into());
                    }
                    return Ok(());
                }
                let mut read = if kind == 11 {
                    format!("{name}.Load{suffix}({at})")
                } else if kind == 12 {
                    (0..n).map(indexed).collect::<Result<Vec<_>>>()?.join(", ")
                } else {
                    return Err("raw load type".into());
                };
                for _ in n..4 {
                    read.push_str(", 0u");
                }
                let Type::Tuple(fields) = m.ty(id) else {
                    return Err("raw result".into());
                };
                if matches!(m.types[fields[0]], Type::F32) {
                    format!("asfloat(uint4({read}))")
                } else {
                    ty = "uint4".into();
                    format!("uint4({read})")
                }
            }
            _ => return Err(format!("resource op {op}")),
        };
        self.local(id, &ty);
        writeln!(out, "v{id} = {expr};").unwrap();
        Ok(())
    }
}

fn line(out: &mut String, depth: usize, s: &str) {
    for text in s.lines() {
        writeln!(out, "{:indent$}{text}", "", indent = 4 * depth).unwrap();
    }
}

impl Exit {
    fn successors(self) -> impl Iterator<Item = usize> {
        match self {
            Self::Return => [None, None],
            Self::Go(t) => [Some(t), None],
            Self::If(_, t, f) => [Some(t), Some(f)],
        }
        .into_iter()
        .flatten()
    }
}

struct Flow<'a> {
    blocks: &'a [Block],
    body: Vec<String>,
    edges: BTreeMap<(usize, usize), String>,
    returns: &'static str,
    seen: Vec<bool>,
    loops: BTreeMap<usize, usize>,
}

impl Flow<'_> {
    fn edge(&self, out: &mut String, d: usize, b: usize, t: usize) {
        if let Some(copy) = self.edges.get(&(b, t)) {
            line(out, d, copy);
        }
    }
    // Reverse postorder puts clean diamonds and single-exit loops in
    // contiguous ranges. Visit a block only once, including on failure.
    fn region(
        &mut self,
        out: &mut String,
        mut b: usize,
        end: usize,
        d: usize,
        outer: Option<(usize, usize)>,
    ) -> Option<()> {
        if d > 48 {
            return None;
        }
        while b != end {
            if b > end || self.seen[b] {
                return None;
            }
            if let Some(&exit) = self.loops.get(&b)
                && outer.map(|x| x.0) != Some(b)
            {
                if exit > end {
                    return None;
                }
                line(out, d, "[loop] while (true) {");
                self.region(out, b, exit, d + 1, Some((b, exit)))?;
                line(out, d, "}");
                b = exit;
                continue;
            }
            self.seen[b] = true;
            line(out, d, &self.body[b]);
            let transfer = |t| match outer {
                Some((h, _)) if t == h => Some("continue;"),
                Some((_, x)) if t == x => Some("break;"),
                _ => None,
            };
            match self.blocks[b].exit {
                Exit::Return => {
                    line(out, d, self.returns);
                    return Some(());
                }
                Exit::Go(t) => {
                    self.edge(out, d, b, t);
                    if let Some(s) = transfer(t) {
                        line(out, d, s);
                        return Some(());
                    }
                    b = t;
                }
                Exit::If(c, t, f) => {
                    if transfer(t).is_some() || transfer(f).is_some() {
                        let (a, z, test) = if transfer(t).is_some() {
                            (t, f, "")
                        } else {
                            (f, t, "!")
                        };
                        line(out, d, &format!("if ({test}v{c}) {{"));
                        self.edge(out, d + 1, b, a);
                        line(out, d + 1, transfer(a)?);
                        line(out, d, "}");
                        self.edge(out, d, b, z);
                        if let Some(s) = transfer(z) {
                            line(out, d, s);
                            return Some(());
                        }
                        b = z;
                        continue;
                    }
                    if t <= b || f <= b || t > end || f > end {
                        return None;
                    }
                    // The first arm in layout order ends at the other arm
                    // (empty else) or jumps over it to the common join.
                    let (lo, hi) = (t.min(f), t.max(f));
                    let join = (lo..hi)
                        .flat_map(|x| self.blocks[x].exit.successors())
                        .filter(|&x| x >= hi && transfer(x).is_none())
                        .min()
                        .unwrap_or(end);
                    if join > end {
                        return None;
                    }
                    line(out, d, &format!("if (v{c}) {{"));
                    self.edge(out, d + 1, b, t);
                    self.region(out, t, join, d + 1, outer)?;
                    line(out, d, "} else {");
                    self.edge(out, d + 1, b, f);
                    self.region(out, f, join, d + 1, outer)?;
                    line(out, d, "}");
                    b = join;
                }
            }
        }
        Some(())
    }

    // A loop's exit can precede its latch in layout order. Collapse
    // natural loops inside out by walking predecessors up to each header.
    // An earlier entry bypassing the header makes this order unsafe.
    fn forward(&self) -> Option<String> {
        let n = self.blocks.len();
        let mut pred = vec![Vec::new(); n];
        for (i, b) in self.blocks.iter().enumerate() {
            for t in b.exit.successors() {
                pred[t].push(i);
            }
        }
        let mut parent = vec![n; n];
        let mut header = vec![false; n];
        for h in (0..n).rev() {
            let mut work: Vec<_> = pred[h].iter().copied().filter(|&b| b >= h).collect();
            header[h] = !work.is_empty();
            while let Some(mut b) = work.pop() {
                while b > h && parent[b] != n {
                    b = parent[b];
                }
                if b < h {
                    return None;
                }
                if b != h {
                    parent[b] = h;
                    work.extend_from_slice(&pred[b]);
                }
            }
        }
        let mut children = vec![Vec::new(); n + 1];
        for (b, &p) in parent.iter().enumerate() {
            children[p].push(b);
        }

        // Visit each block once per iteration, after all forward predecessors.
        // Every lane taking an edge into a join therefore reaches its wave or
        // derivative operations together, regardless of the previous path.
        let mut out = String::from("    uint pc = 0u;\n");
        let mut stack: Vec<_> = children[n].iter().rev().map(|&b| (b, 1, false)).collect();
        while let Some((b, d, close)) = stack.pop() {
            if d > 48 {
                return None;
            }
            if close {
                line(&mut out, d, "}");
                continue;
            }
            let test = if header[b] { "[loop] while" } else { "if" };
            line(&mut out, d, &format!("{test} (pc == {b}u) {{"));
            self.dispatch(&mut out, d + 1, b);
            stack.push((b, d, true));
            stack.extend(children[b].iter().rev().map(|&i| (i, d + 1, false)));
        }
        line(&mut out, 1, self.returns);
        Some(out)
    }

    fn dispatch(&self, out: &mut String, d: usize, i: usize) {
        line(out, d, &self.body[i]);
        let jump = |out: &mut String, depth, t| {
            self.edge(out, depth, i, t);
            line(out, depth, &format!("pc = {t}u;"));
        };
        match self.blocks[i].exit {
            Exit::Return => line(out, d, self.returns),
            Exit::Go(t) => jump(out, d, t),
            Exit::If(c, t, f) => {
                line(out, d, &format!("if (v{c}) {{"));
                jump(out, d + 1, t);
                line(out, d, "} else {");
                jump(out, d + 1, f);
                line(out, d, "}");
            }
        }
    }

    fn render(mut self, requires_convergence: bool) -> Result<String> {
        let mut out = String::new();
        let n = self.blocks.len();
        for (b, block) in self.blocks.iter().enumerate() {
            for h in block.exit.successors().filter(|&x| x <= b) {
                let mut exits = (h..=b)
                    .flat_map(|j| self.blocks[j].exit.successors())
                    .filter(|&x| x > b || x < h);
                if let Some(exit) = exits.next()
                    && exit == b + 1
                    && exits.all(|x| x == exit)
                {
                    self.loops.insert(h, exit);
                }
            }
        }
        if self.region(&mut out, 0, n, 1, None).is_some() && self.seen.iter().all(|&b| b) {
            return Ok(out);
        }
        // A divergent dispatcher changes the active set at wave collectives
        // and implicit derivatives, and may split a group barrier.
        if requires_convergence {
            return self
                .forward()
                .ok_or_else(|| "unstructured convergent operation".into());
        }
        out.clear();
        out.push_str("    uint pc = 0u;\n    [loop] while (true) {\n        switch (pc) {\n");
        for (i, b) in self.blocks.iter().enumerate() {
            line(&mut out, 3, &format!("case {i}u: {{"));
            self.dispatch(&mut out, 4, i);
            if !matches!(b.exit, Exit::Return) {
                line(&mut out, 4, "break;");
            }
            line(&mut out, 3, "}");
        }
        line(&mut out, 3, &format!("default: {}", self.returns));
        out.push_str("        }\n    }\n");
        Ok(out)
    }
}

fn emit(h: &HostShader, lists: &HostShader, native: &NativeProgram) -> Result<AotHlslProgram> {
    let ps = h.stage == HwStage::Ps;
    let mut result = AotHlslProgram {
        profile: if ps { "ps_6_6" } else { "cs_6_6" },
        hlsl: String::from(PRELUDE),
        cbvs: String::new(),
        srvs: String::new(),
        tsrvs: String::new(),
        tuavs: String::new(),
    };
    let user = bindings(h, lists, native, &mut result)?;
    let c = Container::parse(&h.dxil).map_err(|e| e.to_string())?;
    let dxil = crate::DxilProgram::parse(part(&c, FourCC::DXIL)?).map_err(|e| e.to_string())?;
    let m = Module::read(dxil.bitcode)?;
    let mut e = Emitter {
        m: &m,
        user,
        inputs: signature(&c, true)?,
        outputs: signature(&c, false)?,
        globals: String::new(),
        locals: String::new(),
        resources: BTreeMap::new(),
        declared: BTreeSet::new(),
        rows: BTreeMap::new(),
        offsets: BTreeMap::new(),
        ptrs: BTreeMap::new(),
        needs_quad: false,
        sequence: 0,
        uniform: BTreeSet::new(),
    };
    e.global_arrays()?;
    let outputs = !e.outputs.is_empty();
    let mut flow = Flow {
        blocks: &m.blocks,
        body: vec![String::new(); m.blocks.len()],
        edges: BTreeMap::new(),
        returns: if outputs { "return result;" } else { "return;" },
        seen: vec![false; m.blocks.len()],
        loops: BTreeMap::new(),
    };
    for (b, block) in m.blocks.iter().enumerate() {
        if let Exit::If(cond, _, _) = block.exit
            && let Ok(v) = m.constant(cond)
            && e.declared.insert(format!("v{cond}"))
        {
            writeln!(e.locals, "    const bool v{cond} = {};", v != 0).unwrap();
        }
        let mut assigns = BTreeMap::<usize, String>::new();
        for (id, incoming) in &block.phi {
            let ty = m.ty(*id).name()?;
            e.local(*id, ty);
            // Snapshot every incoming value before any phi is overwritten.
            for &(v, from) in incoming {
                writeln!(
                    flow.edges.entry((from, b)).or_default(),
                    "{ty} next{id} = {};",
                    e.value(v)?
                )
                .unwrap();
                writeln!(assigns.entry(from).or_default(), "v{id} = next{id};").unwrap();
            }
        }
        for (from, copy) in assigns {
            flow.edges.entry((from, b)).or_default().push_str(&copy);
        }
        for inst in &block.body {
            e.instruction(inst, &mut flow.body[b])?;
        }
    }
    let out = &mut result.hlsl;
    out.push_str(&e.globals);
    declaration(out, &e.inputs, true)?;
    declaration(out, &e.outputs, false)?;
    if ps {
        if m.early {
            out.push_str("[earlydepthstencil]\n");
        }
        let ret = if outputs { "PSOutput" } else { "void" };
        let arg = if e.inputs.is_empty() {
            ""
        } else {
            "PSInput pin"
        };
        writeln!(out, "{ret} main({arg}) {{").unwrap();
        if outputs {
            out.push_str("    PSOutput result = (PSOutput)0;\n");
        }
    } else {
        let p = part(&c, FourCC::PSV0)?;
        let wave = word(p, 20)?;
        if wave != 0 && wave == word(p, 24)? {
            writeln!(out, "[WaveSize({wave})]").unwrap();
        }
        writeln!(
            out,
            "[numthreads({}, {}, {})]",
            word(p, 40)?,
            word(p, 44)?,
            word(p, 48)?
        )
        .unwrap();
        out.push_str("void main(uint3 dispatchId : SV_DispatchThreadID, uint3 groupId : SV_GroupID,\n          uint3 localId : SV_GroupThreadID, uint localIndex : SV_GroupIndex) {\n");
    }
    out.push_str(&e.locals);
    out.push_str(&flow.render(e.needs_quad)?);
    out.push_str("}\n");
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::super::{
        UserData,
        bitcode::{Attr, Bin, Cast, Term, pred},
        shader::Shader,
    };
    use super::*;
    use crate::native::{ComputeIo, StageIo};

    fn native() -> NativeProgram {
        NativeProgram {
            stage: HwStage::Cs,
            wave64: false,
            vgprs: 4,
            layout: Vec::new(),
            used: Vec::new(),
            io: StageIo::Cs(ComputeIo {
                rsrc2: 0,
                threads: [8, 1, 1],
            }),
            code: 0xbf81_0000u32.to_le_bytes().to_vec(),
        }
    }

    fn host() -> HostShader {
        let raw = super::super::container::build(&[]);
        let c = Container::parse(&raw).unwrap();
        let n = native();
        let p = crate::spill::build(&n).unwrap();
        super::super::translate_built(&c, &n, &p).unwrap()
    }

    fn arithmetic() -> AotHlslProgram {
        let mut h = host();
        let mut s = Shader::new(false);
        s.threads = Some([8, 1, 1]);
        let b = s.entry;
        let z = s.m.i32(0);
        let y = s.m.i32(1);
        let x = s.op(b, "threadId.i32", Attr::ReadNone, s.t.i32, 93, &[z]);
        let w = s.op(b, "threadId.i32", Attr::ReadNone, s.t.i32, 93, &[y]);
        let a = s.m.cast(b, Cast::Bitcast, x, s.t.f32);
        let f = s.m.cast(b, Cast::Bitcast, w, s.t.f32);
        // The exact select produced by Lower::legacy_mul, with both operands live.
        let zero = s.m.f32(0);
        let az = s.m.cmp(b, pred::OEQ, a, zero);
        let bz = s.m.cmp(b, pred::OEQ, f, zero);
        let either = s.m.bin(b, Bin::Or, az, bz);
        let product = s.m.bin(b, Bin::Mul, a, f);
        let legacy = s.m.select(b, either, zero, product);
        let bits = s.m.cast(b, Cast::Bitcast, legacy, s.t.i32);
        let u = s.root_uav_handle(1);
        let undef = s.m.undef(s.t.i32);
        let mask = s.m.i8(15);
        let align = s.m.i32(4);
        let neg = s.m.i32(0x80000000);
        let nan = s.m.i32(0xffc12345);
        s.op(
            b,
            "rawBufferStore.i32",
            Attr::NoUnwind,
            s.t.void,
            140,
            &[u, z, undef, bits, neg, nan, x, mask, align],
        );
        s.m.terminate(b, Term::Ret);
        h.root_uavs.push(1);
        h.dxil = s.finish();
        emit(&h, &h, &native()).unwrap()
    }

    #[test]
    fn mul_legacy_preserves_zero_test_and_float_payloads() {
        let src = arithmetic().hlsl;
        assert!(
            src.contains(" * ")
                && src.contains(" || ")
                && src.contains(" ? asfloat(0x00000000u) : ")
        );
        assert!(src.contains("asuint("));
        assert_eq!(
            scalar(&Type::F32, 0xffc12345).unwrap(),
            "asfloat(0xffc12345u)"
        );
        assert_eq!(
            scalar(&Type::F32, 0x80000000).unwrap(),
            "asfloat(0x80000000u)"
        );
        assert_eq!(compare(10, &Type::F32, "x", "y").unwrap(), "!(x <= y)");
        assert_eq!(
            binary(9, &Type::U32, "x", "y").unwrap(),
            "uint(int(x) >> y)"
        );
    }

    fn flow(exits: &[Exit], convergent: bool) -> Result<String> {
        let blocks = exits
            .iter()
            .map(|&exit| Block {
                exit,
                ..Default::default()
            })
            .collect::<Vec<_>>();
        let mut edges = BTreeMap::new();
        edges.insert((1, 3), "uint next9 = v7;\nv9 = next9;\n".into());
        Flow {
            blocks: &blocks,
            body: (0..blocks.len()).map(|i| format!("visit{i}();")).collect(),
            edges,
            returns: "return;",
            seen: vec![false; blocks.len()],
            loops: BTreeMap::new(),
        }
        .render(convergent)
    }

    #[test]
    fn diamonds_loops_and_irreducible_edges() {
        use Exit::*;
        let diamond = flow(&[If(6, 1, 2), Go(3), Go(3), Return], true).unwrap();
        assert!(
            diamond.contains("if (v6)")
                && diamond.contains("} else {")
                && diamond.contains("next9 = v7")
        );
        assert_eq!(diamond.matches("visit3").count(), 1);
        let natural = flow(&[Go(1), If(2, 1, 2), Return], true).unwrap();
        assert!(
            natural.contains("while (true)")
                && natural.contains("continue;")
                && natural.contains("break;")
        );
        let late_latch = flow(&[Go(1), If(2, 3, 2), Return, Go(1)], true).unwrap();
        assert!(late_latch.contains("while (pc == 1u)"));
        assert!(!late_latch.contains("switch"));
        assert!(late_latch.find("visit3").unwrap() < late_latch.find("visit2").unwrap());
        let graph = [If(5, 1, 2), Go(2), If(6, 1, 3), Return];
        let fallback = flow(&graph, false).unwrap();
        assert!(fallback.contains("switch (pc)"));
        assert_eq!(fallback.matches("case ").count(), 4);
        assert!(flow(&graph, true).is_err());
    }

    #[test]
    fn sidecars_share_one_word_and_charge_unbundled_tables() {
        let n = native();
        let lists = host();
        let mut h = lists.clone();
        h.user_data.push(UserData {
            index: 5,
            root: RootType::Other(super::super::USER_PROMOTED_SRV_SHIFTS),
            slot: 0,
            dword: 0,
        });
        h.promoted_cbvs.push((128, 2, 7));
        h.promoted_srvs.push((128, 3, 11, 4096));
        h.promoted_table_srvs
            .extend([(0, 3, 4, 11), (1, 3, 8, 130)]);
        h.promoted_table_uavs.push((0, 2, 5, 7));
        let p = emit(&h, &lists, &n).unwrap();
        assert_eq!(p.cbvs, "128 2 7\n");
        assert_eq!(p.srvs, "shift 5\n128 3 11 4096\n");
        assert_eq!(p.tsrvs, "shift 5\n0 3 4 raw\n1 3 8 tex2du\n");
        assert_eq!(p.tuavs, "0 2 5 tex2darray\n");
        h.promoted_table_srvs[0].0 = 15;
        assert!(emit(&h, &lists, &n).is_err());
        h.promoted_table_srvs = (0..60).map(|i| (i, 1, i.into(), 2)).collect();
        h.promoted_bundle = 60;
        assert!(emit(&h, &lists, &n).is_err());
        assert!(shape(11, true).is_err());
    }

    #[test]
    fn packed_unused_rows_and_stage_fallback() {
        let mut n = native();
        let cs = translate_aot_hlsl(&n).unwrap();
        assert_eq!(cs.profile, "cs_6_6");
        n.stage = HwStage::Gs;
        assert_eq!(translate_aot_hlsl(&n).unwrap_err(), UNSUPPORTED);
        let mut rows = Vec::new();
        for index in 0..4 {
            rows.push(SigElement {
                name: "TEXCOORD".into(),
                index,
                kind: 0,
                comp: 9,
                interp: 2,
                row: Some(index / 2),
                col: 2 * (index as u8 % 2),
                cols: 2,
                usage: if index == 3 { 3 } else { 0 },
                half: false,
            });
        }
        let mut text = String::new();
        declaration(&mut text, &rows, true).unwrap();
        assert!(text.contains("TEXCOORD0") && text.contains("TEXCOORD3"));
        rows[2].row = Some(2);
        assert!(declaration(&mut text, &rows, true).is_err());
    }

    #[test]
    fn shift_remaps_away_from_a_graphics_zero_and_existing_data() {
        let mut n = native();
        n.stage = HwStage::Ps;
        n.layout.push(crate::RootParam {
            root: RootType::Table,
            table_offset_dwords: 0,
            sgprs: 2,
            base_register: 0,
            user_data: 0,
            slot: 0,
        });
        let mut lists = host();
        lists.stage = HwStage::Ps;
        lists.user_data.push(UserData {
            index: 0,
            slot: 0,
            root: RootType::Table,
            dword: 0,
        });
        let mut h = lists.clone();
        h.user_data.push(UserData {
            index: 2,
            slot: 0,
            root: RootType::Other(super::super::USER_PROMOTED_SRV_SHIFTS),
            dword: 0,
        });
        h.promoted_srvs.push((128, 0, 4, 32));
        for nvidia in [false, true] {
            if nvidia {
                lists.user_data.push(UserData {
                    index: 2,
                    slot: 0,
                    root: RootType::Other(super::super::USER_ZERO),
                    dword: 0,
                });
            }
            let mut out = arithmetic();
            let u = bindings(&h, &lists, &n, &mut out).unwrap();
            assert_eq!(u.words[&2], 1);
            assert_eq!(u.zero, Some(3));
            assert_eq!(out.srvs, "shift 1\n128 0 4 32\n");
        }
    }

    fn pixel() -> (AotHlslProgram, Vec<u8>) {
        let mut h = host();
        h.stage = HwStage::Ps;
        let mut s = Shader::new(true);
        let b = s.entry;
        for i in 0..3 {
            s.inputs.push(SigElement {
                name: "TEXCOORD".into(),
                index: i,
                kind: 0,
                row: Some(i),
                col: 0,
                cols: 4,
                comp: 9,
                interp: 2,
                usage: if i == 1 { 0 } else { 1 },
                half: false,
            });
        }
        s.outputs.push(SigElement {
            name: "SV_Target".into(),
            index: 0,
            kind: 16,
            row: Some(0),
            col: 0,
            cols: 2,
            comp: 9,
            interp: 0,
            usage: 3,
            half: false,
        });
        let z = s.m.i32(0);
        let two = s.m.i32(2);
        let col = s.m.i8(0);
        let other = s.m.i8(1);
        let undef = s.m.undef(s.t.i32);
        let a = s.op(
            b,
            "loadInput.f32",
            Attr::ReadNone,
            s.t.f32,
            4,
            &[z, z, col, undef],
        );
        let x = s.op(
            b,
            "loadInput.f32",
            Attr::ReadNone,
            s.t.f32,
            4,
            &[two, z, col, undef],
        );
        let dx = s.op(b, "unary.f32", Attr::ReadNone, s.t.f32, 85, &[a]);
        let q = s.op(b, "quadOp.f32", Attr::NoUnwind, s.t.f32, 123, &[x, col]);
        s.op(
            b,
            "storeOutput.f32",
            Attr::NoUnwind,
            s.t.void,
            5,
            &[z, z, col, dx],
        );
        s.op(
            b,
            "storeOutput.f32",
            Attr::NoUnwind,
            s.t.void,
            5,
            &[z, z, other, q],
        );
        s.m.terminate(b, Term::Ret);
        h.dxil = s.finish();
        (emit(&h, &h, &native()).unwrap(), h.dxil)
    }

    #[test]
    fn both_heap_sizes_compile_strictly() {
        let p = arithmetic();
        assert!(p.hlsl.contains("#define HEAP_SLOTS 1000000u"));
        assert!(p.hlsl.contains("HEAP_VIEW_SLOT = TITLE_LIMIT + 1u"));
        let (ps, reference) = pixel();
        assert!(ps.hlsl.contains("ddx_fine(") && ps.hlsl.contains("QuadReadAcrossX("));
        assert!(ps.hlsl.contains("TEXCOORD1"));
        let dxc = std::env::var_os("DXC")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| {
                std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
                    .join("../../target/pinned-dxc/bin/x64/dxc.exe")
            });
        if !dxc.is_file() {
            return;
        }
        let src = std::env::temp_dir().join(format!("vx-aot-{}.hlsl", std::process::id()));
        let obj = src.with_extension("dxil");
        use Exit::*;
        let cfg = flow(&[If(5, 1, 2), Go(2), If(6, 1, 3), Return], false).unwrap();
        let fallback = format!(
            "{PRELUDE}
RWByteAddressBuffer sink : register(u0);
[numthreads(1,1,1)]
void main(uint3 tid : SV_DispatchThreadID) {{
    bool v5 = tid.x != 0u, v6 = false;
    uint steps = 0u;
{cfg}
}}"
        )
        .replace("visit0();", "steps = tid.y;")
        .replace("visit1();", "steps += 1u;")
        .replace("visit2();", "v6 = steps < 4u;")
        .replace("visit3();", "sink.Store(4u * tid.x, steps);");
        for (profile, source) in [
            (p.profile, p.hlsl),
            (ps.profile, ps.hlsl),
            ("cs_6_6", fallback),
        ] {
            std::fs::write(&src, source).unwrap();
            for wide in [false, true] {
                let mut cmd = std::process::Command::new(&dxc);
                cmd.args([
                    "-T", profile, "-E", "main", "-HV", "2021", "-O3", "-Gis", "-WX",
                ]);
                if wide {
                    cmd.arg("-DHEAP_SLOTS=2097152");
                }
                let run = cmd.arg("-Fo").arg(&obj).arg(&src).output().unwrap();
                assert!(
                    run.status.success() && run.stderr.is_empty(),
                    "{}",
                    String::from_utf8_lossy(&run.stderr)
                );
                if profile == "ps_6_6" {
                    let compiled = std::fs::read(&obj).unwrap();
                    for input in [true, false] {
                        let original =
                            signature(&Container::parse(&reference).unwrap(), input).unwrap();
                        let actual =
                            signature(&Container::parse(&compiled).unwrap(), input).unwrap();
                        assert_eq!(original, actual);
                    }
                }
            }
        }
        std::fs::remove_file(obj).unwrap();
        std::fs::remove_file(src).unwrap();
    }
}
