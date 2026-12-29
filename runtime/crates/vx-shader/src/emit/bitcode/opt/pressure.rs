//! Register-pressure control, CFG liveness analysis, draw-invariant descriptor
//! placement, value sinking/rematerialization, and pixel interpolator relief.
//!
//! Ported from `skuza-oss/vodka` (`v0.7.3+`, GPL-3.0-or-later) and adapted for
//! VictoryX's 4-field `Op::Bin` IR and AMD uniform/non-uniform heap-index
//! safety invariants (`heap_index_kinds`).

use std::collections::{BTreeMap, HashMap, HashSet};

use super::super::{Bin, Cast, Const, FxHashMap, Inst, Module, Op, Term, Ty, TypeDef, V, for_each_operand};
use super::{
    Effect, NON_UNIFORM_INDEX, Tree, gfx_reg_opt, map_operands, resolve,
};
use crate::emit::shader::{
    PROMOTED_SRV_BASE, ROOT_CBV_SPACE, SLOT_SHIFTS, SLOT_STRIDES, SLOT_STRIDES_COUNT, SLOT_TABLES,
    USER_DATA_SPACE,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum CseScope {
    AllCrossBlock,
    NoFixedCrossBlock,
    LocalPressureOps,
    AllBlockLocal,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum LicmMode {
    Full,
    CappedHeader12,
    None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum DescMode {
    Full,
    LoopOnly,
    CappedLoop4_2,
    None,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum SinkRematMode {
    None,
    CrossBlockAndRemat,
    CrossBlockRematAndIntraBlock,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct OptConfig {
    pub(super) cse: CseScope,
    pub(super) dom_loads: bool,
    pub(super) licm: LicmMode,
    pub(super) descriptors: DescMode,
    pub(super) sink_remat: SinkRematMode,
    pub(super) wide_shifted_loads: bool,
}

/// Structural value-numbering key used by draw-invariant descriptor placement
/// and cross-block raw-SRV load deduplication.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(super) enum Key {
    BufferRead(usize, u32, Vec<V>),
    Bin(u8, u8, V, V),
    Cast(u8, Ty, V),
    Cmp(u8, V, V),
    Select(V, V, V),
    Extract(V, u32),
    Call(u32, Vec<V>),
    Gep(Ty, V, Vec<V>),
    Load(V),
}

/// Ranges into the shared lists of cross-block values in [`Module::compute_liveness_info`].
struct BlockFacts {
    /// The block's phi definitions occupy the prefix ending at `joins_end`.
    writes: std::ops::Range<usize>,
    joins_end: usize,
    /// Values read before their first definition in this block.
    reads: std::ops::Range<usize>,
}

struct DescriptorValue {
    inst: u32,
    common: usize,
    move_to: Option<usize>,
    across_blocks: bool,
}

impl Module {
    /// Computes natural loop depth for every block in `self.blocks`.
    pub(super) fn loop_depths(&self, tree: &Tree) -> Vec<u32> {
        let nb = self.blocks.len();
        let mut depth = vec![0u32; nb];
        let mut headers: FxHashMap<usize, Vec<usize>> = FxHashMap::default();
        for &h in &tree.order {
            for &p in &tree.preds[h] {
                if Self::dominates(&tree.idom, h, p) {
                    headers.entry(h).or_default().push(p);
                }
            }
        }
        let mut in_loop = vec![false; nb];
        let mut work = Vec::new();
        for (h, tails) in headers {
            in_loop.fill(false);
            in_loop[h] = true;
            work.clear();
            for t in tails {
                if !in_loop[t] {
                    in_loop[t] = true;
                    work.push(t);
                }
            }
            while let Some(b) = work.pop() {
                for &p in &tree.preds[b] {
                    if p < nb && !in_loop[p] {
                        in_loop[p] = true;
                        work.push(p);
                    }
                }
            }
            for b in 0..nb {
                if in_loop[b] {
                    depth[b] += 1;
                }
            }
        }
        depth
    }

    /// Whether pixel register-pressure relief (`VICTORYX_GFX_REG_OPT`) applies.
    pub(super) fn gfx_reg(&self) -> bool {
        self.pixel_stage && gfx_reg_opt()
    }

    /// A handle of a bound resource (`createHandleFromBinding` or its annotation).
    /// Names a root-signature register and occupies no thread VGPR.
    fn is_bound_handle(&self, id: u32) -> bool {
        let Op::Call(f, args) = &self.insts[id as usize].op else {
            return false;
        };
        match self.funcs[*f as usize].name.as_str() {
            "dx.op.createHandleFromBinding" => true,
            "dx.op.annotateHandle" => args
                .get(1)
                .is_some_and(|&h| self.call_args(h, "dx.op.createHandleFromBinding").is_some()),
            _ => false,
        }
    }

    /// First register, space, and resource class of an annotated bound singleton
    /// handle (`lower == upper == index`, `nonuniform == false`).
    pub(super) fn singleton_binding(&self, handle: V) -> Option<(u64, u64, u64)> {
        let [_, bound, _] = self.call_args(handle, "dx.op.annotateHandle")? else {
            return None;
        };
        let [_, V::Const(bind), index, nonuniform] =
            self.call_args(*bound, "dx.op.createHandleFromBinding")?
        else {
            return None;
        };
        let Const::Aggregate(fields) = &self.consts[*bind as usize].1 else {
            return None;
        };
        let reg = |i: usize| self.int_k(V::Const(*fields.get(i)?)).map(|(_, k)| k);
        if fields.len() != 4
            || self.int_k(*nonuniform) != Some((1, 0))
            || reg(0)? != reg(1)?
            || self.int_k(*index)?.1 != reg(0)?
        {
            return None;
        }
        Some((reg(0)?, reg(2)?, reg(3)?))
    }

    /// For a raw-buffer SRV `dx.op.rawBufferLoad.*` (`ResourceProperties` kind 11,
    /// no UAV/coherent/ROV flags), returns `(func, args, source_handle)`.
    pub(super) fn raw_srv_load(&self, i: u32) -> Option<(u32, &[V], V)> {
        let Op::Call(f, args) = &self.insts[i as usize].op else {
            return None;
        };
        if !self.funcs[*f as usize]
            .name
            .starts_with("dx.op.rawBufferLoad.")
        {
            return None;
        }
        let V::Inst(handle) = *args.get(1)? else {
            return None;
        };
        let Op::Call(annotate, a) = &self.insts[handle as usize].op else {
            return None;
        };
        if self.funcs[*annotate as usize].name != "dx.op.annotateHandle" {
            return None;
        }
        let V::Const(props) = *a.get(2)? else {
            return None;
        };
        let Const::Aggregate(words) = &self.consts[props as usize].1 else {
            return None;
        };
        let src = *a.get(1)?;
        (self.int_k(V::Const(*words.first()?)) == Some((32, 11)))
            .then_some((*f, args.as_slice(), src))
    }

    /// Host-populated read-only root SRV tables (`SLOT_TABLES`, `SLOT_SHIFTS`,
    /// `SLOT_STRIDES`) in `ROOT_CBV_SPACE` are never written or aliased by shaders.
    pub(super) fn is_host_table_read(&self, i: u32) -> bool {
        let Some((_, _, V::Inst(create))) = self.raw_srv_load(i) else {
            return false;
        };
        let Op::Call(f, args) = &self.insts[create as usize].op else {
            return false;
        };
        if self.funcs[*f as usize].name != "dx.op.createHandleFromBinding" {
            return false;
        }
        let Some(V::Const(bind)) = args.get(1) else {
            return false;
        };
        let Const::Aggregate(fields) = &self.consts[*bind as usize].1 else {
            return false;
        };
        let [lower, upper, space, kind] = fields.as_slice() else {
            return false;
        };
        let Some((32, slot)) = self.int_k(V::Const(*lower)) else {
            return false;
        };
        let Ok(slot_u8) = u8::try_from(slot) else {
            return false;
        };
        self.int_k(V::Const(*upper)) == Some((32, slot))
            && self.int_k(V::Const(*space)) == Some((32, u64::from(ROOT_CBV_SPACE)))
            && self.int_k(V::Const(*kind)) == Some((8, 0))
            && matches!(slot_u8, SLOT_TABLES | SLOT_SHIFTS | SLOT_STRIDES)
    }

    pub(super) fn is_promoted_root_srv_load(&self, i: u32) -> bool {
        let Some((_, _, V::Inst(create))) = self.raw_srv_load(i) else {
            return false;
        };
        let Op::Call(f, args) = &self.insts[create as usize].op else {
            return false;
        };
        if self.funcs[*f as usize].name != "dx.op.createHandleFromBinding" {
            return false;
        }
        let Some(V::Const(bind)) = args.get(1) else {
            return false;
        };
        let Const::Aggregate(fields) = &self.consts[*bind as usize].1 else {
            return false;
        };
        let [lower, upper, space, kind] = fields.as_slice() else {
            return false;
        };
        let Some((32, slot)) = self.int_k(V::Const(*lower)) else {
            return false;
        };
        let Ok(slot_u8) = u8::try_from(slot) else {
            return false;
        };
        self.int_k(V::Const(*upper)) == Some((32, slot))
            && self.int_k(V::Const(*space)) == Some((32, u64::from(ROOT_CBV_SPACE)))
            && self.int_k(V::Const(*kind)) == Some((8, 0))
            && (PROMOTED_SRV_BASE..crate::emit::sites::SLOT_RTAS).contains(&slot_u8)
    }

    /// Block-level memory regions for cross-block raw SRV reuse: a block inherits
    /// its predecessors' exit region only when every predecessor agrees, and any
    /// `Effect::Writes` instruction starts a fresh region.
    pub(super) fn memory_regions(&self, tree: &Tree, effects: &[Effect]) -> Vec<usize> {
        let n = self.blocks.len();
        let mut entry: Vec<_> = (0..n).collect();
        let mut exit = vec![None; n];
        for &b in &tree.order {
            if let Some((&p, rest)) = tree.preds[b].split_first()
                && let Some(region) = exit[p]
                && rest.iter().all(|&p| exit[p] == Some(region))
            {
                entry[b] = region;
            }
            exit[b] = Some(
                self.blocks[b]
                    .body
                    .iter()
                    .rev()
                    .find(|&&i| self.class(effects, i) == Effect::Writes)
                    .map_or(entry[b], |&i| n + i as usize),
            );
        }
        entry
    }

    pub(super) fn raw_srv_key(&self, i: u32, region: usize) -> Option<Key> {
        let (f, args, _) = self.raw_srv_load(i)?;
        Some(Key::BufferRead(region, f, args.to_vec()))
    }

    fn userdata_row(&self, v: V) -> bool {
        matches!(self.call_args(v, "dx.op.cbufferLoadLegacy.i32"), Some([_, h, row])
            if self.singleton_binding(*h) == Some((0, u64::from(USER_DATA_SPACE), 2))
                && self.int_k(*row).is_some())
    }

    /// A literal slot of a table whose start the host supplied in `b0`.
    fn fixed_table_offset(&self, mut at: V) -> bool {
        if let Some((input, limit)) = self.op_of(at).and_then(|op| self.umin_limit(op))
            && self.unsigned_max(input, 32, 6) <= limit
        {
            at = input;
        }
        if let Some(&Op::Bin(Bin::Add, a, b, _)) = self.op_of(at) {
            at = if let Some((32, k)) = self.int_k(a)
                && k % 4 == 0
                && k < 0x10_0000
            {
                b
            } else if let Some((32, k)) = self.int_k(b)
                && k % 4 == 0
                && k < 0x10_0000
            {
                a
            } else {
                return false;
            };
        }
        let Some(&Op::Bin(Bin::Shl, index, two, _)) = self.op_of(at) else {
            return false;
        };
        let Some(&Op::Bin(Bin::LShr, mut byte, five, _)) = self.op_of(index) else {
            return false;
        };
        if self.int_k(two) != Some((32, 2)) || self.int_k(five) != Some((32, 5)) {
            return false;
        }
        if let Some(&Op::Bin(Bin::Add, a, b, _)) = self.op_of(byte) {
            byte = if self.int_k(a).is_some() {
                b
            } else if self.int_k(b).is_some() {
                a
            } else {
                return false;
            };
        }
        matches!(self.op_of(byte), Some(&Op::Extract(row, _)) if self.userdata_row(row))
    }

    pub(super) fn key_of(&self, inst: &Inst) -> Option<Key> {
        Some(match &inst.op {
            Op::Bin(op, a, b, fmf) => {
                let commutes = matches!(op, Bin::Add | Bin::Mul | Bin::And | Bin::Or | Bin::Xor)
                    && self.int_bits(inst.ty).is_some();
                let (a, b) = if commutes && b < a {
                    (*b, *a)
                } else {
                    (*a, *b)
                };
                Key::Bin(*op as u8, *fmf, a, b)
            }
            Op::Cast(op, v) => Key::Cast(*op as u8, inst.ty, *v),
            Op::Cmp(p, a, b) => Key::Cmp(*p, *a, *b),
            Op::Select(c, t, f) => Key::Select(*c, *t, *f),
            Op::Extract(a, n) => Key::Extract(*a, *n),
            Op::Call(f, args) => {
                let mut key_args = args.clone();
                let name = self.funcs[*f as usize].name.as_str();
                let opcode = key_args.first().and_then(|&v| self.int_value(v));
                let commutes = matches!(
                    (name, key_args.len(), opcode),
                    ("dx.op.binary.i32", 3, Some(37..=40))
                        | ("dx.op.tertiary.i32", 4, Some(48 | 49))
                );
                if commutes && key_args[2] < key_args[1] {
                    key_args.swap(1, 2);
                }
                Key::Call(*f, key_args)
            }
            Op::Gep(ty, p, idx) => Key::Gep(*ty, *p, idx.clone()),
            Op::Load(p) => Key::Load(*p),
            _ => return None,
        })
    }

    fn is_counted_scalar(&self, id: u32) -> bool {
        let ty = self.insts[id as usize].ty;
        match &self.types[ty.0 as usize] {
            TypeDef::Void => false,
            TypeDef::Struct(Some(name), _) if name == "dx.types.Handle" => {
                !(gfx_reg_opt() && self.is_bound_handle(id))
            }
            TypeDef::Struct(..) => false,
            _ => true,
        }
    }

    fn is_counted_scalar_with(&self, id: u32, discount_uniform: Option<&[bool]>) -> bool {
        if discount_uniform.is_some_and(|u| u.get(id as usize).copied().unwrap_or(false)) {
            return false;
        }
        self.is_counted_scalar(id)
    }

    /// Wave-uniform integer scalars that reside in SGPRs on AMD (or in low-VGPR
    /// console programs with `native_vgprs < 64`), never occupying thread VGPRs.
    fn wave_uniform_int_scalars(&self) -> Option<Vec<bool>> {
        if self.blocks.is_empty()
            || !(crate::emit::host_is_amd() || self.native_vgprs.is_some_and(|v| v < 64))
        {
            return None;
        }
        let u = self.wave_uniformity();
        let flags: Vec<bool> = (0..self.insts.len())
            .map(|id| {
                let b = u.block_of[id];
                b != usize::MAX
                    && u.uni[id]
                    && self.int_bits(self.insts[id].ty).is_some()
                    && !u.loops_of[b].iter().any(|&l| u.apart[l as usize])
            })
            .collect();
        Some(flags)
    }

    fn is_sinkable_pure(&self, effects: &[Effect], id: u32) -> bool {
        if self.class(effects, id) != Effect::Pure {
            return false;
        }
        match &self.insts[id as usize].op {
            Op::Phi(..) | Op::Load(..) | Op::Store(..) | Op::AtomicRmw(..) | Op::CmpXchg(..) => {
                false
            }
            Op::Extract(V::Inst(src), _) => {
                self.is_host_table_read(*src)
                    || matches!(
                        &self.insts[*src as usize].op,
                        Op::Call(f, _) if self.funcs[*f as usize].name.starts_with("dx.op.cbufferLoadLegacy.")
                    )
            }
            Op::Call(f, args) => {
                let name = self.funcs[*f as usize].name.as_str();
                if name.starts_with("dx.op.loadInput.") {
                    return false;
                }
                if name.starts_with("dx.op.unary.")
                    && args
                        .first()
                        .and_then(|&v| self.int_value(v))
                        .is_some_and(|code| matches!(code, 83..=86))
                {
                    return false;
                }
                true
            }
            _ => true,
        }
    }

    fn is_remat_zero_or_one_cycle(&self, effects: &[Effect], id: u32) -> bool {
        if !self.is_sinkable_pure(effects, id) {
            return false;
        }
        let inst = &self.insts[id as usize];
        match &inst.op {
            Op::Gep(..) => true,
            Op::Cast(
                Cast::Bitcast
                | Cast::Trunc
                | Cast::ZExt
                | Cast::SExt
                | Cast::FpToUi
                | Cast::FpToSi
                | Cast::UiToFp
                | Cast::SiToFp,
                _,
            ) => self.int_bits(inst.ty) != Some(1),
            Op::Bin(Bin::Sub, a, _, _)
                if matches!(self.types[inst.ty.0 as usize], TypeDef::Float)
                    && self.float_k(*a) == Some(0.0) =>
            {
                true
            }
            Op::Bin(
                Bin::Add | Bin::Sub | Bin::Or | Bin::And | Bin::Xor | Bin::Shl | Bin::LShr | Bin::AShr,
                a,
                b,
                _,
            ) if self.int_bits(inst.ty).is_some_and(|bits| bits > 1) => {
                self.int_k(*a).is_some() || self.int_k(*b).is_some()
            }
            Op::Call(f, args) => {
                let name = self.funcs[*f as usize].name.as_str();
                name == "dx.op.binary.i32"
                    && args.len() == 3
                    && args
                        .first()
                        .and_then(|&v| self.int_value(v))
                        .is_some_and(|op| matches!(op, 37..=40))
                    && (self.int_k(args[1]).is_some() || self.int_k(args[2]).is_some())
            }
            _ => false,
        }
    }

    fn is_remat_cheap(&self, effects: &[Effect], id: u32) -> bool {
        if self.is_remat_zero_or_one_cycle(effects, id) {
            return true;
        }
        if !self.is_sinkable_pure(effects, id) {
            return false;
        }
        let inst = &self.insts[id as usize];
        match &inst.op {
            Op::Bin(Bin::Add | Bin::Sub | Bin::Mul, ..)
                if matches!(self.types[inst.ty.0 as usize], TypeDef::Float) =>
            {
                true
            }
            Op::Bin(
                Bin::Add | Bin::Sub | Bin::Or | Bin::And | Bin::Xor | Bin::Shl | Bin::LShr | Bin::AShr,
                ..,
            ) if self.int_bits(inst.ty).is_some_and(|bits| bits > 1) => true,
            Op::Select(..) if self.int_bits(inst.ty) != Some(1) => true,
            _ => false,
        }
    }

    pub(super) fn is_host_table_or_extract(&self, i: u32) -> bool {
        match &self.insts[i as usize].op {
            Op::Call(..) => self.is_host_table_read(i),
            Op::Extract(V::Inst(src), _) => self.is_host_table_read(*src),
            _ => false,
        }
    }

    fn is_const_cbuf_load(&self, i: u32) -> bool {
        let Op::Call(f, args) = &self.insts[i as usize].op else {
            return false;
        };
        self.funcs[*f as usize]
            .name
            .starts_with("dx.op.cbufferLoadLegacy.")
            && args.get(2).is_some_and(|&idx| self.int_k(idx).is_some())
    }

    pub(super) fn is_pressure_local_op(&self, i: u32) -> bool {
        match &self.insts[i as usize].op {
            Op::Call(f, args) => {
                let name = self.funcs[*f as usize].name.as_str();
                if name == "dx.op.createHandleFromHeap" {
                    return true;
                }
                if name == "dx.op.annotateHandle" {
                    return args
                        .get(1)
                        .is_some_and(|&h| self.call_args(h, "dx.op.createHandleFromHeap").is_some());
                }
                self.is_host_table_read(i)
                    || self.is_const_cbuf_load(i)
                    || self.is_promoted_root_srv_load(i)
            }
            Op::Extract(V::Inst(src), _) => {
                self.is_host_table_read(*src)
                    || self.is_const_cbuf_load(*src)
                    || self.is_promoted_root_srv_load(*src)
            }
            Op::Bin(
                Bin::Add | Bin::Sub | Bin::Or | Bin::And | Bin::Xor | Bin::Shl | Bin::LShr | Bin::AShr,
                a,
                b,
                _,
            ) => self.int_k(*a).is_some() || self.int_k(*b).is_some(),
            _ => false,
        }
    }

    /// Computes exact cross-block `live_in`, `live_out`, per-block `peak_in_blk`,
    /// and overall peak live scalar/handle count.
    #[cfg(test)]
    fn compute_liveness_info(
        &self,
        tree: &Tree,
    ) -> (Vec<u32>, usize, Vec<u64>, Vec<u64>, Vec<usize>, usize) {
        self.compute_liveness_info_for(tree, None)
    }

    fn compute_liveness_info_for(
        &self,
        tree: &Tree,
        discount_uniform: Option<&[bool]>,
    ) -> (Vec<u32>, usize, Vec<u64>, Vec<u64>, Vec<usize>, usize) {
        let nb = self.blocks.len();
        let ni = self.insts.len();
        let mut def_blk = vec![usize::MAX; ni];
        for &b in &tree.order {
            for &id in self.blocks[b].phis.iter().chain(&self.blocks[b].body) {
                if self.is_counted_scalar_with(id, discount_uniform) {
                    def_blk[id as usize] = b;
                }
            }
        }
        let mut cross_idx = vec![u32::MAX; ni];
        let mut n_cross = 0u32;
        let mut mark_cross = |id: u32| {
            if def_blk[id as usize] != usize::MAX && cross_idx[id as usize] == u32::MAX {
                cross_idx[id as usize] = n_cross;
                n_cross += 1;
            }
        };
        for &b in &tree.order {
            for &p in &self.blocks[b].phis {
                mark_cross(p);
                if let Op::Phi(incoming) = &self.insts[p as usize].op {
                    for &(v, _) in incoming {
                        if let V::Inst(u) = v {
                            mark_cross(u);
                        }
                    }
                }
            }
            for &id in &self.blocks[b].body {
                for_each_operand(&self.insts[id as usize].op, |v| {
                    if let V::Inst(u) = v
                        && def_blk[u as usize] != b
                    {
                        mark_cross(u);
                    }
                });
            }
            if let Some(Term::CondBr(V::Inst(u), _, _)) = self.blocks[b].term
                && def_blk[u as usize] != b
            {
                mark_cross(u);
            }
        }

        // What each block (by place in `tree.order`) does with the cross-block values: the
        // joins it starts with, what it reads before writing it, and what it writes. Kept as
        // lists: as bit sets like the live ones they are nearly all zero, and in a program of
        // 10,000 blocks and 50,000 such values each set is 60 MB to fill and walk.
        let words = (n_cross as usize).div_ceil(64);
        let mut live_in = vec![0u64; nb * words];
        let mut live_out = vec![0u64; nb * words];
        if words > 0 {
            let mut facts = Vec::with_capacity(tree.order.len());
            let mut writes = Vec::with_capacity(n_cross as usize);
            let mut reads = Vec::new();
            // Only the first encounter in a block can add a read to its use set.
            let mut seen = vec![0u32; n_cross as usize];
            for (at, &b) in tree.order.iter().enumerate() {
                let stamp = at as u32 + 1;
                let write_start = writes.len();
                for &p in &self.blocks[b].phis {
                    let ci = cross_idx[p as usize];
                    if ci != u32::MAX {
                        seen[ci as usize] = stamp;
                        writes.push(ci);
                    }
                    if let Op::Phi(incoming) = &self.insts[p as usize].op {
                        for &(v, from) in incoming {
                            if let V::Inst(u) = v {
                                let uci = cross_idx[u as usize];
                                // Seed the fixed edge uses once, only for edges visited
                                // by the backward sweeps. A phi can name a dead predecessor.
                                if uci != u32::MAX
                                    && from < nb
                                    && tree.number[from] != usize::MAX
                                    && self.successors(from).contains(&b)
                                {
                                    live_out[from * words + uci as usize / 64] |= 1 << (uci & 63);
                                }
                            }
                        }
                    }
                }
                let joins_end = writes.len();
                let read_start = reads.len();
                let mut read = |v: V, seen: &mut [u32]| {
                    if let V::Inst(u) = v {
                        let uci = cross_idx[u as usize];
                        if uci != u32::MAX && seen[uci as usize] != stamp {
                            seen[uci as usize] = stamp;
                            reads.push(uci);
                        }
                    }
                };
                for &id in &self.blocks[b].body {
                    for_each_operand(&self.insts[id as usize].op, |v| read(v, &mut seen));
                    let ci = cross_idx[id as usize];
                    if ci != u32::MAX {
                        seen[ci as usize] = stamp;
                        writes.push(ci);
                    }
                }
                if let Some(Term::CondBr(c, _, _)) = self.blocks[b].term {
                    read(c, &mut seen);
                }
                facts.push(BlockFacts {
                    writes: write_start..writes.len(),
                    joins_end,
                    reads: read_start..reads.len(),
                });
            }

            // Visit in the original reverse order for up to 16 sweeps. Skipping a block
            // whose successors haven't changed preserves even a truncated last sweep.
            // Keep each block's own joins out of live_in until propagation finishes.
            let mut entering = vec![0u64; words];
            let mut clock = 0u32;
            let mut visited = vec![0u32; nb];
            let mut grown = vec![0u32; nb];
            for _ in 0..16 {
                let before = clock;
                for (&b, fact) in tree.order.iter().zip(&facts).rev() {
                    let succs = super::successors(self.blocks[b].term);
                    if visited[b] != 0 && succs.iter().all(|&s| grown[s] < visited[b]) {
                        continue;
                    }
                    clock += 1;
                    visited[b] = clock;
                    let row = b * words..(b + 1) * words;
                    let out = &mut live_out[row.clone()];
                    // Successor inputs only grow from zero under fixed kills and uses.
                    // Retain the phi seeds and previous unions, including on self-edges.
                    for &s in succs.iter() {
                        for (o, &i) in out.iter_mut().zip(&live_in[s * words..(s + 1) * words]) {
                            *o |= i;
                        }
                    }
                    entering.copy_from_slice(out);
                    for &ci in &writes[fact.writes.clone()] {
                        entering[ci as usize / 64] &= !(1 << (ci & 63));
                    }
                    for &ci in &reads[fact.reads.clone()] {
                        entering[ci as usize / 64] |= 1 << (ci & 63);
                    }
                    let known = &mut live_in[row];
                    if *known != *entering {
                        known.copy_from_slice(&entering);
                        clock += 1;
                        grown[b] = clock;
                    }
                }
                if clock == before {
                    break;
                }
            }
            for (&b, fact) in tree.order.iter().zip(&facts) {
                for &ci in &writes[fact.writes.start..fact.joins_end] {
                    live_in[b * words + ci as usize / 64] |= 1 << (ci & 63);
                }
            }
        }

        let effects = self.effects();
        let mut peak = 0usize;
        let mut peak_in_blk = vec![0usize; nb];
        let mut live_cross = vec![0u64; words];
        // The values of one block alone that are live: those stamped with its place + 1.
        let mut live_local = vec![0u32; ni];
        for (at, &b) in tree.order.iter().enumerate() {
            let stamp = at as u32 + 1;
            let mut local_cnt = 0usize;
            let mut cross_cnt = 0usize;
            if words > 0 {
                let bb = b * words;
                for w in 0..words {
                    live_cross[w] = live_out[bb + w];
                    cross_cnt += live_cross[w].count_ones() as usize;
                }
            }
            if let Some(Term::CondBr(V::Inst(u), _, _)) = self.blocks[b].term
                && def_blk[u as usize] != usize::MAX
            {
                let ci = cross_idx[u as usize];
                if ci != u32::MAX {
                    let w = (ci as usize) / 64;
                    let bit = 1u64 << (ci & 63);
                    if live_cross[w] & bit == 0 {
                        live_cross[w] |= bit;
                        cross_cnt += 1;
                    }
                } else {
                    live_local[u as usize] = stamp;
                    local_cnt += 1;
                }
            }
            let mut b_peak = cross_cnt + local_cnt;
            for &id in self.blocks[b].body.iter().rev() {
                let mut was_live = false;
                if def_blk[id as usize] != usize::MAX {
                    let ci = cross_idx[id as usize];
                    if ci != u32::MAX {
                        let w = (ci as usize) / 64;
                        let bit = 1u64 << (ci & 63);
                        if live_cross[w] & bit != 0 {
                            live_cross[w] &= !bit;
                            cross_cnt -= 1;
                            was_live = true;
                        }
                    } else if live_local[id as usize] == stamp {
                        live_local[id as usize] = 0;
                        local_cnt -= 1;
                        was_live = true;
                    }
                }
                if !was_live && !self.has_effect(&effects, id) {
                    continue;
                }
                for_each_operand(&self.insts[id as usize].op, |v| {
                    if let V::Inst(u) = v
                        && def_blk[u as usize] != usize::MAX
                    {
                        let ci = cross_idx[u as usize];
                        if ci != u32::MAX {
                            let w = (ci as usize) / 64;
                            let bit = 1u64 << (ci & 63);
                            if live_cross[w] & bit == 0 {
                                live_cross[w] |= bit;
                                cross_cnt += 1;
                            }
                        } else if live_local[u as usize] != stamp {
                            live_local[u as usize] = stamp;
                            local_cnt += 1;
                        }
                    }
                });
                b_peak = b_peak.max(cross_cnt + local_cnt);
            }
            peak_in_blk[b] = b_peak;
            peak = peak.max(b_peak);
        }
        (cross_idx, words, live_in, live_out, peak_in_blk, peak)
    }

    pub(super) fn peak_live_scalars(&self) -> usize {
        if self.blocks.is_empty() {
            return 0;
        }
        let tree = self.dominator_tree();
        let uniform_ints = self.wave_uniform_int_scalars();
        self.compute_liveness_info_for(&tree, uniform_ints.as_deref()).5
    }

    fn descriptor_op(&self, i: u32, index_kinds: &[u8]) -> Option<(bool, Option<V>)> {
        // Never unify or move a heap-index expression that feeds a non-uniform
        // handle (AMD `getDimensions` separation invariant).
        if index_kinds[i as usize] & NON_UNIFORM_INDEX != 0 {
            return None;
        }
        let inst = &self.insts[i as usize];
        let helper = Some((false, None));
        let target = Some((true, None));
        match &inst.op {
            Op::Bin(Bin::Add | Bin::Sub | Bin::Mul | Bin::And | Bin::Or | Bin::Xor, ..)
                if self.int_bits(inst.ty).is_some() =>
            {
                helper
            }
            Op::Bin(Bin::Shl | Bin::LShr | Bin::AShr, _, amount, _)
                if self
                    .int_k(*amount)
                    .is_some_and(|(bits, k)| k < u64::from(bits)) =>
            {
                helper
            }
            Op::Cast(Cast::Bitcast | Cast::Trunc | Cast::ZExt | Cast::SExt, _)
            | Op::Cmp(..)
            | Op::Select(..)
            | Op::Extract(..) => helper,
            Op::Call(f, args) => match (self.funcs[*f as usize].name.as_str(), &args[..]) {
                (
                    "dx.op.rawBufferLoad.f32" | "dx.op.rawBufferLoad.i32",
                    [_, h, at, unused, load_mask, _],
                ) if self.undef_value(*unused) && at != unused => {
                    let slot = self.host_table_slot(*h)?;
                    let safe = if slot == SLOT_TABLES {
                        matches!(self.int_k(*load_mask), Some((8, 1 | 3 | 7 | 15)))
                            && self.fixed_table_offset(*at)
                    } else {
                        let lanes = self.int_k(*load_mask)?.1.count_ones();
                        lanes > 0
                            && self.unsigned_max(*at, 32, 8)
                                <= 4 * u64::from(SLOT_STRIDES_COUNT - lanes)
                    };
                    safe.then_some((true, Some(*unused)))
                }
                ("dx.op.cbufferLoadLegacy.i32", _) if self.userdata_row(V::Inst(i)) => helper,
                ("dx.op.createHandleFromBinding", [_, _, index, uniform])
                    if self.int_k(*index).is_some() && self.int_k(*uniform) == Some((1, 0)) =>
                {
                    helper
                }
                ("dx.op.binary.i32", [opcode, _, _])
                    if matches!(self.int_k(*opcode), Some((32, 37..=40))) =>
                {
                    helper
                }
                ("dx.op.createHandleFromHeap", [_, _, _, uniform])
                    if self.int_k(*uniform) == Some((1, 0)) =>
                {
                    target
                }
                ("dx.op.annotateHandle", [_, handle, _]) => Some((
                    self.call_args(*handle, "dx.op.createHandleFromHeap")
                        .is_some(),
                    None,
                )),
                _ => None,
            },
            _ => None,
        }
    }

    fn count_invariant_heap_handles(&self) -> usize {
        if self.blocks.is_empty() {
            return 0;
        }
        let index_kinds = self.heap_index_kinds();
        let tree = self.dominator_tree();
        let mut keys: HashMap<Key, usize> = HashMap::new();
        let mut values: Vec<u32> = Vec::new();
        let mut numbers = vec![None::<usize>; self.insts.len()];
        let mut heap_handles = 0usize;
        for &b in &tree.order {
            for &i in &self.blocks[b].body {
                let Some((_, unused)) = self.descriptor_op(i, &index_kinds) else {
                    continue;
                };
                let mut canonical = self.insts[i as usize].clone();
                let mut invariant = true;
                map_operands(&mut canonical.op, |v| match v {
                    V::Const(_) if !self.undef_value(v) || Some(v) == unused => v,
                    V::Inst(j) if numbers[j as usize].is_some() => {
                        V::Inst(values[numbers[j as usize].unwrap()])
                    }
                    _ => {
                        invariant = false;
                        v
                    }
                });
                if !invariant {
                    continue;
                }
                let Some(key) = self.key_of(&canonical) else {
                    continue;
                };
                let n = *keys.entry(key).or_insert_with(|| {
                    let n = values.len();
                    values.push(i);
                    if let Op::Call(f, _) = self.insts[i as usize].op
                        && self.funcs[f as usize].name == "dx.op.createHandleFromHeap"
                    {
                        heap_handles += 1;
                    }
                    n
                });
                numbers[i as usize] = Some(n);
            }
        }
        heap_handles
    }

    /// Resolves `OptProfile` (including `Auto` pressure classification) into
    /// concrete per-pass register-pressure policy.
    pub(super) fn opt_config_for(
        &self,
        passes: u32,
        profile: crate::emit::by_hash::OptProfile,
    ) -> OptConfig {
        use crate::emit::by_hash::OptProfile;
        let resolved = match profile {
            OptProfile::Auto => {
                const HIGH_PRESSURE_LIVE: usize = 64;
                const HIGH_PRESSURE_INV_HANDLES: usize = 10;
                const VERY_HIGH_PRESSURE_LIVE: usize = 84;
                const LOW_PRESSURE_WIDE_MAX: usize = 56;
                if passes & (super::DEAD | super::REUSE | super::LICM | super::FIXED) != 0
                    && !self.blocks.is_empty()
                {
                    let low_native_vgprs = self.native_vgprs.is_some_and(|v| v < 64);
                    let peak = self.peak_live_scalars();
                    let effective_peak = match self.native_vgprs {
                        Some(v) if v < 64 => peak.min(v as usize),
                        _ => peak,
                    };
                    let inv = self.count_invariant_heap_handles();
                    if !low_native_vgprs
                        && (effective_peak >= VERY_HIGH_PRESSURE_LIVE
                            || (effective_peak >= HIGH_PRESSURE_LIVE
                                && inv >= HIGH_PRESSURE_INV_HANDLES))
                    {
                        OptProfile::Balanced
                    } else if effective_peak < LOW_PRESSURE_WIDE_MAX {
                        OptProfile::WideLoads
                    } else {
                        OptProfile::Standard
                    }
                } else {
                    OptProfile::Standard
                }
            }
            other => other,
        };
        if profile == OptProfile::Auto && resolved == OptProfile::Balanced && self.gfx_reg() {
            return OptConfig {
                sink_remat: SinkRematMode::CrossBlockAndRemat,
                ..self.opt_config_of(resolved)
            };
        }
        self.opt_config_of(resolved)
    }

    fn opt_config_of(&self, resolved: crate::emit::by_hash::OptProfile) -> OptConfig {
        use crate::emit::by_hash::OptProfile;
        match resolved {
            OptProfile::Auto | OptProfile::Standard => OptConfig {
                cse: CseScope::AllCrossBlock,
                dom_loads: true,
                licm: LicmMode::Full,
                descriptors: DescMode::Full,
                sink_remat: SinkRematMode::None,
                wide_shifted_loads: false,
            },
            OptProfile::WideLoads => OptConfig {
                cse: CseScope::AllCrossBlock,
                dom_loads: true,
                licm: LicmMode::Full,
                descriptors: DescMode::Full,
                sink_remat: SinkRematMode::None,
                wide_shifted_loads: true,
            },
            OptProfile::Balanced => OptConfig {
                cse: CseScope::LocalPressureOps,
                dom_loads: false,
                licm: LicmMode::CappedHeader12,
                descriptors: DescMode::CappedLoop4_2,
                sink_remat: SinkRematMode::None,
                wide_shifted_loads: false,
            },
            OptProfile::Aggressive => OptConfig {
                cse: CseScope::AllBlockLocal,
                dom_loads: false,
                licm: LicmMode::None,
                descriptors: DescMode::None,
                sink_remat: SinkRematMode::None,
                wide_shifted_loads: false,
            },
            OptProfile::NoFixed => OptConfig {
                cse: CseScope::NoFixedCrossBlock,
                dom_loads: false,
                licm: LicmMode::Full,
                descriptors: DescMode::None,
                sink_remat: SinkRematMode::None,
                wide_shifted_loads: false,
            },
            OptProfile::NoHoist => OptConfig {
                cse: CseScope::AllCrossBlock,
                dom_loads: true,
                licm: LicmMode::None,
                descriptors: DescMode::None,
                sink_remat: SinkRematMode::None,
                wide_shifted_loads: false,
            },
            OptProfile::RematOnly => OptConfig {
                cse: CseScope::AllCrossBlock,
                dom_loads: true,
                licm: LicmMode::Full,
                descriptors: DescMode::Full,
                sink_remat: SinkRematMode::CrossBlockAndRemat,
                wide_shifted_loads: false,
            },
            OptProfile::BalancedRemat => OptConfig {
                cse: CseScope::LocalPressureOps,
                dom_loads: false,
                licm: LicmMode::CappedHeader12,
                descriptors: DescMode::CappedLoop4_2,
                sink_remat: SinkRematMode::CrossBlockAndRemat,
                wide_shifted_loads: false,
            },
            OptProfile::BalancedSinkRemat => OptConfig {
                cse: CseScope::LocalPressureOps,
                dom_loads: false,
                licm: LicmMode::CappedHeader12,
                descriptors: DescMode::CappedLoop4_2,
                sink_remat: SinkRematMode::CrossBlockRematAndIntraBlock,
                wide_shifted_loads: false,
            },
            OptProfile::AggressiveRemat => OptConfig {
                cse: CseScope::AllBlockLocal,
                dom_loads: false,
                licm: LicmMode::None,
                descriptors: DescMode::None,
                sink_remat: SinkRematMode::CrossBlockAndRemat,
                wide_shifted_loads: false,
            },
            OptProfile::AggressiveSinkRemat => OptConfig {
                cse: CseScope::AllBlockLocal,
                dom_loads: false,
                licm: LicmMode::None,
                descriptors: DescMode::None,
                sink_remat: SinkRematMode::CrossBlockRematAndIntraBlock,
                wide_shifted_loads: false,
            },
            OptProfile::NoHoistRemat => OptConfig {
                cse: CseScope::AllCrossBlock,
                dom_loads: true,
                licm: LicmMode::None,
                descriptors: DescMode::None,
                sink_remat: SinkRematMode::CrossBlockAndRemat,
                wide_shifted_loads: false,
            },
            OptProfile::NoFixedRemat => OptConfig {
                cse: CseScope::NoFixedCrossBlock,
                dom_loads: false,
                licm: LicmMode::Full,
                descriptors: DescMode::None,
                sink_remat: SinkRematMode::CrossBlockAndRemat,
                wide_shifted_loads: false,
            },
            OptProfile::BalancedWide => OptConfig {
                cse: CseScope::LocalPressureOps,
                dom_loads: false,
                licm: LicmMode::CappedHeader12,
                descriptors: DescMode::CappedLoop4_2,
                sink_remat: SinkRematMode::None,
                wide_shifted_loads: true,
            },
            OptProfile::BalancedRematWide => OptConfig {
                cse: CseScope::LocalPressureOps,
                dom_loads: false,
                licm: LicmMode::CappedHeader12,
                descriptors: DescMode::CappedLoop4_2,
                sink_remat: SinkRematMode::CrossBlockAndRemat,
                wide_shifted_loads: true,
            },
            OptProfile::BalancedSinkRematWide => OptConfig {
                cse: CseScope::LocalPressureOps,
                dom_loads: false,
                licm: LicmMode::CappedHeader12,
                descriptors: DescMode::CappedLoop4_2,
                sink_remat: SinkRematMode::CrossBlockRematAndIntraBlock,
                wide_shifted_loads: true,
            },
            OptProfile::NoHoistWide => OptConfig {
                cse: CseScope::AllCrossBlock,
                dom_loads: true,
                licm: LicmMode::None,
                descriptors: DescMode::None,
                sink_remat: SinkRematMode::None,
                wide_shifted_loads: true,
            },
            OptProfile::AggressiveSinkRematWide => OptConfig {
                cse: CseScope::AllBlockLocal,
                dom_loads: false,
                licm: LicmMode::None,
                descriptors: DescMode::None,
                sink_remat: SinkRematMode::CrossBlockRematAndIntraBlock,
                wide_shifted_loads: true,
            },
            OptProfile::LoopOnlyDesc => OptConfig {
                cse: CseScope::AllCrossBlock,
                dom_loads: true,
                licm: LicmMode::Full,
                descriptors: DescMode::LoopOnly,
                sink_remat: SinkRematMode::None,
                wide_shifted_loads: false,
            },
            OptProfile::LoopOnlyDescWide => OptConfig {
                cse: CseScope::AllCrossBlock,
                dom_loads: true,
                licm: LicmMode::Full,
                descriptors: DescMode::LoopOnly,
                sink_remat: SinkRematMode::None,
                wide_shifted_loads: true,
            },
        }
    }

    /// Value-numbers draw-invariant host-table and uniform heap-handle expressions
    /// across the function and places them in the common dominator outside loops.
    pub(super) fn place_descriptors(&mut self, mode: DescMode) {
        if mode == DescMode::None || self.blocks.is_empty() {
            return;
        }
        let loop_only = mode != DescMode::Full;
        let high_pressure = mode == DescMode::CappedLoop4_2;
        let index_kinds = self.heap_index_kinds();
        let tree = self.dominator_tree();
        let preheader = tree.loop_preheaders();
        let outside_loops = |mut b: usize| {
            while let Some(p) = preheader[b] {
                b = p;
            }
            b
        };
        let mut keys = HashMap::new();
        let mut values = Vec::<DescriptorValue>::new();
        let mut in_loop_uses = Vec::<u32>::new();
        let mut numbers = vec![None::<usize>; self.insts.len()];
        for &b in &tree.order {
            for &i in &self.blocks[b].body {
                let Some((target, unused)) = self.descriptor_op(i, &index_kinds) else {
                    continue;
                };
                let mut canonical = self.insts[i as usize].clone();
                let mut invariant = true;
                map_operands(&mut canonical.op, |v| match v {
                    V::Const(_) if !self.undef_value(v) || Some(v) == unused => v,
                    V::Inst(j) if numbers[j as usize].is_some() => {
                        V::Inst(values[numbers[j as usize].unwrap()].inst)
                    }
                    _ => {
                        invariant = false;
                        v
                    }
                });
                if !invariant {
                    continue;
                }
                let Some(key) = self.key_of(&canonical) else {
                    continue;
                };
                let n = *keys.entry(key).or_insert_with(|| {
                    let n = values.len();
                    values.push(DescriptorValue {
                        inst: i,
                        common: b,
                        move_to: None,
                        across_blocks: false,
                    });
                    in_loop_uses.push(0);
                    n
                });
                numbers[i as usize] = Some(n);
                let value = &mut values[n];
                value.across_blocks |= b != value.common;
                value.common = tree.common(b, value.common);
                if preheader[b].is_some() {
                    in_loop_uses[n] += 1;
                }
                if target && ((!loop_only && value.across_blocks) || preheader[b].is_some()) {
                    value.move_to = Some(value.common);
                }
            }
        }

        if high_pressure {
            const MAX_TOTAL_LOOP_HANDLES: usize = 4;
            const MAX_TOTAL_LOOP_SHIFTS: usize = 2;
            let mut heap_all: Vec<(u32, usize)> = Vec::new();
            let mut shift_all: Vec<(u32, usize)> = Vec::new();
            for (n, value) in values.iter_mut().enumerate() {
                if value.move_to.is_none() {
                    continue;
                }
                if let Op::Call(f, ref args) = self.insts[value.inst as usize].op {
                    let name = self.funcs[f as usize].name.as_str();
                    if name == "dx.op.createHandleFromHeap" {
                        heap_all.push((in_loop_uses[n], n));
                    } else if matches!(name, "dx.op.rawBufferLoad.i32" | "dx.op.rawBufferLoad.f32")
                        && let Some(slot) = args.get(1).and_then(|&h| self.host_table_slot(h))
                    {
                        if slot == SLOT_TABLES {
                            value.move_to = None;
                        } else {
                            shift_all.push((in_loop_uses[n], n));
                        }
                    }
                }
            }
            heap_all.sort_unstable_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
            for &(_, n) in heap_all.iter().skip(MAX_TOTAL_LOOP_HANDLES) {
                values[n].move_to = None;
            }
            shift_all.sort_unstable_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
            for &(_, n) in shift_all.iter().skip(MAX_TOTAL_LOOP_SHIFTS) {
                values[n].move_to = None;
            }
            for n in 0..values.len() {
                if values[n].move_to.is_none() {
                    continue;
                }
                if let Op::Call(f, ref args) = self.insts[values[n].inst as usize].op
                    && self.funcs[f as usize].name == "dx.op.annotateHandle"
                    && let Some(&V::Inst(h)) = args.get(1)
                    && let Some(hn) = numbers[h as usize]
                    && values[hn].move_to.is_none()
                {
                    values[n].move_to = None;
                }
            }
        }

        for n in (0..values.len()).rev() {
            let value = &values[n];
            if value.move_to.is_none() {
                continue;
            }
            let i = value.inst;
            let at = outside_loops(value.common);
            values[n].move_to = Some(at);
            for_each_operand(&self.insts[i as usize].op, |v| {
                if let V::Inst(op_id) = v {
                    let operand = &mut values[numbers[op_id as usize].expect("invariant operand")];
                    operand.common = tree.common(operand.common, at);
                    operand.move_to = Some(operand.common);
                }
            });
        }
        if values.iter().all(|v| v.move_to.is_none()) {
            return;
        }

        let mut prefix = vec![Vec::new(); self.blocks.len()];
        let mut repl = vec![None; self.insts.len()];
        for value in &values {
            if let Some(b) = value.move_to {
                prefix[b].push(value.inst);
            }
        }
        for &b in &tree.order {
            let mut body = std::mem::take(&mut prefix[b]);
            for i in self.blocks[b].body.drain(..) {
                if let Some(n) = numbers[i as usize]
                    && values[n].move_to.is_some()
                {
                    if values[n].inst != i {
                        repl[i as usize] = Some(V::Inst(values[n].inst));
                    }
                } else {
                    body.push(i);
                }
            }
            self.blocks[b].body = body;
        }
        self.rewrite_values(&repl);
    }

    /// Register-lifetime compression:
    /// 1. Cross-block zero-cost sinking of pure ops to the LCA of their uses.
    /// 2. Selective rematerialization of cheap ops across high-pressure blocks.
    /// 3. Intra-block sink-to-first-use across large blocks.
    pub(super) fn sink_and_rematerialize(&mut self, mode: SinkRematMode) {
        if mode == SinkRematMode::None || self.blocks.is_empty() {
            return;
        }
        const SINK_THRESHOLD: usize = 48;
        const REMAT_THRESHOLD: usize = 64;
        let tree = self.dominator_tree();
        let uniform_ints = self.wave_uniform_int_scalars();
        let first = self.compute_liveness_info_for(&tree, uniform_ints.as_deref());
        if first.5 < SINK_THRESHOLD {
            return;
        }
        // (the first pass below starts from the same program)
        let mut first = Some(first);
        let loop_depth = self.loop_depths(&tree);
        let effects = self.effects();

        // Phase 1: Cross-block zero-cost code sinking (up to 4 passes for chains).
        for _ in 0..4 {
            let (cross_idx, words, live_in, _, peak_in_blk, _) = first
                .take()
                .unwrap_or_else(|| self.compute_liveness_info_for(&tree, uniform_ints.as_deref()));
            let nb = self.blocks.len();
            let ni = self.insts.len();
            let mut lca = vec![usize::MAX; ni];
            let mut add_use = |v: V, ub: usize| {
                if let V::Inst(u) = v {
                    let cur = lca[u as usize];
                    lca[u as usize] = if cur == usize::MAX {
                        ub
                    } else {
                        tree.common(cur, ub)
                    };
                }
            };
            for &b in &tree.order {
                for &p in &self.blocks[b].phis {
                    if let Op::Phi(incoming) = &self.insts[p as usize].op {
                        for &(v, from) in incoming {
                            add_use(v, from);
                        }
                    }
                }
                for &id in &self.blocks[b].body {
                    for_each_operand(&self.insts[id as usize].op, |v| add_use(v, b));
                }
                if let Some(Term::CondBr(v, _, _)) = self.blocks[b].term {
                    add_use(v, b);
                }
            }

            let mut sunk_to = vec![usize::MAX; ni];
            let mut prefix: Vec<Vec<u32>> = vec![Vec::new(); nb];
            let mut any_sunk = false;
            for &b in &tree.order {
                for &id in &self.blocks[b].body {
                    let dst = lca[id as usize];
                    if dst == usize::MAX
                        || dst == b
                        || !Self::dominates(&tree.idom, b, dst)
                        || !self.is_sinkable_pure(&effects, id)
                    {
                        continue;
                    }
                    let into_deeper_loop = loop_depth[dst] > loop_depth[b];
                    if into_deeper_loop
                        && !(peak_in_blk[dst] >= REMAT_THRESHOLD
                            && self.is_remat_zero_or_one_cycle(&effects, id))
                    {
                        continue;
                    }
                    let mut new_live = 0usize;
                    let mut seen = [u32::MAX; 4];
                    let mut n_seen = 0usize;
                    for_each_operand(&self.insts[id as usize].op, |v| {
                        if let V::Inst(u) = v
                            && self.is_counted_scalar_with(u, uniform_ints.as_deref())
                            && !seen[..n_seen].contains(&u)
                        {
                            if n_seen < seen.len() {
                                seen[n_seen] = u;
                                n_seen += 1;
                            }
                            let already_live = if words > 0 {
                                let uci = cross_idx[u as usize];
                                uci != u32::MAX
                                    && (live_in[dst * words + (uci as usize) / 64]
                                        & (1u64 << (uci & 63)))
                                        != 0
                            } else {
                                false
                            };
                            if !already_live {
                                new_live += 1;
                            }
                        }
                    });
                    let max_new = if !self.is_counted_scalar_with(id, uniform_ints.as_deref())
                        || into_deeper_loop
                    {
                        0
                    } else {
                        1
                    };
                    if new_live <= max_new {
                        sunk_to[id as usize] = dst;
                        prefix[dst].push(id);
                        any_sunk = true;
                    }
                }
            }
            if !any_sunk {
                break;
            }
            for &b in &tree.order {
                let mut new_body = std::mem::take(&mut prefix[b]);
                for id in self.blocks[b].body.drain(..) {
                    if sunk_to[id as usize] == usize::MAX {
                        new_body.push(id);
                    }
                }
                self.blocks[b].body = new_body;
            }
        }

        // Phase 2: Selective rematerialization of cheap ops across high-pressure blocks.
        for _ in 0..2 {
            let uniform_ints = self.wave_uniform_int_scalars();
            let (cross_idx, words, live_in, _, peak_in_blk, cur_peak) =
                self.compute_liveness_info_for(&tree, uniform_ints.as_deref());
            if cur_peak < REMAT_THRESHOLD || words == 0 {
                break;
            }
            let ni = self.insts.len();
            let nb = self.blocks.len();
            let mut used_in_phi = vec![false; ni];
            let mut use_blocks: Vec<Vec<usize>> = vec![Vec::new(); ni];
            for &b in &tree.order {
                for &p in &self.blocks[b].phis {
                    if let Op::Phi(incoming) = &self.insts[p as usize].op {
                        for &(v, _) in incoming {
                            if let V::Inst(u) = v {
                                used_in_phi[u as usize] = true;
                            }
                        }
                    }
                }
                for &id in &self.blocks[b].body {
                    for_each_operand(&self.insts[id as usize].op, |v| {
                        if let V::Inst(u) = v {
                            let blks = &mut use_blocks[u as usize];
                            if blks.last() != Some(&b) {
                                blks.push(b);
                            }
                        }
                    });
                }
                if let Some(Term::CondBr(V::Inst(u), _, _)) = self.blocks[b].term {
                    let blks = &mut use_blocks[u as usize];
                    if blks.last() != Some(&b) {
                        blks.push(b);
                    }
                }
            }

            let mut remat_prefix: Vec<Vec<u32>> = vec![Vec::new(); nb];
            let mut per_blk_repl: FxHashMap<(usize, u32), V> = FxHashMap::default();
            for &b in &tree.order {
                for &id in &self.blocks[b].body {
                    if used_in_phi[id as usize]
                        || uniform_ints
                            .as_deref()
                            .is_some_and(|u| u.get(id as usize).copied().unwrap_or(false))
                        || !self.is_remat_cheap(&effects, id)
                    {
                        continue;
                    }
                    let uci = cross_idx[id as usize];
                    if uci == u32::MAX {
                        continue;
                    }
                    let is_tiny = self.is_remat_zero_or_one_cycle(&effects, id);
                    let max_clones = if is_tiny { 48 } else { 12 };
                    let ubs = &use_blocks[id as usize];
                    let other_ubs: Vec<usize> = ubs.iter().copied().filter(|&ub| ub != b).collect();
                    if other_ubs.is_empty() || other_ubs.len() > max_clones {
                        continue;
                    }
                    let uw = (uci as usize) / 64;
                    let ubit = 1u64 << (uci & 63);
                    let hits_high = tree.order.iter().any(|&x| {
                        peak_in_blk[x] >= REMAT_THRESHOLD && (live_in[x * words + uw] & ubit) != 0
                    });
                    if !hits_high {
                        continue;
                    }
                    let ok = other_ubs.iter().all(|&ub| {
                        if loop_depth[ub] > loop_depth[b]
                            && !(is_tiny && peak_in_blk[ub] >= REMAT_THRESHOLD)
                        {
                            return false;
                        }
                        let mut ops_live = true;
                        for_each_operand(&self.insts[id as usize].op, |v| {
                            if let V::Inst(op) = v
                                && self.is_counted_scalar_with(op, uniform_ints.as_deref())
                            {
                                let oci = cross_idx[op as usize];
                                if oci == u32::MAX
                                    || (live_in[ub * words + (oci as usize) / 64]
                                        & (1u64 << (oci & 63)))
                                        == 0
                                {
                                    ops_live = false;
                                }
                            }
                        });
                        ops_live
                    });
                    if !ok {
                        continue;
                    }
                    let template = self.insts[id as usize].clone();
                    for ub in other_ubs {
                        let clone_id = self.insts.len() as u32;
                        self.insts.push(template.clone());
                        remat_prefix[ub].push(clone_id);
                        per_blk_repl.insert((ub, id), V::Inst(clone_id));
                    }
                }
            }
            if per_blk_repl.is_empty() {
                break;
            }
            for &b in &tree.order {
                let mut pref = std::mem::take(&mut remat_prefix[b]);
                if !pref.is_empty() {
                    for &cid in &pref {
                        map_operands(&mut self.insts[cid as usize].op, |v| {
                            if let V::Inst(u) = v
                                && let Some(&r) = per_blk_repl.get(&(b, u))
                            {
                                r
                            } else {
                                v
                            }
                        });
                    }
                    for &id in &self.blocks[b].body {
                        map_operands(&mut self.insts[id as usize].op, |v| {
                            if let V::Inst(u) = v
                                && let Some(&r) = per_blk_repl.get(&(b, u))
                            {
                                r
                            } else {
                                v
                            }
                        });
                    }
                    if let Some(Term::CondBr(V::Inst(u), t, f)) = self.blocks[b].term
                        && let Some(&r) = per_blk_repl.get(&(b, u))
                    {
                        self.blocks[b].term = Some(Term::CondBr(r, t, f));
                    }
                    pref.append(&mut self.blocks[b].body);
                    self.blocks[b].body = pref;
                }
            }
        }

        // Phase 3: Zero-cost intra-block sink-to-first-use across large blocks.
        if mode != SinkRematMode::CrossBlockRematAndIntraBlock {
            return;
        }
        let uniform_ints = self.wave_uniform_int_scalars();
        let (cross_idx, words, _, live_out, _, _) =
            self.compute_liveness_info_for(&tree, uniform_ints.as_deref());
        let effects = self.effects();
        for &b in &tree.order {
            if self.blocks[b].body.len() < 12 {
                continue;
            }
            let mut body = std::mem::take(&mut self.blocks[b].body);
            let term_use = match self.blocks[b].term {
                Some(Term::CondBr(V::Inst(u), _, _)) => Some(u),
                _ => None,
            };
            let mut idx = body.len();
            while idx > 0 {
                idx -= 1;
                let id = body[idx];
                if !self.is_sinkable_pure(&effects, id) {
                    continue;
                }
                let mut first_use = None;
                for (pos, &other) in body.iter().enumerate().skip(idx + 1) {
                    let mut uses_id = false;
                    for_each_operand(&self.insts[other as usize].op, |v| {
                        if v == V::Inst(id) {
                            uses_id = true;
                        }
                    });
                    if uses_id {
                        first_use = Some(pos);
                        break;
                    }
                }
                let target = match first_use {
                    Some(pos) => pos,
                    None => {
                        let used_after = term_use == Some(id)
                            || (words > 0
                                && cross_idx[id as usize] != u32::MAX
                                && (live_out[b * words + (cross_idx[id as usize] as usize) / 64]
                                    & (1u64 << (cross_idx[id as usize] & 63)))
                                    != 0);
                        if used_after {
                            body.len()
                        } else {
                            continue;
                        }
                    }
                };
                if target <= idx + 1 {
                    continue;
                }
                let mut killed = 0usize;
                let mut seen = [u32::MAX; 4];
                let mut n_seen = 0usize;
                for_each_operand(&self.insts[id as usize].op, |v| {
                    if let V::Inst(u) = v
                        && self.is_counted_scalar_with(u, uniform_ints.as_deref())
                        && !seen[..n_seen].contains(&u)
                    {
                        if n_seen < seen.len() {
                            seen[n_seen] = u;
                            n_seen += 1;
                        }
                        let live_later = term_use == Some(u)
                            || (words > 0
                                && (u as usize) < cross_idx.len()
                                && cross_idx[u as usize] != u32::MAX
                                && (live_out[b * words + (cross_idx[u as usize] as usize) / 64]
                                    & (1u64 << (cross_idx[u as usize] & 63)))
                                    != 0)
                            || body[idx + 1..].iter().any(|&other| {
                                let mut found = false;
                                for_each_operand(&self.insts[other as usize].op, |ov| {
                                    if ov == V::Inst(u) {
                                        found = true;
                                    }
                                });
                                found
                            });
                        if !live_later {
                            killed += 1;
                        }
                    }
                });
                let max_killed =
                    if self.is_counted_scalar_with(id, uniform_ints.as_deref()) { 1 } else { 0 };
                if killed <= max_killed {
                    let moved = body.remove(idx);
                    body.insert(target - 1, moved);
                }
            }
            self.blocks[b].body = body;
        }
    }

    fn schedule_room(peak: usize) -> bool {
        [40, 48, 64, 80]
            .into_iter()
            .find(|&limit| limit >= peak)
            .is_some_and(|limit| peak + 5 <= limit)
    }

    fn cheap_integer(&self, id: u32) -> bool {
        let inst = &self.insts[id as usize];
        match inst.op {
            Op::Bin(
                Bin::Add | Bin::Sub | Bin::Or | Bin::And | Bin::Xor | Bin::Shl | Bin::LShr | Bin::AShr,
                ..,
            ) => self.int_bits(inst.ty) == Some(32),
            Op::Cmp(_, a, _) => self.int_bits(self.type_of(a)) == Some(32),
            _ => false,
        }
    }

    /// Moves values that wait over slow reads down past them in heavy pixel programs
    /// ([`Self::sink_past_reads`]), splits long-lived cheap integer lifetimes in
    /// high-pressure blocks and pulls pure SRV/texture loads earlier across ALU when
    /// register headroom allows.
    pub(super) fn relieve_pressure(&mut self, remat: bool, schedule: bool) {
        if self.blocks.is_empty() {
            return;
        }
        let tree = self.dominator_tree();
        let uniform_ints = self.wave_uniform_int_scalars();
        let (cross_idx, words, _, live_out, mut peaks, peak) =
            self.compute_liveness_info_for(&tree, uniform_ints.as_deref());
        if remat && self.splits_at_reads(peak) {
            let effects = self.effects();
            let index_kinds = self.heap_index_kinds();
            let mut changed = false;
            for &b in &tree.order {
                if self.blocks[b].body.len() < 12 {
                    continue;
                }
                // (a reorder inside a block changes nothing of what leaves it)
                changed |=
                    self.sink_past_reads(b, &effects, &index_kinds, uniform_ints.as_deref(), |u| {
                        let ci = cross_idx[u as usize];
                        ci != u32::MAX
                            && live_out[b * words + ci as usize / 64] & (1 << (ci & 63)) != 0
                    });
            }
            if changed {
                peaks = self.compute_liveness_info_for(&tree, uniform_ints.as_deref()).4;
            }
        }
        for &b in &tree.order {
            if self.blocks[b].body.len() < 12 {
                continue;
            }
            if remat && peaks[b] >= 48 {
                self.split_integer_lifetime(b, 24, uniform_ints.as_deref());
            }
            if schedule && Self::schedule_room(peaks[b]) {
                self.schedule_read_window(b, 12);
            }
        }
    }

    fn split_integer_lifetime(&mut self, b: usize, min_gap: usize, uniform_ints: Option<&[bool]>) {
        let body = std::mem::take(&mut self.blocks[b].body);
        let mut last = FxHashMap::default();
        let mut pinned = HashSet::new();
        let mut out = Vec::with_capacity(body.len());
        for (pos, &id) in body.iter().enumerate() {
            for_each_operand(&self.insts[id as usize].op, |v| {
                last.insert(v, pos);
            });
        }
        let mut previous = FxHashMap::default();
        for (pos, id) in body.into_iter().enumerate() {
            let mut operands = Vec::new();
            for_each_operand(&self.insts[id as usize].op, |v| {
                if let V::Inst(_) = v {
                    operands.push(v);
                }
            });
            for v in operands {
                let V::Inst(src) = v else { continue };
                let Some(prev) = previous.insert(v, pos) else {
                    continue;
                };
                if pos - prev < min_gap
                    || last[&v] != pos
                    || pinned.contains(&v)
                    || uniform_ints.is_some_and(|u| u.get(src as usize).copied().unwrap_or(false))
                    || !self.cheap_integer(src)
                {
                    continue;
                }
                let mut live = true;
                for_each_operand(&self.insts[src as usize].op, |input| {
                    if matches!(input, V::Inst(_)) {
                        live &= last.get(&input).is_some_and(|&end| end > pos);
                        pinned.insert(input);
                    }
                });
                if !live {
                    continue;
                }
                let copy = self.insts.len() as u32;
                self.insts.push(self.insts[src as usize].clone());
                out.push(copy);
                map_operands(&mut self.insts[id as usize].op, |x| {
                    if x == v { V::Inst(copy) } else { x }
                });
            }
            out.push(id);
        }
        self.blocks[b].body = out;
    }

    fn schedule_read_window(&mut self, b: usize, window: usize) {
        let mut body = std::mem::take(&mut self.blocks[b].body);
        let mut floor = 0;
        for end in 1..body.len() {
            let id = body[end];
            let Op::Call(f, args) = &self.insts[id as usize].op else {
                continue;
            };
            let name = &self.funcs[*f as usize].name;
            if self.raw_srv_load(id).is_none() && !name.starts_with("dx.op.textureLoad.") {
                continue;
            }
            let mut begin = end;
            while begin > floor.max(end.saturating_sub(window)) {
                let prior = body[begin - 1];
                if args.contains(&V::Inst(prior))
                    || !matches!(
                        self.insts[prior as usize].op,
                        Op::Bin(..) | Op::Cast(..) | Op::Cmp(..) | Op::Select(..)
                    )
                {
                    break;
                }
                begin -= 1;
            }
            body[begin..=end].rotate_right(1);
            floor = end + 1;
        }
        self.blocks[b].body = body;
    }

    pub(super) fn lane_local_use(&self, i: u32) -> bool {
        let op = &self.insts[i as usize].op;
        match op {
            Op::Bin(..) | Op::Cast(..) | Op::Cmp(..) | Op::Select(..) | Op::Extract(..) => true,
            Op::Call(f, _) => {
                self.propagates_demand(op)
                    || self.funcs[*f as usize]
                        .name
                        .starts_with("dx.op.storeOutput.")
            }
            _ => false,
        }
    }

    fn delay_input_casts(&mut self) {
        let effects = self.effects();
        for b in 0..self.blocks.len() {
            let body = &self.blocks[b].body;
            if body.len() < 12 {
                continue;
            }
            let mut reads = FxHashMap::default();
            for &id in body {
                if self.constant_input(id) {
                    reads.insert(id, 0usize);
                }
            }
            if reads.is_empty() {
                continue;
            }
            let mut casts: FxHashMap<u32, (u32, usize, usize)> = FxHashMap::default();
            let mut pending = FxHashMap::default();
            let mut epoch = 0usize;
            for (at, &id) in body.iter().enumerate() {
                let op = &self.insts[id as usize].op;
                for_each_operand(op, |v| {
                    let V::Inst(src) = v else { return };
                    if let Some(count) = reads.get_mut(&src) {
                        *count += 1;
                    }
                    if let Some((input, start, segment)) = casts.remove(&src)
                        && epoch == segment
                        && at >= start + 8
                        && self.lane_local_use(id)
                    {
                        pending.insert(src, (input, id));
                    }
                });
                if let Op::Cast(Cast::Bitcast | Cast::ZExt, V::Inst(input)) = *op
                    && reads.contains_key(&input)
                {
                    casts.insert(id, (input, at, epoch));
                }
                if matches!(self.class(&effects, id), Effect::Writes | Effect::Lanes) {
                    epoch += 1;
                }
            }
            pending.retain(|_, (input, _)| reads[&*input] == 1);
            if pending.is_empty() {
                continue;
            }
            let mut before: FxHashMap<u32, Vec<u32>> = FxHashMap::default();
            let mut out = Vec::with_capacity(body.len());
            for &id in body {
                if let Some((_, first)) = pending.get(&id) {
                    before.entry(*first).or_default().push(id);
                } else {
                    if let Some(ids) = before.remove(&id) {
                        out.extend(ids);
                    }
                    out.push(id);
                }
            }
            self.blocks[b].body = out;
        }
    }

    /// Delays single-use input casts and pulls constant-indexed `dx.op.loadInput.*`
    /// reads down to their first in-block consumer to shorten interpolator live ranges.
    pub(super) fn local_inputs(&mut self) {
        if !self.funcs.iter().any(|f| f.name.starts_with("dx.op.loadInput.")) {
            return;
        }
        self.delay_input_casts();
        let mut repl = vec![None; self.insts.len()];
        for b in 0..self.blocks.len() {
            let mut seen = FxHashMap::default();
            let mut pending = BTreeMap::new();
            let mut out = Vec::with_capacity(self.blocks[b].body.len());
            for id in std::mem::take(&mut self.blocks[b].body) {
                let op = &self.insts[id as usize].op;
                if let Op::Call(f, args) = op && self.constant_input(id) {
                    let first = *seen.entry((*f, args.clone())).or_insert(id);
                    if first != id {
                        repl[id as usize] = Some(V::Inst(first));
                    } else {
                        pending.insert(id, ());
                    }
                    continue;
                }
                // Keep pending reads on the same side of a helper-lane demotion.
                if matches!(op, Op::Call(f, _) if self.funcs[*f as usize].name == "dx.op.discard") {
                    out.extend(std::mem::take(&mut pending).into_keys());
                    seen.clear();
                }
                for_each_operand(op, |arg| {
                    if let V::Inst(src) = resolve(&repl, arg)
                        && pending.remove(&src).is_some()
                    {
                        out.push(src);
                    }
                });
                out.push(id);
            }
            out.extend(pending.into_keys());
            self.blocks[b].body = out;
        }
        self.rewrite_values(&repl);
    }
}

/// Fewest console VGPRs of a pixel program [`Module::sink_past_reads`] reorders whatever its
/// own count of live values is.
const SPLIT_NATIVE_VGPRS: u32 = 88;
/// The live values that make it reorder a pixel program of fewer (never below 64: those keep
/// their integers in SGPRs), or of an unknown number.
const SPLIT_LIVE: usize = 84;

/// Values held across the slow reads of one block ([`Module::held_across_reads`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Held {
    /// The most held across any one read.
    peak: usize,
    /// The sum over the reads.
    total: usize,
}

/// Splitting live ranges at the slow reads (samples, texture and buffer loads) of a block.
impl Module {
    /// Whether this is a pixel program whose register count is worth a reorder.
    fn splits_at_reads(&self, peak: usize) -> bool {
        self.gfx_reg()
            && match self.native_vgprs {
                Some(v) => v >= SPLIT_NATIVE_VGPRS || (v >= 64 && peak >= SPLIT_LIVE),
                None => peak >= SPLIT_LIVE,
            }
    }

    /// A read of memory a thread waits for: values live over it keep their registers for all
    /// of the wait.
    pub(super) fn is_slow_read(&self, effects: &[Effect], id: u32) -> bool {
        let Op::Call(f, _) = &self.insts[id as usize].op else {
            return false;
        };
        effects[*f as usize] == Effect::Reads
            && self.funcs[*f as usize]
                .name
                .strip_prefix("dx.op.")
                .is_some_and(|name| {
                    [
                        "sample",
                        "textureLoad",
                        "textureGather",
                        "rawBufferLoad",
                        "bufferLoad",
                    ]
                    .iter()
                    .any(|kind| name.starts_with(kind))
                })
    }

    fn is_cbuffer_load(&self, id: u32) -> bool {
        matches!(&self.insts[id as usize].op, Op::Call(f, _)
            if self.funcs[*f as usize].name.starts_with("dx.op.cbufferLoadLegacy."))
    }

    /// Whether `id` occupies a register of each thread: conditions live in lane masks.
    fn holds_register(&self, id: u32, uniform_ints: Option<&[bool]>) -> bool {
        self.is_counted_scalar_with(id, uniform_ints)
            && self.int_bits(self.insts[id as usize].ty) != Some(1)
    }

    /// Whether `id` may be computed later in its own block: plain arithmetic, constant buffer
    /// reads and uniform heap handles. Never derivatives, inputs, wave or quad operations,
    /// memory reads, integer divisions, nor the index of a non-uniform handle
    /// ([`Self::heap_index_kinds`]).
    fn sinks_past_reads(&self, effects: &[Effect], index_kinds: &[u8], id: u32) -> bool {
        if index_kinds[id as usize] & NON_UNIFORM_INDEX != 0 || !self.is_sinkable_pure(effects, id)
        {
            return false;
        }
        let inst = &self.insts[id as usize];
        let uniform_heap_handle = |v: V| {
            self.call_args(v, "dx.op.createHandleFromHeap")
                .and_then(|args| self.int_k(*args.get(3)?))
                == Some((1, 0))
        };
        match &inst.op {
            Op::Bin(Bin::UDiv | Bin::SDiv | Bin::URem, ..) => self.int_bits(inst.ty).is_none(),
            Op::Bin(..) | Op::Cast(..) | Op::Select(..) => true,
            Op::Extract(V::Inst(src), _) => self.is_cbuffer_load(*src),
            Op::Call(f, args) => match self.funcs[*f as usize].name.as_str() {
                "dx.op.createHandleFromHeap" => uniform_heap_handle(V::Inst(id)),
                "dx.op.annotateHandle" => args.get(1).is_some_and(|&h| uniform_heap_handle(h)),
                name => [
                    "dx.op.cbufferLoadLegacy.",
                    "dx.op.unary.",
                    "dx.op.unaryBits.",
                    "dx.op.binary.",
                    "dx.op.tertiary.",
                    "dx.op.legacyF16ToF32",
                ]
                .iter()
                .any(|kind| name.starts_with(kind)),
            },
            _ => false,
        }
    }

    /// The registers held across each slow read of block `b`. A lane of a loaded struct counts
    /// from the load, wherever its `extractvalue` stands. Values that pass through the block
    /// unread are left out: no order of the block changes them.
    fn held_across_reads(
        &self,
        b: usize,
        effects: &[Effect],
        uniform_ints: Option<&[bool]>,
        leaves: impl Fn(u32) -> bool,
    ) -> Held {
        // Per value: how many reads stand before it is made, and before its last use.
        let mut span: FxHashMap<u32, (usize, usize)> = FxHashMap::default();
        let mut reads = 0;
        for &id in &self.blocks[b].body {
            let op = &self.insts[id as usize].op;
            for_each_operand(op, |v| {
                if let V::Inst(u) = v {
                    span.entry(u).or_insert((0, 0)).1 = reads;
                }
            });
            let from = match op {
                Op::Extract(V::Inst(src), _) => span[src].0,
                _ => reads + usize::from(self.is_slow_read(effects, id)),
            };
            span.insert(id, (from, from));
            reads += usize::from(self.is_slow_read(effects, id));
        }
        let mut change = vec![0isize; reads + 1];
        for (&id, &(from, to)) in &span {
            let to = if leaves(id) { reads } else { to };
            if from < to && self.holds_register(id, uniform_ints) {
                change[from] += 1;
                change[to] -= 1;
            }
        }
        let mut held = Held { peak: 0, total: 0 };
        let mut now = 0isize;
        for step in &change[..reads] {
            now += step;
            held.peak = held.peak.max(now as usize);
            held.total += now as usize;
        }
        held
    }

    /// Moves the cheap values of block `b` that wait over slow reads down past them:
    /// arithmetic to its first use, constant buffer reads and heap handles to just after the
    /// last read before theirs (they are fetched themselves, and keep the time until then).
    /// Nothing is copied and nothing leaves the block, so every lane, helper lanes too, runs
    /// what it ran before.
    ///
    /// A value moves only if it frees at least as many registers as the operands it then keeps
    /// alive longer take (a condition kept for a `select` counts as one: it takes a lane mask or
    /// one of few predicates), and at equality only if those operands can follow it. The block
    /// keeps its old order unless the new one holds fewer values across its reads.
    fn sink_past_reads(
        &mut self,
        b: usize,
        effects: &[Effect],
        index_kinds: &[u8],
        uniform_ints: Option<&[bool]>,
        live_out: impl Fn(u32) -> bool,
    ) -> bool {
        let body = &self.blocks[b].body;
        let n = body.len();
        let condition = match self.blocks[b].term {
            Some(Term::CondBr(V::Inst(u), _, _)) => Some(u),
            _ => None,
        };
        let leaves = |u: u32| condition == Some(u) || live_out(u);

        // For each place: the place just after the last slow read above it (0: none).
        let mut after_read = Vec::with_capacity(n + 1);
        after_read.push(0);
        for (at, &id) in body.iter().enumerate() {
            let last = after_read[at];
            after_read.push(if self.is_slow_read(effects, id) {
                at + 1
            } else {
                last
            });
        }
        if after_read[n] == 0 {
            return false;
        }
        let here: HashSet<u32> = body.iter().copied().collect();

        // From the end up, so that a value's uses have their places before it gets its own.
        // Per value: the places of its first and last use below.
        let mut uses: FxHashMap<u32, (usize, usize)> = FxHashMap::default();
        // Per struct a constant buffer load returns: the lanes of it that take a register.
        let mut lanes: FxHashMap<u32, usize> = FxHashMap::default();
        let mut moved: Vec<(usize, u32)> = Vec::new();
        for (at, &id) in body.iter().enumerate().rev() {
            let op = &self.insts[id as usize].op;
            let first = match uses.get(&id) {
                Some(&(first, _)) => Some(first),
                None => leaves(id).then_some(n),
            };
            let frees = match op {
                Op::Call(..) if self.is_cbuffer_load(id) => lanes.get(&id).copied().unwrap_or(0),
                _ => usize::from(self.holds_register(id, uniform_ints)),
            };
            let mut place = at;
            if let Some(first) = first
                && frees > 0
                && after_read[first] > at + 1
                && self.sinks_past_reads(effects, index_kinds, id)
            {
                let target = match op {
                    Op::Call(f, _)
                        if [
                            "dx.op.cbufferLoadLegacy.",
                            "dx.op.createHandle",
                            "dx.op.annotateHandle",
                        ]
                        .iter()
                        .any(|kind| self.funcs[*f as usize].name.starts_with(kind)) =>
                    {
                        after_read[first]
                    }
                    _ => first,
                };
                let fits = if let Op::Extract(V::Inst(src), _) = op {
                    // (a lane is in its register from the load on: it only makes way for it)
                    here.contains(src)
                } else {
                    let mut kept = Vec::new();
                    for_each_operand(op, |v| {
                        if let V::Inst(u) = v
                            && self.is_counted_scalar_with(u, uniform_ints)
                            && !leaves(u)
                            && uses.get(&u).is_none_or(|&(_, last)| last < target)
                            && !kept.contains(&u)
                        {
                            kept.push(u);
                        }
                    });
                    kept.len() < frees
                        || (kept.len() == frees
                            && kept.iter().all(|&u| {
                                here.contains(&u) && self.sinks_past_reads(effects, index_kinds, u)
                            }))
                };
                if fits {
                    place = target;
                    moved.push((target, id));
                }
            }
            if let Op::Extract(V::Inst(src), _) = op
                && frees > 0
                && first.is_some()
            {
                *lanes.entry(*src).or_insert(0) += 1;
            }
            for_each_operand(op, |v| {
                if let V::Inst(u) = v {
                    let (first, last) = uses.entry(u).or_insert((place, place));
                    *first = place.min(*first);
                    *last = place.max(*last);
                }
            });
        }
        if moved.is_empty() {
            return false;
        }

        // Values of one place in the order they had: each still follows what it reads.
        moved.reverse();
        moved.sort_by_key(|&(place, _)| place);
        let gone: HashSet<u32> = moved.iter().map(|&(_, id)| id).collect();
        let mut out = Vec::with_capacity(n);
        let mut next = moved.iter().peekable();
        for (at, &id) in body.iter().enumerate() {
            while let Some(&(_, id)) = next.next_if(|&&(place, _)| place == at) {
                out.push(id);
            }
            if !gone.contains(&id) {
                out.push(id);
            }
        }
        out.extend(next.map(|&(_, id)| id));

        let before = self.held_across_reads(b, effects, uniform_ints, leaves);
        let old = std::mem::replace(&mut self.blocks[b].body, out);
        let after = self.held_across_reads(b, effects, uniform_ints, leaves);
        let better = after.total < before.total && after.peak <= before.peak;
        if !better {
            self.blocks[b].body = old;
        }
        better
    }
}

#[cfg(test)]
mod tests {
    use super::super::super::{Attr, Module, Op, Term, pred};
    use super::super::ALL;
    use super::{CseScope, DescMode, LicmMode, SinkRematMode};
    use crate::emit::by_hash::OptProfile;

    #[test]
    fn opt_config_maps_profiles_and_sink_stage_inputs_moves_pixel_input() {
        let mut m = Module::default();
        m.set_pixel_stage();
        let void = m.void();
        let sig = m.func_ty(void, vec![]);
        m.function("main", sig, None, true);

        let bal = m.opt_config_for(ALL, OptProfile::BalancedSinkRematWide);
        assert_eq!(bal.cse, CseScope::LocalPressureOps);
        assert!(!bal.dom_loads);
        assert_eq!(bal.licm, LicmMode::CappedHeader12);
        assert_eq!(bal.descriptors, DescMode::CappedLoop4_2);
        assert_eq!(bal.sink_remat, SinkRematMode::CrossBlockRematAndIntraBlock);
        assert!(bal.wide_shifted_loads);

        let agg = m.opt_config_for(ALL, OptProfile::Aggressive);
        assert_eq!(agg.cse, CseScope::AllBlockLocal);
        assert_eq!(agg.licm, LicmMode::None);
        assert_eq!(agg.descriptors, DescMode::None);

        let entry = m.new_block();
        let then_b = m.new_block();
        let exit = m.new_block();
        let i32t = m.int(32);
        let i8t = m.int(8);
        let f32t = m.float();
        let in_sig = m.func_ty(f32t, vec![i32t, i32t, i32t, i8t, i32t]);
        m.ptr(in_sig);
        let load_in = m.function("dx.op.loadInput.f32", in_sig, Some(Attr::ReadNone), false);
        let op4 = m.i32(4);
        let k0 = m.i32(0);
        let k1 = m.i32(1);
        let col0 = m.i8(0);
        let undef = m.undef(i32t);
        let cond_in = m.call(entry, load_in, vec![op4, k0, k0, col0, undef]);
        let late_in = m.call(entry, load_in, vec![op4, k1, k0, col0, undef]);
        let f0 = m.f32(0);
        let cond = m.cmp(entry, pred::OGT, cond_in, f0);
        m.terminate(entry, Term::CondBr(cond, then_b, exit));

        let out_sig = m.func_ty(void, vec![f32t]);
        m.ptr(out_sig);
        let store_out = m.function("dx.op.storeOutput.f32", out_sig, Some(Attr::NoUnwind), false);
        m.call(then_b, store_out, vec![late_in]);
        m.terminate(then_b, Term::Br(exit));
        m.terminate(exit, Term::Ret);

        assert!(m.sink_stage_inputs());
        let entry_loads = m.blocks[entry]
            .body
            .iter()
            .filter(|&&id| matches!(m.insts[id as usize].op, Op::Call(f, _) if m.funcs[f as usize].name == "dx.op.loadInput.f32"))
            .count();
        let then_loads = m.blocks[then_b]
            .body
            .iter()
            .filter(|&&id| matches!(m.insts[id as usize].op, Op::Call(f, _) if m.funcs[f as usize].name == "dx.op.loadInput.f32"))
            .count();
        assert_eq!(entry_loads, 1, "only cond_in stays in entry");
        assert_eq!(then_loads, 1, "late_in sunk into then_b");
    }

    #[test]
    fn low_vgpr_sgpr_heavy_shader_keeps_cross_block_cse_and_avoids_uniform_remat() {
        use super::super::super::Bin;

        let mut m = Module::default();
        m.set_native_vgprs(49);
        let void = m.void();
        let i32t = m.int(32);
        let sig = m.func_ty(void, vec![]);
        m.function("main", sig, None, true);

        let entry = m.new_block();
        let b_mid = m.new_block();
        let exit = m.new_block();

        let gid_sig = m.func_ty(i32t, vec![i32t, i32t]);
        m.ptr(gid_sig);
        let gid_fn = m.function("dx.op.groupId.i32", gid_sig, Some(Attr::ReadNone), false);
        let tid_fn = m.function("dx.op.threadId.i32", gid_sig, Some(Attr::ReadNone), false);
        let wsig = m.func_ty(void, vec![i32t]);
        m.ptr(wsig);
        let sink = m.function("dx.op.storeOutput.i32", wsig, Some(Attr::NoUnwind), false);

        let (op94, op93, k0, k1, k2) = (m.i32(94), m.i32(93), m.i32(0), m.i32(1), m.i32(2));
        let gx = m.call(entry, gid_fn, vec![op94, k0]);
        let gy = m.call(entry, gid_fn, vec![op94, k1]);
        let tid = m.call(entry, tid_fn, vec![op93, k0]);

        // 96 live wave-uniform SGPR scalars across entry -> b_mid -> exit (far above 84).
        let mut sgprs = Vec::with_capacity(96);
        for i in 0..96u32 {
            let ki = m.i32(i + 3);
            let s = m.bin(entry, Bin::Xor, gx, ki);
            sgprs.push(s);
        }
        // A shared wave-uniform `mul i32` and `add i32` evaluated in entry and again in b_mid/exit.
        let mul_entry = m.bin(entry, Bin::Mul, gx, gy);
        let add_entry = m.bin(entry, Bin::Add, gx, gy);
        let c = m.cmp(entry, pred::NE, tid, k0);
        m.terminate(entry, Term::CondBr(c, b_mid, exit));

        // Duplicate `mul i32` in dominated block b_mid + 65 per-lane VGPR values in b_mid
        // to ensure cross-block rematerialization still skips wave-uniform `add_entry`.
        let mul_dup = m.bin(b_mid, Bin::Mul, gx, gy);
        let mut vgprs = Vec::with_capacity(66);
        for i in 0..66u32 {
            let ki = m.i32(i + 100);
            vgprs.push(m.bin(b_mid, Bin::Add, tid, ki));
        }
        let mut mid_acc = m.bin(b_mid, Bin::Add, mul_dup, add_entry);
        for v in vgprs {
            mid_acc = m.bin(b_mid, Bin::Add, mid_acc, v);
        }
        m.call(b_mid, sink, vec![mid_acc]);
        m.terminate(b_mid, Term::Br(exit));

        let mut acc = m.bin(exit, Bin::Add, mul_entry, add_entry);
        acc = m.bin(exit, Bin::Add, acc, k2);
        for s in sgprs {
            acc = m.bin(exit, Bin::Add, acc, s);
        }
        m.call(exit, sink, vec![acc]);
        m.terminate(exit, Term::Ret);

        let cfg = m.opt_config_for(ALL, OptProfile::Auto);
        assert_eq!(
            cfg.cse,
            CseScope::AllCrossBlock,
            "49 native VGPRs with 96 live uniform SGPRs must NOT downgrade to Balanced"
        );
        assert!(cfg.wide_shifted_loads, "49 < 56 resolves to WideLoads");

        // Full optimise(ALL) deduplicates `mul_dup` with `mul_entry` via cross-block CSE
        // before any sinking, and never rematerializes `add_entry`.
        m.optimise(ALL);
        let muls: usize = m
            .blocks
            .iter()
            .flat_map(|blk| &blk.body)
            .filter(|&&id| matches!(m.insts[id as usize].op, Op::Bin(Bin::Mul, ..)))
            .count();
        assert_eq!(muls, 1, "cross-block CSE deduplicates uniform mul i32");

        // Verify cross-block rematerialization also does not duplicate `add_entry` into `b_mid` or `exit`.
        m.sink_and_rematerialize(SinkRematMode::CrossBlockAndRemat);
        let gx_gy_adds: usize = m
            .blocks
            .iter()
            .flat_map(|blk| &blk.body)
            .filter(|&&id| matches!(m.insts[id as usize].op, Op::Bin(Bin::Add, a, b, _) if (a == gx && b == gy) || (a == gy && b == gx)))
            .count();
        assert_eq!(
            gx_gy_adds, 1,
            "wave-uniform scalar add must not be rematerialized across blocks"
        );
    }

    #[test]
    fn no_hoist_profile_latches_preserve_vgpr_pressure_across_two_phase_optimise() {
        use super::super::super::Bin;
        use super::super::{AmdBranches, DEAD, JUMPS, TAILS};

        let mut m = Module::default();
        let void = m.void();
        let sig = m.func_ty(void, vec![]);
        m.function("main", sig, None, true);
        let b0 = m.new_block();
        let z = m.i32(0);
        let _ = m.bin(b0, Bin::Add, z, z);
        m.terminate(b0, Term::Ret);

        m.optimise_with_profile_and_branches(
            ALL & !(DEAD | TAILS),
            OptProfile::NoHoistWide,
            AmdBranches::Off,
        );
        assert!(m.preserve_vgpr_pressure);
        // Second phase (e.g. post-`limit_exits`) with `Auto` must not clear `preserve_vgpr_pressure`.
        m.optimise_with_profile_and_branches(
            DEAD | JUMPS | TAILS,
            OptProfile::Auto,
            AmdBranches::Off,
        );
        assert!(
            m.preserve_vgpr_pressure,
            "two-phase optimise must keep preserve_vgpr_pressure latched"
        );
    }
}

/// [`Module::sink_past_reads`].
#[cfg(test)]
mod split_tests {
    use super::super::super::{
        Attr, Bin, Module, Op, Term, Ty, TypeDef, V, for_each_operand, pred,
    };
    use super::Held;

    /// One block of a pixel program under construction.
    struct Pixel {
        m: Module,
        b: usize,
        i32t: Ty,
        f32t: Ty,
        handle: Ty,
    }

    impl Pixel {
        fn new(native_vgprs: u32) -> Self {
            let mut m = Module::default();
            m.set_pixel_stage();
            m.set_native_vgprs(native_vgprs);
            let void = m.void();
            let main = m.func_ty(void, vec![]);
            m.function("main", main, None, true);
            let (i32t, f32t, i8t) = (m.int(32), m.float(), m.int(8));
            let p = m.ptr(i8t);
            let handle = m.named_struct("dx.types.Handle", vec![p]);
            let b = m.new_block();
            Self {
                m,
                b,
                i32t,
                f32t,
                handle,
            }
        }

        fn op(&mut self, name: &str, ret: Ty, attr: Attr, code: u32, args: &[V]) -> V {
            let mut all = vec![self.m.i32(code)];
            all.extend(args);
            let tys = all.iter().map(|&v| self.m.type_of(v)).collect();
            let sig = self.m.func_ty(ret, tys);
            self.m.ptr(sig);
            let f = self.m.function(name, sig, Some(attr), false);
            self.m.call(self.b, f, all)
        }

        /// A handle of the view heap, by a number of its own.
        fn view(&mut self, index: V, non_uniform: bool) -> V {
            let (no, flag) = (self.m.bool(false), self.m.bool(non_uniform));
            let h = self.handle;
            self.op(
                "dx.op.createHandleFromHeap",
                h,
                Attr::ReadNone,
                218,
                &[index, no, flag],
            )
        }

        fn row(&mut self, bound: V, row: u32) -> V {
            let ret = self
                .m
                .named_struct("dx.types.CBufRet.i32", vec![self.i32t; 4]);
            let row = self.m.i32(row);
            self.op(
                "dx.op.cbufferLoadLegacy.i32",
                ret,
                Attr::ReadOnly,
                59,
                &[bound, row],
            )
        }

        fn sample(&mut self, view: V, x: V) -> V {
            let ret = self
                .m
                .named_struct("dx.types.ResRet.f32", vec![self.f32t; 4]);
            let r = self.op("dx.op.sample.f32", ret, Attr::ReadOnly, 60, &[view, x]);
            self.m.extract(self.b, r, 0)
        }

        fn input(&mut self, id: u32) -> V {
            let (id, f) = (self.m.i32(id), self.f32t);
            self.op("dx.op.loadInput.f32", f, Attr::ReadNone, 4, &[id])
        }

        fn output(&mut self, v: V) {
            let void = self.m.void();
            let name = match self.m.types[self.m.type_of(v).0 as usize] {
                TypeDef::Float => "dx.op.storeOutput.f32",
                _ => "dx.op.storeOutput.i32",
            };
            self.op(name, void, Attr::NoUnwind, 5, &[v]);
        }

        fn end(&mut self) {
            self.m.terminate(self.b, Term::Ret);
        }

        fn at(&self, v: V) -> usize {
            let V::Inst(id) = v else {
                panic!("not an instruction")
            };
            self.m.blocks[self.b]
                .body
                .iter()
                .position(|&i| i == id)
                .expect("in the block")
        }

        fn held(&self) -> Held {
            self.m
                .held_across_reads(self.b, &self.m.effects(), None, |_| false)
        }

        /// Reorders, and checks what holds of every reorder: the same instructions, each after
        /// what it reads, and all that is not plain arithmetic in the order it had.
        fn relieve(&mut self) {
            let fixed = |p: &Self| -> Vec<u32> {
                let (effects, kinds) = (p.m.effects(), p.m.heap_index_kinds());
                let body = p.m.blocks[p.b].body.iter().copied();
                body.filter(|&i| !p.m.sinks_past_reads(&effects, &kinds, i))
                    .collect()
            };
            let live = |p: &Self| p.m.compute_liveness_info(&p.m.dominator_tree()).5;
            let (mut old, order) = (self.m.blocks[self.b].body.clone(), fixed(self));
            let (held, peak) = (self.held(), live(self));
            self.m.relieve_pressure(true, false);
            let body = &self.m.blocks[self.b].body;
            for (at, &id) in body.iter().enumerate() {
                for_each_operand(&self.m.insts[id as usize].op, |v| {
                    if let V::Inst(u) = v {
                        assert!(body[..at].contains(&u), "%{u} is read before it is made");
                    }
                });
            }
            assert_eq!(fixed(self), order);
            let mut new = body.clone();
            old.sort_unstable();
            new.sort_unstable();
            assert_eq!(new, old);
            let now = self.held();
            assert!(now.peak <= held.peak && now.total <= held.total);
            assert!(live(self) <= peak);
        }
    }

    /// 24 textures: every constant, handle index and handle made at the top, as the merging of
    /// equal values leaves them, then the samples, one after the other.
    fn long_block(native_vgprs: u32) -> (Pixel, Vec<V>, Vec<V>, Vec<V>) {
        let mut p = Pixel::new(native_vgprs);
        let zero = p.m.i32(0);
        let h = p.handle;
        let bound = p.op(
            "dx.op.createHandleFromBinding",
            h,
            Attr::ReadNone,
            217,
            &[zero],
        );
        let x = p.input(0);
        let (mut rows, mut views, mut scales) = (vec![], vec![], vec![]);
        for i in 0..24 {
            let row = p.row(bound, i);
            let index = p.m.extract(p.b, row, 0);
            let scale = p.m.extract(p.b, row, 1);
            let two = p.m.i32(2);
            let index = p.m.bin(p.b, Bin::Add, index, two);
            rows.push(row);
            views.push(p.view(index, false));
            scales.push(p.m.cast(p.b, super::Cast::Bitcast, scale, p.f32t));
        }
        let mut sum = x;
        for i in 0..24 {
            let texel = p.sample(views[i], x);
            let scaled = p.m.bin(p.b, Bin::Mul, texel, scales[i]);
            sum = p.m.bin(p.b, Bin::Add, sum, scaled);
        }
        p.output(sum);
        p.end();
        (p, rows, views, scales)
    }

    #[test]
    fn values_of_one_block_sink_past_the_samples_before_their_first_use() {
        let (mut p, rows, views, scales) = long_block(128);
        let before = p.held();
        // At the first sample: its scale, 23 handles and scales, x and the sum (x still).
        assert_eq!(before.peak, 24 + 23 + 1);
        p.relieve();
        // What a sample needs is made after the one before it: its own scale and handle lane
        // are all that is held, with x, the sum.
        let after = p.held();
        assert!(after.peak <= 4, "{before:?} -> {after:?}");
        for i in 1..24 {
            let (row, view, scale) = (p.at(rows[i]), p.at(views[i]), p.at(scales[i]));
            let texel = p.m.blocks[p.b].body[..row]
                .iter()
                .filter(|&&id| p.m.is_slow_read(&p.m.effects(), id))
                .count();
            assert_eq!(
                texel, i,
                "row {i} is read between its sample and the one before"
            );
            assert!(row < view && row < scale);
        }
        // A second run has nothing left to move.
        let body = p.m.blocks[p.b].body.clone();
        p.relieve();
        assert_eq!(p.m.blocks[p.b].body, body);
    }

    #[test]
    fn low_vgpr_programs_and_other_stages_keep_their_order() {
        let (mut p, ..) = long_block(49);
        let body = p.m.blocks[p.b].body.clone();
        p.relieve();
        assert_eq!(p.m.blocks[p.b].body, body);

        let (mut p, ..) = long_block(128);
        p.m.pixel_stage = false;
        p.relieve();
        assert_eq!(p.m.blocks[p.b].body, body);
    }

    #[test]
    fn a_value_stays_where_its_operands_would_wait_instead() {
        let mut p = Pixel::new(128);
        let zero = p.m.i32(0);
        let view = p.view(zero, false);
        let (x, y, z) = (p.input(0), p.input(1), p.input(2));
        // Two inputs that end here: one register for the sum, two if it moved.
        let sum = p.m.bin(p.b, Bin::Add, x, y);
        // One that ends here and cannot follow: nothing gained.
        let two = p.m.f32(2f32.to_bits());
        let twice = p.m.bin(p.b, Bin::Mul, z, two);
        // An input read again at the end: free to move.
        let w = p.input(3);
        let late = p.m.bin(p.b, Bin::Mul, w, two);
        // So is a choice, but for its condition, which ends here.
        let test = p.m.cmp(p.b, pred::OGT, w, two);
        let choice = p.m.select(p.b, test, w, two);
        let mut texels = vec![];
        for _ in 0..6 {
            texels.push(p.sample(view, w));
        }
        for v in texels
            .clone()
            .into_iter()
            .chain([late, sum, twice, choice, w])
        {
            p.output(v);
        }
        p.end();
        p.relieve();
        assert!(p.at(sum) < p.at(texels[0]));
        assert!(p.at(twice) < p.at(texels[0]));
        assert!(p.at(choice) < p.at(texels[0]));
        assert!(p.at(late) > p.at(texels[5]));
    }

    #[test]
    fn derivatives_quad_reads_and_non_uniform_indices_never_move() {
        let mut p = Pixel::new(128);
        let zero = p.m.i32(0);
        let f = p.f32t;
        let view = p.view(zero, false);
        let h = p.handle;
        let bound = p.op(
            "dx.op.createHandleFromBinding",
            h,
            Attr::ReadNone,
            217,
            &[zero],
        );
        let x = p.input(0);
        let ddx = p.op("dx.op.unary.f32", f, Attr::ReadNone, 83, &[x]);
        let root = p.op("dx.op.unary.f32", f, Attr::ReadNone, 24, &[x]);
        let quad = p.op(
            "dx.op.quadReadLaneAt.f32",
            f,
            Attr::NoUnwind,
            122,
            &[x, zero],
        );
        let row = p.row(bound, 1);
        let base = p.m.extract(p.b, row, 0);
        let (three, five) = (p.m.i32(3), p.m.i32(5));
        let index = p.m.bin(p.b, Bin::Add, base, three);
        let quotient = p.m.bin(p.b, Bin::UDiv, base, five);
        let scattered = p.view(index, true);
        let texels: Vec<V> = (0..6).map(|_| p.sample(view, x)).collect();
        let late = p.sample(scattered, x);
        for v in [ddx, root, quad, late, x].into_iter().chain(texels.clone()) {
            p.output(v);
        }
        p.output(quotient);
        p.output(base);
        p.end();
        p.relieve();
        for v in [ddx, quad, index, quotient, scattered] {
            assert!(p.at(v) < p.at(texels[0]));
        }
        assert!(
            p.at(root) > p.at(late),
            "the square root of the same input may"
        );
    }

    #[test]
    fn a_value_read_in_the_next_block_sinks_to_the_end_of_its_own() {
        let mut p = Pixel::new(128);
        let zero = p.m.i32(0);
        let view = p.view(zero, false);
        let x = p.input(0);
        let two = p.m.f32(2f32.to_bits());
        let far = p.m.bin(p.b, Bin::Mul, x, two);
        let texels: Vec<V> = (0..10).map(|_| p.sample(view, x)).collect();
        let next = p.m.new_block();
        p.m.terminate(p.b, Term::Br(next));
        let entry = std::mem::replace(&mut p.b, next);
        for v in texels.into_iter().chain([far, x]) {
            p.output(v);
        }
        p.end();
        p.b = entry;
        p.m.relieve_pressure(true, false);
        let V::Inst(far) = far else { panic!() };
        assert_eq!(p.m.blocks[entry].body.last(), Some(&far));
        assert!(matches!(p.m.insts[far as usize].op, Op::Bin(Bin::Mul, ..)));
    }

    #[test]
    fn no_block_ends_up_holding_more() {
        let mut seed = 0x9e37_79b9_7f4a_7c15u64;
        let mut next = |n: usize| {
            seed = seed
                .wrapping_mul(6_364_136_223_846_793_005)
                .wrapping_add(1_442_695_040_888_963_407);
            (seed >> 33) as usize % n
        };
        let mut improved = 0;
        for _ in 0..300 {
            let mut p = Pixel::new(96);
            let zero = p.m.i32(0);
            let h = p.handle;
            let bound = p.op(
                "dx.op.createHandleFromBinding",
                h,
                Attr::ReadNone,
                217,
                &[zero],
            );
            let mut views = vec![p.view(zero, false)];
            let (mut ints, mut floats) = (vec![p.m.i32(7)], vec![p.input(0), p.input(1)]);
            for n in 0..80 {
                let (a, b) = (floats[next(floats.len())], floats[next(floats.len())]);
                let (i, j) = (ints[next(ints.len())], ints[next(ints.len())]);
                match next(9) {
                    0 => {
                        let row = p.row(bound, n);
                        ints.extend((0..=next(3) as u32).map(|lane| p.m.extract(p.b, row, lane)));
                    }
                    1 => ints.push(p.m.bin(p.b, Bin::Add, i, j)),
                    2 => ints.push(p.m.bin(p.b, Bin::UDiv, i, j)),
                    3 => views.push(p.view(i, next(4) == 0)),
                    4 => floats.push(p.m.bin(p.b, Bin::Mul, a, b)),
                    5 => {
                        let test = p.m.cmp(p.b, pred::OGT, a, b);
                        floats.push(p.m.select(p.b, test, b, a));
                    }
                    6 => {
                        let f = p.f32t;
                        floats.push(p.m.cast(p.b, super::Cast::Bitcast, i, f));
                    }
                    _ => {
                        let view = views[next(views.len())];
                        floats.push(p.sample(view, a));
                    }
                }
            }
            for _ in 0..12 {
                let v = if next(3) == 0 {
                    ints[next(ints.len())]
                } else {
                    floats[next(floats.len())]
                };
                p.output(v);
            }
            p.end();
            p.m.drop_dead();
            let before = p.held().total;
            p.relieve();
            improved += usize::from(p.held().total < before);
        }
        assert!(improved > 100, "{improved} of 300 blocks");
    }
}

/// [`Module::compute_liveness_info`] against the plain solver it replaced.
#[cfg(test)]
mod liveness_tests {
    use std::collections::HashSet;

    use super::super::super::{Bin, FxHashMap, Module, Op, Term, V, for_each_operand, pred};
    use super::Tree;

    impl Module {
        /// [`Self::compute_liveness_info`] as it was first written: every block worked out again
        /// in every sweep, over bit sets of all it does. The passes read the result, so the
        /// shaders written depend on it bit for bit.
        fn liveness_by_full_sweeps(
            &self,
            tree: &Tree,
            sweeps: usize,
        ) -> (Vec<u32>, usize, Vec<u64>, Vec<u64>, Vec<usize>, usize) {
            let nb = self.blocks.len();
            let ni = self.insts.len();
            let mut def_blk = vec![usize::MAX; ni];
            for &b in &tree.order {
                for &id in self.blocks[b].phis.iter().chain(&self.blocks[b].body) {
                    if self.is_counted_scalar(id) {
                        def_blk[id as usize] = b;
                    }
                }
            }
            let mut cross_idx = vec![u32::MAX; ni];
            let mut n_cross = 0u32;
            let mut mark_cross = |id: u32| {
                if def_blk[id as usize] != usize::MAX && cross_idx[id as usize] == u32::MAX {
                    cross_idx[id as usize] = n_cross;
                    n_cross += 1;
                }
            };
            for &b in &tree.order {
                for &p in &self.blocks[b].phis {
                    mark_cross(p);
                    if let Op::Phi(incoming) = &self.insts[p as usize].op {
                        for &(v, _) in incoming {
                            if let V::Inst(u) = v {
                                mark_cross(u);
                            }
                        }
                    }
                }
                for &id in &self.blocks[b].body {
                    for_each_operand(&self.insts[id as usize].op, |v| {
                        if let V::Inst(u) = v
                            && def_blk[u as usize] != b
                        {
                            mark_cross(u);
                        }
                    });
                }
                if let Some(Term::CondBr(V::Inst(u), _, _)) = self.blocks[b].term
                    && def_blk[u as usize] != b
                {
                    mark_cross(u);
                }
            }

            let words = (n_cross as usize).div_ceil(64);
            let mut blk_use = vec![0u64; nb * words];
            let mut blk_def = vec![0u64; nb * words];
            let mut blk_phi_def = vec![0u64; nb * words];
            let mut phi_edges: FxHashMap<(usize, usize), Vec<u32>> = FxHashMap::default();
            if words > 0 {
                for &b in &tree.order {
                    let base = b * words;
                    for &p in &self.blocks[b].phis {
                        let ci = cross_idx[p as usize];
                        if ci != u32::MAX {
                            blk_phi_def[base + (ci as usize) / 64] |= 1u64 << (ci & 63);
                        }
                        if let Op::Phi(incoming) = &self.insts[p as usize].op {
                            for &(v, from) in incoming {
                                if let V::Inst(u) = v {
                                    let uci = cross_idx[u as usize];
                                    if uci != u32::MAX {
                                        phi_edges.entry((from, b)).or_default().push(uci);
                                    }
                                }
                            }
                        }
                    }
                    for &id in &self.blocks[b].body {
                        for_each_operand(&self.insts[id as usize].op, |v| {
                            if let V::Inst(u) = v {
                                let uci = cross_idx[u as usize];
                                if uci != u32::MAX {
                                    let w = (uci as usize) / 64;
                                    let bit = 1u64 << (uci & 63);
                                    if (blk_def[base + w] | blk_phi_def[base + w]) & bit == 0 {
                                        blk_use[base + w] |= bit;
                                    }
                                }
                            }
                        });
                        let ci = cross_idx[id as usize];
                        if ci != u32::MAX {
                            blk_def[base + (ci as usize) / 64] |= 1u64 << (ci & 63);
                        }
                    }
                    if let Some(Term::CondBr(V::Inst(u), _, _)) = self.blocks[b].term {
                        let uci = cross_idx[u as usize];
                        if uci != u32::MAX {
                            let w = (uci as usize) / 64;
                            let bit = 1u64 << (uci & 63);
                            if (blk_def[base + w] | blk_phi_def[base + w]) & bit == 0 {
                                blk_use[base + w] |= bit;
                            }
                        }
                    }
                }
            }

            let mut live_in = vec![0u64; nb * words];
            let mut live_out = vec![0u64; nb * words];
            if words > 0 {
                let mut new_out = vec![0u64; words];
                for _ in 0..sweeps {
                    let mut changed = false;
                    for &b in tree.order.iter().rev() {
                        new_out.fill(0);
                        let mut succ_buf = [0usize; 2];
                        let n_succ = match self.blocks[b].term {
                            Some(Term::Br(t)) => {
                                succ_buf[0] = t;
                                1
                            }
                            Some(Term::CondBr(_, t, f)) => {
                                succ_buf[0] = t;
                                succ_buf[1] = f;
                                if t == f { 1 } else { 2 }
                            }
                            _ => 0,
                        };
                        for &s in &succ_buf[..n_succ] {
                            let sb = s * words;
                            for w in 0..words {
                                new_out[w] |= live_in[sb + w] & !blk_phi_def[sb + w];
                            }
                            if let Some(edge_vals) = phi_edges.get(&(b, s)) {
                                for &uci in edge_vals {
                                    new_out[(uci as usize) / 64] |= 1u64 << (uci & 63);
                                }
                            }
                        }
                        let bb = b * words;
                        for w in 0..words {
                            let o = new_out[w];
                            let i_val = blk_use[bb + w] | (o & !blk_def[bb + w]) | blk_phi_def[bb + w];
                            if o != live_out[bb + w] || i_val != live_in[bb + w] {
                                live_out[bb + w] = o;
                                live_in[bb + w] = i_val;
                                changed = true;
                            }
                        }
                    }
                    if !changed {
                        break;
                    }
                }
            }

            let effects = self.effects();
            let mut peak = 0usize;
            let mut peak_in_blk = vec![0usize; nb];
            let mut live_cross = vec![0u64; words];
            let mut live_local: HashSet<u32> = HashSet::new();
            for &b in &tree.order {
                let mut cross_cnt = 0usize;
                if words > 0 {
                    let bb = b * words;
                    for w in 0..words {
                        live_cross[w] = live_out[bb + w];
                        cross_cnt += live_cross[w].count_ones() as usize;
                    }
                }
                live_local.clear();
                if let Some(Term::CondBr(V::Inst(u), _, _)) = self.blocks[b].term
                    && def_blk[u as usize] != usize::MAX
                {
                    let ci = cross_idx[u as usize];
                    if ci != u32::MAX {
                        let w = (ci as usize) / 64;
                        let bit = 1u64 << (ci & 63);
                        if live_cross[w] & bit == 0 {
                            live_cross[w] |= bit;
                            cross_cnt += 1;
                        }
                    } else {
                        live_local.insert(u);
                    }
                }
                let mut b_peak = cross_cnt + live_local.len();
                for &id in self.blocks[b].body.iter().rev() {
                    let mut was_live = false;
                    if def_blk[id as usize] != usize::MAX {
                        let ci = cross_idx[id as usize];
                        if ci != u32::MAX {
                            let w = (ci as usize) / 64;
                            let bit = 1u64 << (ci & 63);
                            if live_cross[w] & bit != 0 {
                                live_cross[w] &= !bit;
                                cross_cnt -= 1;
                                was_live = true;
                            }
                        } else if live_local.remove(&id) {
                            was_live = true;
                        }
                    }
                    if !was_live && !self.has_effect(&effects, id) {
                        continue;
                    }
                    for_each_operand(&self.insts[id as usize].op, |v| {
                        if let V::Inst(u) = v
                            && def_blk[u as usize] != usize::MAX
                        {
                            let ci = cross_idx[u as usize];
                            if ci != u32::MAX {
                                let w = (ci as usize) / 64;
                                let bit = 1u64 << (ci & 63);
                                if live_cross[w] & bit == 0 {
                                    live_cross[w] |= bit;
                                    cross_cnt += 1;
                                }
                            } else {
                                live_local.insert(u);
                            }
                        }
                    });
                    b_peak = b_peak.max(cross_cnt + live_local.len());
                }
                peak_in_blk[b] = b_peak;
                peak = peak.max(b_peak);
            }
            (cross_idx, words, live_in, live_out, peak_in_blk, peak)
        }
    }

    fn next(seed: &mut u64, n: usize) -> usize {
        *seed ^= *seed << 13;
        *seed ^= *seed >> 7;
        *seed ^= *seed << 17;
        (*seed >> 20) as usize % n
    }

    /// A module of `n` blocks that branch anywhere but to the entry (loops, side entries,
    /// blocks nothing reaches) and read any value from anywhere: liveness asks for no more.
    fn any_module(seed: &mut u64, n: usize) -> Module {
        let mut m = Module::default();
        let i32t = m.int(32);
        let blocks: Vec<usize> = (0..n).map(|_| m.new_block()).collect();
        let mut vals = vec![m.i32(0), m.i32(7)];
        let mut phis = Vec::new();
        for &b in &blocks {
            for _ in 0..if b == 0 { 0 } else { next(seed, 3) } {
                let p = m.phi(b, i32t);
                phis.push((b, p));
                vals.push(p);
            }
            for _ in 0..next(seed, 6) {
                let (x, y) = (vals[next(seed, vals.len())], vals[next(seed, vals.len())]);
                vals.push(m.bin(b, Bin::Add, x, y));
            }
        }
        for &b in &blocks {
            let mut to = || 1 + next(seed, n - 1);
            let (t, f) = (to(), to());
            let term = match next(seed, 8) {
                0 => Term::Ret,
                1..=3 => Term::Br(t),
                _ => {
                    let (x, y) = (vals[next(seed, vals.len())], vals[next(seed, vals.len())]);
                    Term::CondBr(m.cmp(b, pred::EQ, x, y), t, f)
                }
            };
            m.terminate(b, term);
        }
        // reads of values made further on, too
        for id in 0..m.insts.len() {
            if next(seed, 4) == 0
                && let Op::Bin(_, x, _, _) = &mut m.insts[id].op
            {
                *x = vals[next(seed, vals.len())];
            }
        }
        for (b, p) in phis {
            let from: Vec<usize> = (0..n)
                .filter(|&q| m.successors(q).contains(&b))
                .collect();
            let incoming = from.iter().map(|&q| (vals[next(seed, vals.len())], q)).collect();
            m.set_phi(p, incoming);
        }
        m
    }

    #[test]
    fn liveness_is_the_plain_solvers_on_any_control_flow() {
        let mut seed = 0x9E37_79B9_7F4A_7C15;
        let mut crossing = 0;
        for round in 0..600 {
            let m = any_module(&mut seed, 2 + round % 60);
            let tree = m.dominator_tree();
            let got = m.compute_liveness_info(&tree);
            assert_eq!(got, m.liveness_by_full_sweeps(&tree, 16), "module {round}");
            crossing += usize::from(got.1 > 1);
        }
        assert!(crossing > 100, "too few modules with more than 64 values across blocks");
    }

    #[test]
    fn liveness_keeps_self_edge_phi_uses_and_skips_dead_predecessors() {
        let mut m = Module::default();
        let ty = m.int(32);
        let one = m.i32(1);
        let entry = m.new_block();
        let dead = m.new_block();
        let header = m.new_block();
        let exit = m.new_block();
        let step = m.bin(entry, Bin::Add, one, one);
        // Span multiple words, with repeated reads of step and distinct backedge uses.
        for _ in 0..65 {
            let init = m.bin(entry, Bin::Add, step, one);
            let phi = m.phi(header, ty);
            let next = m.bin(header, Bin::Add, phi, step);
            m.set_phi(phi, vec![(init, entry), (next, header), (init, dead)]);
        }
        let cond = m.cmp(header, pred::EQ, step, one);
        m.terminate(entry, Term::Br(header));
        m.terminate(dead, Term::Br(header));
        m.terminate(header, Term::CondBr(cond, header, exit));
        m.terminate(exit, Term::Ret);

        let tree = m.dominator_tree();
        let got = m.compute_liveness_info(&tree);
        assert_eq!(got, m.liveness_by_full_sweeps(&tree, 16));
        let (_, words, _, out, _, _) = got;
        let live_count = |b: usize| {
            out[b * words..(b + 1) * words]
                .iter()
                .map(|w| w.count_ones())
                .sum::<u32>()
        };
        assert_eq!(live_count(dead), 0);
        assert_eq!(live_count(header), 66); // The 65 backedge values and step.
    }

    /// A value read only behind the innermost way out of a nest deeper than the sweeps go:
    /// the limit cuts its lifetime short, and must cut it at the same block.
    #[test]
    fn liveness_stops_at_the_same_sweep_in_a_deep_loop_nest() {
        const DEPTH: usize = 40;
        let mut m = Module::default();
        let (one, two) = (m.i32(1), m.i32(2));
        let entry = m.new_block();
        // heads[k] leads on to the head inside it, or to the latch of the loop inside it
        let heads: Vec<usize> = (0..DEPTH).map(|_| m.new_block()).collect();
        let latches: Vec<usize> = (0..=DEPTH).map(|_| m.new_block()).collect();
        let last = m.new_block();
        let v = m.bin(entry, Bin::Add, one, two);
        let c = m.cmp(entry, pred::EQ, one, two);
        m.terminate(entry, Term::Br(heads[0]));
        for k in 0..DEPTH {
            let inner = if k + 1 < DEPTH { heads[k + 1] } else { latches[DEPTH] };
            let out = if k == 0 { last } else { latches[k] };
            m.terminate(heads[k], Term::CondBr(c, inner, out));
        }
        for k in 1..=DEPTH {
            m.terminate(latches[k], Term::Br(heads[k - 1]));
        }
        m.terminate(latches[0], Term::Ret);
        let _ = m.bin(last, Bin::Add, v, one);
        m.terminate(last, Term::Ret);

        let tree = m.dominator_tree();
        let got = m.compute_liveness_info(&tree);
        assert_eq!(got, m.liveness_by_full_sweeps(&tree, 16));
        assert_ne!(got, m.liveness_by_full_sweeps(&tree, 1000), "the limit is not reached");
    }
}
