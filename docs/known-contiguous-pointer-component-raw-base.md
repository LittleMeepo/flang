# Known-Contiguous Pointer Component Raw-Base Canonicalization

This note summarizes the background, current evidence, and an implementation
plan for optimizing address calculation for known-contiguous Fortran pointer
components in classic-flang.

The investigation used the optional sibling-worktree reproducers
`../cube/repro_fx_descriptor.f90` and
`../cube/repro_fx_descriptor_cpp.cpp`. The compiler regression tests described
below are self-contained in this repository.

## Problem Summary

The current small reproducer compares a Fortran loop using a derived-type
pointer component:

```fortran
type :: cell
  real(dp), pointer, contiguous :: pv(:,:,:,:)
end type cell

fx(k,i,j,n,ivar) = q_for_fx(k,i,j,n) * qmt(ivar)%pv(k,ii-1,j,n) * dy
```

with a C++ raw-pointer version:

```cpp
const double *qmtv = qmt[ivar];
fx[fx_base + k] = q_for_fx[qfx_base + k] * qmtv[qmt_base + k] * dy;
```

After the current `CONTIGATTR` propagation/lowering fix, the Fortran inner
`k` loop vectorizes to contiguous SVE loads/stores. The remaining performance
gap is not a gather/scatter issue. It comes from extra pre-vector address
setup caused by descriptor-derived address calculation for
`qmt(ivar)%pv`.

Observed outlined-loop instruction counts from the current reproducer:

```text
C++ outlined:    lines=316 sdiv=3 msub=3 ldrx=8  ldp=10 ld1d=4 st1d=2 fmul=6
Fortran bad:    lines=369 sdiv=4 msub=7 ldrx=33 ldp=18 ld1d=4 st1d=2 fmul=6
```

Both inner vector bodies are essentially the same:

```text
four contiguous ld1d operations
two independent fmul chains
two contiguous st1d operations
```

The Fortran extra cost is in descriptor/member field loads and construction of
the base address before entering the vector body.

## Current Lowering Shape

Fortran pointer component access is lowered roughly as the following schematic
expression. The actual descriptor fields are loaded with `get_sdsc_element`,
using `DESC_HDR_LEN + dim * DESC_DIM_LEN + DESC_DIM_LMULT` for dimension
multipliers and `DESC_HDR_LBASE` for the local base offset.

```text
data_base = load qmt(ivar)%pv$p
m2        = load qmt(ivar)%pv$sd.dim2.lmult
m3        = load qmt(ivar)%pv$sd.dim3.lmult
m4        = load qmt(ivar)%pv$sd.dim4.lmult
lbase     = load qmt(ivar)%pv$sd.lbase

addr = data_base + (k + (ii-1)*m2 + j*m3 + n*m4 + lbase) * 8
```

This is a schematic for the descriptor-derived linear index. In the actual
classic-flang lowering, `subscr.offset`, `subscr.zbase`, `coffset`, and
`subscr.elmscz` are combined later in `finish_array`; any implementation must
preserve that convention rather than treating the simplified expression above
as a complete replacement.

The desired C++-like shape is:

```text
qmtv = load qmt(ivar)%pv$p
base = qmtv + precomputed_outer_offset
addr = base + k * 8
```

In other words, canonicalize the descriptor-derived expression into an
adjusted raw base plus the unit-stride inner induction variable.

## Important Source Locations

### flang1 attribute propagation

`CONTIGATTR` and descriptor contiguity are emitted by flang1:

- `tools/flang1/flang1exe/lowersym.c`
  - around line 232: helper propagating `CONTIGATTR` to the hidden data
    pointer and setting descriptor `s1`/`contig` state
  - around line 3878: writes `contigattr`
  - around line 4326: writes `contigattr` for descriptors

These are important because flang2 must see the pointer component as
known-contiguous.

### flang2 descriptor subscript expansion

Most of the remaining issue is in:

- `tools/flang2/flang2exe/exp_ftn.cpp`

Key functions and lines:

- `is_known_contiguous_symbol` around line 1688
- `is_known_contiguous_ref` around line 1710
- `compute_sdsc_subscr` around line 1729
- `known_contig = is_known_contiguous_ref(arraysym, sdsc)` around line 1945
- initial first-dimension handling around line 1955
- per-dimension address terms via `add_ptr_subscript` around line 2011
- descriptor `DESC_HDR_LBASE` load around line 2050
- skip non-contiguous byte-length element-size path around line 2058
- `add_ptr_subscript` around line 2148
- descriptor `DIM_LMULT` load in `add_ptr_subscript` around line 2186
- `get_sdsc_element` around line 2265

There is a second similar path later in the same file:

- known-contiguous check around line 2495
- per-dimension address terms around line 2510
- `DIM_LMULT` load around line 2550
- `DESC_HDR_LBASE` load around line 2626

Both paths should be audited before implementation.

### LLVM vectorizer

LLVM already does the right thing once the pointer is proven consecutive:

- `llvm/lib/Transforms/Vectorize/LoopVectorize.cpp`
  - `memoryInstructionCanBeWidened`, around line 3460:
    `Legal->isConsecutivePtr(...)`
  - `getConsecutiveMemOpCost`, around line 5668
  - loop-versioning metadata around line 7678

This is not primarily an LLVM SVE/backend issue. LLVM receives descriptor-load
based IR from classic-flang and cannot safely infer Fortran descriptor
semantics by itself.

## Why `CONTIGUOUS` Is Not Enough

`contiguous` means the array elements are stored contiguously, but it does not
by itself prove all of the following:

- all `qmt(ivar)%pv` components have identical extents;
- all `qmt(ivar)%pv` components have the expected lower bounds;
- descriptor fields cannot be modified through aliasing during the region;
- descriptor `DIM_LMULT` values match the C++ raw `IDX` constants;
- the component can be treated as a simple `double *` for all references.

Therefore, a fully C++-like raw-pointer lowering must either prove these facts
statically or guard them dynamically.

## Recommended Implementation Strategy

There are two related but distinct solutions. They are numbered by increasing
aggressiveness, not by mandatory implementation order. Solution 1 is a safe IR
canonicalization that keeps descriptor semantics. Solution 2 is an optional
runtime-guarded fast path that can approach C++ raw-pointer code generation
when the descriptor layout checks pass.

### Solution 1: Conservative Raw-Base Canonicalization

Goal: improve IR shape without removing semantic descriptor facts.

Target transformation:

```text
data_base = load pv$p
m2        = load dim2.lmult
m3        = load dim3.lmult
m4        = load dim4.lmult
lbase     = load desc.lbase

outer_index = (ii-1)*m2 + j*m3 + n*m4 + lbase
outer_base  = data_base + outer_index * sizeof(real)
addr        = outer_base + k * sizeof(real)
```

This still uses descriptor loads, so it is semantically conservative. The
benefit is that the vector loop sees a cleaner unit-stride raw base. LLVM LICM,
CSE, SCEV, and address-generation selection have a simpler form to optimize.
This solution should not be described as proving C++ layout or eliminating
descriptor reads; it is only a canonicalization of the existing descriptor
formula.

Candidate conditions:

```text
known_contig == true
STYPEG(sdsc) == ST_MEMBER
pointer component can be identified through arraysym/sdsc
element type is not deferred character
not polymorphic/class descriptor
not assumed-rank
no vector subscript
no explicit non-unit section stride
```

Allocatable components may be a later extension, but they should not be folded
into the first implementation without auditing their descriptor and lifetime
rules separately.

Potential helpers to add to `exp_ftn.cpp`:

```cpp
static bool is_known_contig_member_pointer_ref(SPTR arraysym, SPTR sdsc,
                                               ADSC *adp);

static int build_contig_member_outer_offset(...);

static bool try_build_contig_member_raw_base_subscr(ILM *ilmp, bool bigobj,
                                                    ...);
```

The helper should be called from `compute_sdsc_subscr` after `known_contig`
is computed and before the current generic per-dimension loop calls
`add_ptr_subscript`. It must preserve the existing `coffset`, `zbase`,
`any_kr`/`bigobj`, and element-size scaling behavior used by the generic path.

Important: do not skip descriptor `DIM_LMULT`/`LBASE` loads in Solution 1.
Only reorganize them into a better canonical form.

### Solution 1 Current Status

Status as of 2026-07-10: Solution 1 is implemented behind the temporary
internal flag `-Mx,183,0x1000000`.

Implemented pieces:

- `is_known_contig_member_pointer_ref` is now a reusable non-debug helper in
  `tools/flang2/flang2exe/exp_ftn.cpp`.
- Pointer-component identity is checked structurally. A directly available
  owner must be a `ST_MEMBER` with `POINTER`, `CONTIGATTR`, and exactly the
  requested `SDSC`. The imported hidden representation is accepted only when
  it forms the established `$p -> $o -> $sd` chain, including both reverse
  `MIDNUM` links and the exact descriptor symbol.
- `compute_sdsc_subscr` applies the conservative raw-base canonicalization.
  `create_sdsc_subscr` is intentionally excluded: its current caller supplies
  no member descriptor base (`sdscilix`), so enabling this path for a member
  would rely on an unusable pre-existing path.
- The canonicalization preserves descriptor-derived `DIM_LMULT` and
  `DESC_HDR_LBASE` reads. It only moves the outer descriptor-derived offset
  into an adjusted raw base and leaves the first-dimension offset as the final
  subscript expression.
- The adjusted base is wrapped in `IL_CSEAR`. This prevents
  `iliutil.cpp:red_damv` from immediately reassociating the adjusted base and
  first-dimension offset back into one scaled index before LLVM IR is emitted.
- Non-contiguous pointer components, deferred character elements, non-member
  descriptors, class descriptors, and mismatched array descriptors are
  rejected by the helper.
- Successful debug tracing remains available through
  `-Mq,0,1 -Mq,49,0x8000`; it is emitted after the ILI state has been changed.

Regression coverage added:

- `test/llvm_ir_correct/contig_pointer_component_raw_base.f90`
  checks the optimized LLVM IR and AArch64 SVE assembly directly. It verifies
  that `DIM_LMULT`/`LBASE` loads remain, the adjusted base is formed outside
  the vector body, and the vector body addresses through
  `adjusted_base + index`. Its non-contiguous control keeps the stride-times-IV
  formula in the loop.
- `test/f90_correct/src/contig_member_raw_base.f90` checks runtime correctness
  for ranks 1, 3, and 4, pointer bounds remapping, different component shapes,
  non-default lower bounds, a `k + 2` first subscript, and a constant first
  subscript.
- `test/f90_correct/inc/contig_member_raw_base.mk` and
  `test/f90_correct/lit/contig_member_raw_base.sh` wire the runtime test into
  the existing runmake-style `f90_correct` harness.

Verification performed while updating the implementation:

- `gmake -C ../build-classic-flang/flang flang2 -j4` completed successfully.
- Both direct FileCheck pipelines in
  `contig_pointer_component_raw_base.f90` passed.
- The runtime test passed at `-O0` and `-O3` with
  `-Mx,183,0x1000000`.
- The generated IR passed LLVM verification, and the adjusted base remained a
  loop-external GEP after optimization.

This completes the conservative Solution 1 target. Solution 2 remains
separately gated because it introduces runtime control flow. Neither path is
enabled by default.

### Solution 2: Runtime-Guarded C++-Like Fast Path

Goal: reach C++ raw-pointer address arithmetic when the descriptor layout
matches the expected shape.

Generate:

```text
if (descriptor_matches_expected_layout(qmt(ivar)%pv, loop_bounds)) {
  fast raw-pointer path
} else {
  original descriptor-derived path
}
```

The guard must check at least:

```text
first dimension unit stride, either implicit or represented as DIM1_LMULT == 1
DIM2_LMULT == expected_extent_dim1
DIM3_LMULT == expected_extent_dim1 * expected_extent_dim2
DIM4_LMULT == expected_extent_dim1 * expected_extent_dim2 * expected_extent_dim3
DESC_HDR_LBASE/subscr.zbase convention matches the raw IDX lower-bound model
element byte length == sizeof(real) only when the lowering would otherwise
  depend on descriptor byte length; for fixed-size real(dp) this is normally
  implied by the element type
```

The fast path can then use:

```text
qmtv = load pv$p
qmt_idx = raw IDX from the same lower-bound convention validated by the guard
addr = qmtv + (qmt_idx + k) * sizeof(real)
```

The fallback path must preserve the current descriptor-derived lowering.

Solution 2 current status as of 2026-07-10:

Status: planned but not implemented in this change. Solution 2 should remain
separately gated because it introduces runtime control flow and layout
assumptions beyond the conservative Solution 1 canonicalization.

Recommended gating:

- initially protect this behind an internal option/XBIT;
- only enable by default after tests cover non-default lower bounds and
  differing component shapes;
- keep the unguarded Solution 1 canonicalization independent from this fast
  path. Solution 2 may reuse Solution 1 helpers, but should remain separately
  gated because it introduces control flow and runtime layout assumptions.

## Alias and Metadata Opportunities

The C++ no-`restrict` reproducer still gets `!alias.scope`/`!noalias` in the
vector body via LLVM loop versioning/runtime pointer checks. Fortran mostly
gets `!llvm.access.group` and TBAA.

Potential classic-flang improvements:

- keep descriptor-field loads and real-data loads in clearly distinct TBAA
  categories;
- consider metadata for descriptor loads that are invariant in the loop region,
  but only where immutability is proven or guarded;
- avoid assigning overly broad pointer TBAA to real data accesses from
  pointer components;
- only add noalias-style facts when backed by Fortran semantics or runtime
  checks.

Do not rely on alias metadata as the primary fix. Address canonicalization is
the main issue.

## Verification Plan

### Rebuild commands

From the classic-flang repository, define paths to the sibling build and
install trees:

```sh
PROJECT_ROOT=$PWD/..
export LD_LIBRARY_PATH=$PROJECT_ROOT/install/lib/aarch64-unknown-linux-gnu:$PROJECT_ROOT/install/lib
FLANG=$PROJECT_ROOT/install/bin/flang
CLANGXX=$PROJECT_ROOT/install/bin/clang++
FLANG_BUILD_BIN=$PROJECT_ROOT/build-classic-flang/flang/bin
```

Generate Fortran IR/assembly:

```sh
mkdir -p /tmp/repro_fx_rawbase_f90
$FLANG -B $FLANG_BUILD_BIN -O3 -fopenmp -march=armv8.5-a+sve \
  -Mx,183,0x1000000 -S -emit-llvm \
  $PROJECT_ROOT/cube/repro_fx_descriptor.f90 \
  -o /tmp/repro_fx_rawbase_f90/repro_fx_descriptor.ll
$FLANG -B $FLANG_BUILD_BIN -O3 -fopenmp -march=armv8.5-a+sve \
  -Mx,183,0x1000000 -S \
  $PROJECT_ROOT/cube/repro_fx_descriptor.f90 \
  -o /tmp/repro_fx_rawbase_f90/repro_fx_descriptor.s
```

Generate C++ baseline:

```sh
mkdir -p /tmp/repro_fx_rawbase_cpp
$CLANGXX -O3 -fopenmp -march=armv8.5-a+sve -S -emit-llvm \
  $PROJECT_ROOT/cube/repro_fx_descriptor_cpp.cpp \
  -o /tmp/repro_fx_rawbase_cpp/repro_fx_descriptor_cpp.ll
$CLANGXX -O3 -fopenmp -march=armv8.5-a+sve -S \
  $PROJECT_ROOT/cube/repro_fx_descriptor_cpp.cpp \
  -o /tmp/repro_fx_rawbase_cpp/repro_fx_descriptor_cpp.s
```

### Quick checks

The Fortran vector body should remain contiguous SVE:

```text
ld1d
ld1d
fmul
fmul
st1d
st1d
```

For Solution 1, expect simpler address calculations around the vector
preheader and a clearer `outer_base + k` shape in IR. Descriptor loads may
remain; the check should focus on whether they are outside the vector body and
whether the inner address is canonical unit-stride.

For Solution 2, the fast path assembly should approach the C++ pattern:

```text
one pointer load for qmt(ivar)%pv$p
simple raw IDX arithmetic
no descriptor DIM_LMULT/LBASE loads in the hot vector body; runtime guard
loads may still appear in the guarded preheader
```

A future Solution 2 prototype may show two vector bodies in assembly, one for
guard success and one for fallback. That is expected for a guarded
address-level split rather than a hand-authored loop-region clone.

### Regression tests to add

Add tests under `test/llvm_ir_correct` or the closest existing directory.

Required cases:

1. Current `fx_loop_bad` style pointer component with `contiguous`.
2. Non-default lower bounds; must either compute correctly or use fallback.
3. Different shapes for different `qmt(ivar)%pv`; guarded fast path must not
   miscompile.
4. Non-contiguous pointer component; must not use raw-base fast path.
5. Pointer reassociation or descriptor mutation across a call; must not hoist
   unsafely.
6. OpenMP `collapse(4)` outlined region.
7. `fx_loop_flat`/plain array control case.

Useful FileCheck-style signals:

- no SVE gather/masked-gather for the inner loop;
- for Solution 1: clearer `outer_base + k` IR shape, without introducing
  descriptor loads into the vector body;
- for Solution 2 fast path: explicit layout guard and descriptor-light fast path;
- fallback still present when runtime guard is emitted.

## Expected Risks

The biggest correctness risk is assuming C++ layout from Fortran
`contiguous`. This is not valid in general.

Unsafe assumptions to avoid:

- `contiguous` implies lower bound is one;
- `contiguous` implies all component instances have the same shape;
- `qmt(ivar)%pv` descriptor fields are immutable without proof;
- pointer component data cannot alias other dummy arrays;
- a descriptor field load can always be hoisted out of an OpenMP outlined loop.

The safe path is:

1. Preserve descriptor semantics in Solution 1 canonicalization.
2. Use explicit runtime layout checks before raw C++-like fast path in Solution 2.

## Suggested Next Session Steps

1. Add regression coverage for `-Mx,183,0x2000000`: non-default lower bounds,
   different component shapes, non-contiguous pointer components, and OpenMP
   outlined loops.
2. Compile the larger `fct_cube_mod.f90` kernels with Solution 2 enabled and
   confirm which `q`/`qmoist`/`via` loops get a guard-success fast path.
3. Measure code size and runtime on the real Cube workload before considering
   any default behavior.
4. If per-reference guarded addresses are too large, prototype a higher-level
   loop-region versioning transform that emits one guard around the whole loop
   region instead of one guarded address temporary per reference.
