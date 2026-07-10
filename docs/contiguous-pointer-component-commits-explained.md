# cbf420d7、043ee782 代码导读

本文面向“刚开始看 Fortran 和编译器源码”的读者，解释下面两个
classic-flang commit：

- `cbf420d7`：`[flang] Preserve contiguous pointer component lowering`
- `043ee782`：`[flang2] Canonicalize contiguous pointer component raw bases`

这两个 commit 是评审后重写的一条连续提交链：

```text
b8c0bd9e
  -> cbf420d7
  -> 043ee782
```

历史上的 `cbf420d7` 前身是 `f827cd6f`，而 `6abbd567` 修正了其中
`ALLOCG`/`ALLOCATTRG` 的错误。重写后，这两部分连同评审修复和新增测试已经
squash 为 `cbf420d7`，因此现在没有独立的 `6abbd567` 提交。历史编号只在讲解
这个被 squash 的修正时保留。

它们解决的是同一类问题：Fortran 源码里有
`CONTIGUOUS POINTER` 成员，例如 `Var(ivar)%via(k,i,j,n)`。从 Fortran
语义看，`via` 的目标数组是连续的；但在 classic-flang 的 lowering 和
地址计算过程中，这个信息原来容易丢失，导致后端看见复杂的 descriptor
地址公式，进而生成 gather/scatter 风格或更重的地址计算。

本文按 commit 解释“为什么改、改了什么、关键代码每一行在做什么”，并穿插
Fortran 小例子和类 C 伪代码帮助理解。正文会明确区分真实代码与示意公式；
后者只用于解释，不应当拿来和源码逐字符对照。

## 一句话总结

`cbf420d7` 保存并消费“这个 pointer component 已知连续”的信息，包含
`ALLOCATTRG` 修正和 OpenMP private-copy 属性传播，主要解决 gather/scatter
问题；`043ee782` 在临时 XBIT 控制下保留 descriptor 语义，只把连续 pointer
component 的地址公式重排为更清楚的 `outer_base + first_subscript` 形状。

两个提交的职责不要混在一起：

| commit | 主要职责 | 是否需要新增的实验开关 |
| --- | --- | --- |
| `cbf420d7` | 传播连续性；保留 OpenMP private copy 属性；使用 `ALLOCATTRG`；识别 known-contiguous；简化通用 pointer 下标展开；修正并测试 pointer-storage TBAA | 不需要 |
| `043ee782` | 严格识别 pointer-component descriptor；对 `compute_sdsc_subscr` 做保守 raw-base canonicalization；用 `IL_CSEAR` 保留 adjusted base | 需要 `-Mx,183,0x1000000` |

## 先看目标 Fortran 形状

典型代码类似这样：

```fortran
type :: cell
  real, dimension(:,:,:,:), contiguous, pointer :: via
end type cell

type(cell), dimension(:), pointer :: Var

do n = gp%fms, gp%fme
  do j = gp%jcs, gp%jce
    do i = gp%ics, gp%ice
      do k = gp%kcs, gp%kce
        Var(ivar)%via(k,i,j,n) = 0.0
      end do
    end do
  end do
end do
```

新手要抓住三点：

1. `via` 是 derived type `cell` 的成员，类似 C/C++ 结构体里的字段。
2. `pointer` 表示 `via` 本身不直接内嵌数组数据，而是通过 descriptor 指向
   真实数据。
3. `contiguous` 表示 pointer target 必须是连续存储，内层 `k` 循环理论上
   应该可以变成连续 load/store。

Fortran 按列主序存储数组，最左边的下标变化最快。因此这里的第一维 `k` 是
unit-stride 维。从优化角度，编译器最希望把内层循环看成：

```text
outer_base = Var(ivar)%via 的数据基址 + 由 i/j/n 决定的字节偏移
addr(k) = outer_base + k * sizeof(real)
store 0.0 -> addr(k)
```

如果地址公式被 lowering 成：

```text
addr(k) = descriptor.base
        + (k - descriptor.lb1) * descriptor.stride1
        + (i - descriptor.lb2) * descriptor.stride2
        + (j - descriptor.lb3) * descriptor.stride3
        + (n - descriptor.lb4) * descriptor.stride4
```

后端虽然仍可能证明一部分，但难度明显变高。尤其当 `stride1`、`lb1` 等从
descriptor 里反复加载时，LLVM 很容易保守处理。

## 术语速查

| 名称 | 可以先这么理解 |
| --- | --- |
| symbol / `sptr` | 编译器符号表里的一个变量、成员、临时量等 |
| AST | 前端语法树节点，例如 `Var(ivar)%via(k,i,j,n)` |
| NME | classic-flang 用来描述“这个内存访问是什么”的名字结构 |
| ILI | classic-flang flang2 阶段的低层中间表示，接近机器地址计算 |
| descriptor / SDSC | Fortran 动态数组、pointer、allocatable 的元数据块 |
| MIDNUM | lowering 为某些对象建立的隐藏数据指针符号，例如 `pv$p` |
| CONTIGATTR | 符号带有 Fortran `CONTIGUOUS` 属性 |
| ALLOCATTR | 符号带有 Fortran `ALLOCATABLE` 属性 |
| XBIT | classic-flang 的实验/调试开关 |
| raw base | `subscr.base` 所代表的数据地址；Solution 1 会把外层维度偏移折进这里 |
| canonicalization | 把等价但复杂的表达式重写成更规则、更容易优化的形式 |
| `$p -> $o -> $sd` | flang2 中 pointer component 的隐藏数据指针、offset、descriptor member chain |
| `IL_CSEAR` | 地址类型的公共子表达式节点；这里用来保留 adjusted base 的 ILI 边界 |

## Fortran descriptor 的最小心智模型

Fortran 的 assumed-shape、pointer、allocatable array 通常需要 descriptor。
从语言概念上，可以先粗略想成：

```c
struct desc4 {
  float *base;
  long lb[4];
  long extent[4];
  long stride[4];
};
```

访问：

```fortran
a(k,i,j,n)
```

概念上大致变成：

```c
addr = desc.base
     + (k - desc.lb[0]) * desc.stride[0]
     + (i - desc.lb[1]) * desc.stride[1]
     + (j - desc.lb[2]) * desc.stride[2]
     + (n - desc.lb[3]) * desc.stride[3];
```

这不是 classic-flang 源码中字段和单位的精确布局。本文涉及的真实 lowering
主要使用以下量：

| classic-flang 名称 | 本文中的含义 |
| --- | --- |
| `subscr.base` | 数据基址 ILI |
| `subscr.offset` | 以“元素”为单位的线性下标 |
| `subscr.zbase` | 为 zero-based 计算准备的修正量 |
| `subscr.elmscz` | 一个元素对应的大小因子 |
| `DIM_LMULT(d)` | descriptor 中第 `d` 维的线性化乘数 |
| `DESC_HDR_LBASE` | descriptor 中折叠 lower-bound 语义的 local-base 修正 |

`finish_array()` 最终生成的地址可以用下面的示意公式理解：

```text
final_addr = subscr.base
           + (subscr.offset - subscr.zbase) * subscr.elmscz
```

`subscr.scale` 以及常量 `zbase` 的特殊折叠路径在此省略，但 Solution 1 保留了
这些既有约定。对于一个四维、第一维已知 unit-stride 的引用，线性下标大致是：

```text
first = k
outer = i * DIM_LMULT(1)
      + j * DIM_LMULT(2)
      + n * DIM_LMULT(3)
      + DESC_HDR_LBASE

subscr.offset = first + outer
```

对普通连续 Fortran 数组，第一维是 unit stride。也就是说，当 `k` 是最内层
循环变量时，`a(k, fixed_i, fixed_j, fixed_n)` 应该是连续访问。这两个 commit
的核心就是让 classic-flang 记住这个事实，并把它呈现成后端更容易理解的形式。

---

# commit cbf420d7

## 这个 commit 想解决什么

commit 标题是：

```text
[flang] Preserve contiguous pointer component lowering
```

直译是：在 lowering 过程中保留 contiguous pointer component 的信息。

这里的 “pointer component” 指：

```fortran
type :: t
  real, pointer, contiguous :: p(:,:,:,:)
end type
```

`p` 不是普通局部变量，而是 derived type 的成员。旧逻辑有两个问题：

1. 前端知道 `p` 是 `CONTIGUOUS`，但 lowering 到 descriptor、MIDNUM、
   NME、ILI 时，这个属性可能没有传到真正参与地址计算的符号上。
2. flang2 计算下标地址时，即使原始 Fortran 符号是连续的，也可能按“普通
   pointer”处理，继续读取 descriptor 里的 stride/offset。

这个 commit 的方向是保守的：只在能确认连续的符号或访问上，跳过一部分
pointer stride 扩展，让地址公式更干净。

## 涉及文件

主要改了这些文件：

```text
tools/flang1/flang1exe/lowersym.c
tools/flang1/flang1exe/semsym.c
tools/flang2/flang2exe/cgmain.cpp
tools/flang2/flang2exe/exp_ftn.cpp
test/llvm_ir_correct/contig_pointer_component_sve.f90
test/llvm_ir_correct/contig_pointer_firstprivate_sve.f90
```

可以先按阶段理解：

- `lowersym.c` 属于 flang1 lowering：把前端符号信息传播到 descriptor 等
  lowering 后的符号。
- `semsym.c` 负责构造 OpenMP private/firstprivate 符号副本；副本也必须保留
  `CONTIGATTR`。
- `exp_ftn.cpp` 属于 flang2 表达式展开：生成数组下标、指针、descriptor
  的低层地址计算。
- `cgmain.cpp` 影响 LLVM IR metadata，主要是 TBAA alias 信息。
- 测试文件用来保证生成的 LLVM IR 不再含有不希望出现的 gather intrinsic。

## lowersym.c：传播 CONTIGATTR

关键新增函数可以概括成：

```c
static void
lower_propagate_contigattr(int sptr)
{
  int ptr, sdsc;

  if (!CONTIGATTRG(sptr))
    return;

  ptr = MIDNUMG(sptr);
  if (ptr > NOSYM) {
    CONTIGATTRP(ptr, 1);
  }

  sdsc = SDSCG(sptr);
  if (sdsc > NOSYM && STYPEG(sdsc) != ST_PARAM) {
    SDSCS1P(sdsc, 1);
#ifdef SDSCCONTIGP
    SDSCCONTIGP(sdsc, 1);
#endif
  }
}
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `static void lower_propagate_contigattr(int sptr)` | 定义一个只在本文件使用的 helper。参数 `sptr` 是符号表下标。 |
| `int ptr, sdsc;` | 准备保存 MIDNUM 指针符号和 descriptor 符号。 |
| `if (!CONTIGATTRG(sptr))` | 读取符号 `sptr` 是否有 `CONTIGUOUS` 属性。`G` 后缀通常表示 getter。 |
| `return;` | 如果原始 Fortran 符号不是 contiguous，就什么都不做。这个 commit 只扩大“已知安全”的情况。 |
| `ptr = MIDNUMG(sptr);` | 取这个符号关联的 MIDNUM。可以理解为“实际数据指针”相关符号。 |
| `ptr > NOSYM` | MIDNUM 必须有效。 |
| `CONTIGATTRP(ptr, 1);` | 把 MIDNUM 也标成 contiguous。`P` 后缀通常表示 put/setter。 |
| `sdsc = SDSCG(sptr);` | 取这个符号关联的 descriptor。 |
| `sdsc > NOSYM && STYPEG(sdsc) != ST_PARAM` | descriptor 必须有效，并且不能是 parameter。 |
| `SDSCS1P(sdsc, 1);` | 标记 descriptor 的第一维 stride 是 1。这里的 `S1` 可以先理解成 stride-one。 |
| `#ifdef SDSCCONTIGP` | 只有当前构建里有这个 setter 时才编译下面一行。 |
| `SDSCCONTIGP(sdsc, 1);` | 标记 descriptor 整体对应 contiguous 数组。 |

注意真实代码只在 `sdsc` 分支检查 `ST_PARAM`，`ptr` 分支没有这个检查。把
`STYPEG(ptr) != ST_PARAM` 写进代码块虽然看起来更“防御性”，却不是
`cbf420d7` 的真实改动，阅读 commit 时应当以原代码为准。

为什么这段重要？

Fortran 源码里的属性最初挂在“语义符号”上，但后端地址计算未必直接看这个
语义符号。它可能看 MIDNUM、descriptor 符号或者某个 lowering 产生的临时
符号。因此如果只给原始符号设置 `CONTIGATTR`，后面阶段还是可能“看不见”。

可以类比成：

```text
用户说：via 是 contiguous
前端符号 via 知道了
但后端实际拿着 via$desc / via$ptr 做地址计算
所以 via$desc / via$ptr 也要带上这个信息
```

## lowersym.c：在哪里调用 helper

这个 helper 被放进 descriptor 创建流程，大致形状是：

```c
static void
lower_make_all_descriptors(void)
{
  for (sptr = stb.firstusym; sptr < stb.stg_avail; ++sptr) {
    ...
    switch (STYPEG(sptr)) {
      ...
    }

    lower_propagate_contigattr(sptr);
  }
}
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `lower_make_all_descriptors(void)` | 处理所有需要 descriptor 的符号。 |
| `for (sptr = ... )` | 遍历符号表中的用户符号。 |
| `switch (STYPEG(sptr))` | 根据符号类型决定如何创建或补全 descriptor。 |
| `lower_propagate_contigattr(sptr);` | descriptor/MIDNUM 处理完之后，把 contiguous 属性补传过去。 |

为什么放在这里？

因为 descriptor/MIDNUM 可能要先存在，helper 才有东西可以标记。如果太早调用，
`SDSCG(sptr)` 或 `MIDNUMG(sptr)` 可能还是空的。

## semsym.c：OpenMP private copy 也要保留属性

OpenMP `PRIVATE` 和 `FIRSTPRIVATE` 会为原变量创建一个新 symbol。相关代码在
`decl_private_sym()` 中复制 pointer/allocatable 属性：

```c
ALLOCP(new, ALLOCG(sptr));
POINTERP(new, POINTERG(sptr));
ALLOCATTRP(new, ALLOCATTRG(sptr));
CONTIGATTRP(new, CONTIGATTRG(sptr));
```

逐行理解：

| 代码 | 解释 |
| --- | --- |
| `ALLOCP` | 复制旧的内部 allocation 状态。 |
| `POINTERP` | 新 symbol 仍是 pointer。 |
| `ALLOCATTRP` | 保留 Fortran `ALLOCATABLE` 声明属性。 |
| `CONTIGATTRP` | 保留 Fortran `CONTIGUOUS` 声明属性；这是评审后补上的关键一行。 |

如果最后一行缺失，普通作用域中的 `p(:)` 可以被识别为连续，但 OpenMP outlined
函数拿到的是 private copy，flang2 会把它重新当成一般 pointer。带
`!DIR$ IVDEP` 的 SVE 小例子因此会从连续 `load <vscale ...>` 退回
`llvm.masked.gather`。

新增的 `contig_pointer_firstprivate_sve.f90` 还使用了 bounds remapping：

```fortran
p(-3:) => a
!$omp parallel do firstprivate(p)
do i = -3, n - 4
  b(i + 4) = p(i)
end do
```

这同时验证 private symbol 的 `CONTIGATTR` 和 pointer lower bound 语义没有丢失。

## exp_ftn.cpp：从 NME 找回数组符号

commit 增加了一个 helper，真实代码形状是：

```c
static SPTR
array_sym_from_nme(int nme)
{
  while (nme > 0 && (unsigned)nme < nmeb.stg_avail) {
    NT_KIND kind = nmeb.stg_base[nme].type;

    if (kind == NT_VAR || kind == NT_MEM)
      return nmeb.stg_base[nme].sym;
    nme = nmeb.stg_base[nme].nm;
  }

  return SPTR_NULL;
}
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `static SPTR array_sym_from_nme(int nme)` | 定义 helper：输入一个 NME 编号，尝试返回它对应的 symbol。 |
| `nme > 0 && (unsigned)nme < nmeb.stg_avail` | 只访问有效 NME 下标；显式转换同时避免 debug 构建中的 signed/unsigned 警告。 |
| `NT_KIND kind = ...` | 读取当前 NME 节点类型。 |
| `kind == NT_VAR || kind == NT_MEM` | 找到变量或成员节点时停止。 |
| `return ...sym` | 返回这个 NME 节点记录的 symbol。 |
| `nme = ...nm` | 否则进入下一层 NME。数组、下标、成员访问经常是一层包一层的结构。 |
| `return SPTR_NULL;` | 如果整条链都没有合适节点，就保守返回空。 |

为什么要有它？

在 flang2 中，很多地方手上拿到的不是 Fortran AST，而是 NME 或 ILI。
要判断“这个数组是不是 known contiguous”，就需要从 NME 逆向找到 symbol。

一个简化例子：

```text
Fortran: Var(ivar)%via(k,i,j,n)
AST:     语法树形式
NME:     描述这是哪个内存对象
symbol:  via 或 via 相关 descriptor/data pointer
```

`array_sym_from_nme` 就是在 NME 这层尽量找回 symbol。

## exp_ftn.cpp：判断符号是否已知连续

`cbf420d7` 里新增的判定核心是：

```c
static bool
is_known_contiguous_symbol(SPTR sptr)
{
  if (sptr <= NOSYM)
    return false;

  /* An ALLOCATABLE object is always contiguous. Use ALLOCATTR (the declared
   * ALLOCATABLE attribute, propagated from the front end) rather than the
   * ALLOC flag, which is not imported into flang2 and would never be set here.
   */
  if (ALLOCATTRG(sptr) || CONTIGATTRG(sptr))
    return true;

#ifdef REVMIDLNKG
  sptr = (SPTR)REVMIDLNKG(sptr);
  if (sptr > NOSYM && (ALLOCATTRG(sptr) || CONTIGATTRG(sptr)))
    return true;
#endif

  return false;
}
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `static bool is_known_contiguous_symbol(SPTR sptr)` | 判断某个符号是否能被认为是连续数组。 |
| `if (sptr <= NOSYM)` | 无效符号直接不是。 |
| `if (ALLOCATTRG(sptr) || CONTIGATTRG(sptr))` | allocatable 或显式 contiguous 都提供已知连续的语义证据。 |
| `return true;` | 命中就返回 true。 |
| `#ifdef REVMIDLNKG` | 只有支持反查 MIDNUM link 的构建才编译下面这段。 |
| `sptr = (SPTR)REVMIDLNKG(sptr);` | 如果当前符号是 lowering 后的 MIDNUM，尝试反查回原始符号。 |
| `if (sptr > NOSYM && ...)` | 反查符号有效时，再执行同一 `ALLOCATTRG/CONTIGATTRG` 判断。 |
| `return false;` | 两条路径都没有证据，保守返回 false。 |

历史版本先使用了 `ALLOCG`，随后由 `6abbd567` 修成 `ALLOCATTRG`；重写历史时
该修正已 squash 进 `cbf420d7`，因此当前提交从一开始就是上面的正确版本。

为什么代码想把 allocatable 算作连续？

Fortran 的 allocatable array 本身有更强的存储语义，通常可以被当作连续目标。
而 pointer 不一定连续，除非它声明了 `CONTIGUOUS`。

## exp_ftn.cpp：判断一个引用是否已知连续

另一个 helper 是：

```c
static bool
is_known_contiguous_ref(SPTR sptr, SPTR sdsc)
{
  if (is_known_contiguous_symbol(sptr))
    return true;

#ifdef SDSCCONTIGG
  if (sdsc > NOSYM && SDSCCONTIGG(sdsc))
    return true;
#endif

  return false;
}
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `static bool is_known_contiguous_ref(SPTR sptr, SPTR sdsc)` | 判断一次数组引用是否已知连续。输入是数组符号和 descriptor 符号。 |
| `if (is_known_contiguous_symbol(sptr))` | 先看数组 symbol 自己是否 allocatable 或 contiguous。 |
| `return true;` | symbol 已经能证明连续。 |
| `#ifdef SDSCCONTIGG` | 只有定义了 descriptor-contiguous getter 时才编译下面判断。 |
| `if (sdsc > NOSYM && SDSCCONTIGG(sdsc))` | 如果 descriptor 有效并且 descriptor 自己被标记成 contiguous。 |
| `return true;` | descriptor 也能证明这次引用连续。 |
| `return false;` | symbol 和 descriptor 都没有证据时，保守认为不是 known contiguous。 |

这段体现了一个编译器工程里很常见的思路：同一个语义事实可能挂在不同数据
结构上。这里既看数组 symbol，也看 descriptor；两边都找不到证据才返回 false。

## exp_ftn.cpp：known_contig 实际改变了哪三处地址计算

`cbf420d7` 在 `compute_sdsc_subscr` 和 `create_sdsc_subscr` 这类函数里加入了
类似变量：

```c
known_contig = is_known_contiguous_ref(arraysym, sdsc);
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `bool known_contig` | 本次数组引用是否已知连续。 |
| `is_known_contiguous_ref(arraysym, sdsc)` | 结合数组 symbol 和 descriptor symbol 做判定。 |

`known_contig` 不是一个只供日志查看的标记。它在
`compute_sdsc_subscr()` 和 `create_sdsc_subscr()` 两条路径中实际改变三类
决策。

第一处是第一维的处理：

```c
if (!SDSCS1G(sdsc) && !known_contig) {
  ili1 = offset;
  fi = 0;
} else {
  ili1 = subscr.sub[0];
  fi = 1;
}
```

这里的 `fi` 是后续维度循环的起始下标：

| 代码 | 解释 |
| --- | --- |
| `!SDSCS1G(sdsc) && !known_contig` | descriptor 没标第一维 stride-one，而且也没有其他连续性证据时，从第 0 维走通用公式。 |
| `ili1 = subscr.sub[0]` | 已知第一维连续时，第一维下标可以直接成为初始线性下标。 |
| `fi = 1` | 后续循环从第二维开始，因此不再读取、相乘第 0 维的 `DIM_LMULT`。 |

第二处是 pointer section 的额外 stride/offset 展开：

```c
if (ptrexpand && !known_contig) {
  ... load DIM_SSTRIDE ...
  ... load DIM_SOFFSET ...
}

... load DIM_LMULT ...
```

`known_contig` 为真时不再读取每一维的 `DIM_SSTRIDE` 和 `DIM_SOFFSET`。但是
第二维及后续维度的 `DIM_LMULT` 仍然读取；`DESC_HDR_LBASE` 也仍然读取。

第三处是元素间隔：

```c
if (!SDSCS1G(sdsc) && !known_contig && !XBIT(28, 0x20)) {
  ... possibly load DESC_HDR_BYTE_LEN ...
}
```

一般 pointer 可能不连续，所以相邻逻辑元素之间的字节距离要从 descriptor 的
`DESC_HDR_BYTE_LEN` 获取。known-contiguous 引用可以继续使用由元素类型得到的
`subscr.elmscz`。

三个效果合在一起：

| 项目 | 一般 pointer 路径 | known-contiguous 路径 |
| --- | --- | --- |
| 第一维 | 可能读取并乘 `DIM_LMULT(0)` | 直接使用第一维下标 |
| section 信息 | `ptrexpand` 时读取 `DIM_SSTRIDE/SOFFSET` | 不读取这两类字段 |
| 后续维乘数 | 读取 `DIM_LMULT(1..rank-1)` | 仍然读取 |
| local base | 读取 `DESC_HDR_LBASE` | 仍然读取 |
| 元素间隔 | 必要时读取 `DESC_HDR_BYTE_LEN` | 使用元素类型大小 |

旧思路更像：

```text
只要是 pointer，就按一般 pointer 公式计算
```

新思路变成：

```text
如果是 known contiguous pointer，就按更简单的连续数组公式处理
否则仍按一般 pointer 公式处理
```

这不会改变语义，因为只有在 symbol 或 descriptor 已经提供连续性证据时才简化。
同时，这里没有 `XBIT(49, 0x100)` 这个新条件；`cbf420d7` 的改动是直接把
`known_contig` 接入已有控制流。

## exp_ftn.cpp：add_ptr_subscript 里的保护

`compute_sdsc_subscr()` 把 `known_contig` 作为新增参数传给
`add_ptr_subscript()`。真实核心条件是：

```c
if (ptrexpand && !known_contig) {
  if (!XBIT(58, 0x40000000)) {
    ... load DIM_SSTRIDE ...
    ... load DIM_SOFFSET ...
  }
}
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `ptrexpand` | 既有逻辑已经判断当前 pointer 需要 section stride/offset 展开。 |
| `!known_contig` | 只有“不知道连续”时才保留最通用的 descriptor stride 公式。 |
| `XBIT(58, 0x40000000)` | 既有开关决定 section stride/offset 的具体公式；它不是这次新增的开关。 |

为什么这影响汇编？

如果不能证明连续，内层循环地址可能包含：

```text
load section_stride1 from descriptor
mul k, section_stride1
add base, ...
```

如果跳过，对第一维连续访问更可能长成：

```text
base + k * element_size
```

后者更容易生成普通连续向量 load/store。

## cgmain.cpp：准确理解 pointer storage 的 TBAA 改动

`cbf420d7` 还改了 `cgmain.cpp`，增加了和 pointer storage 相关的 helper。
TBAA 是 LLVM 的 type based alias analysis 元数据，用于告诉后端“哪些内存
访问可能互相别名”。

这里最容易误读。它处理的是“从 derived-type member 中读取一个 pointer
值”这一存储访问，而不是直接证明 pointer 指向的 `real` 元素不别名。

第一个 helper 的真实代码是：

```c++
static bool
isPointerSymbol(int sym)
{
  if (sym <= NOSYM || sym >= stb.stg_avail)
    return false;

  if (DTYPEG(sym) && DTY(DTYPEG(sym)) == TY_PTR)
    return true;
#if defined(POINTERG)
  if (POINTERG(sym))
    return true;
#endif
#if defined(ALLOCATTRG)
  if (ALLOCATTRG(sym))
    return true;
#endif

  return false;
}
```

| 条件 | 含义 |
| --- | --- |
| `sym <= NOSYM || sym >= stb.stg_avail` | 先排除越界或无效符号。 |
| `DTY(DTYPEG(sym)) == TY_PTR` | 符号的数据类型本身是内部 pointer 类型。 |
| `POINTERG(sym)` | 符号带 Fortran pointer 标志。 |
| `ALLOCATTRG(sym)` | 符号带前端导入的 Fortran `ALLOCATABLE` 属性。这里没有 `IS_PROC_PTRG` 判断。 |

另一个 helper 大致是：

```c++
static bool
isKnownSafePointerStorageSymbol(int sym)
{
  if (!isPointerSymbol(sym))
    return false;

  if (NOCONFLICTG(sym) || CCSYMG(sym))
    return true;
#if defined(PTRSAFEG)
  if (PTRSAFEG(sym))
    return true;
#endif
#if defined(CONTIGATTRG)
  if (CONTIGATTRG(sym))
    return true;
#endif
#if defined(ALLOCATTRG)
  if (ALLOCATTRG(sym))
    return true;
#endif

  return false;
}
```

这个 helper 要求符号先是 pointer，再要求至少有一种“可安全区分该 pointer
storage”的证据：

| 条件 | 含义 |
| --- | --- |
| `NOCONFLICTG(sym) || CCSYMG(sym)` | 符号已知无冲突，或是编译器生成符号。 |
| `PTRSAFEG(sym)` | pointer storage 已被标为安全。 |
| `CONTIGATTRG(sym)` | hidden pointer 保留了 `CONTIGUOUS` 属性。 |
| `ALLOCATTRG(sym)` | 符号带前端导入的 `ALLOCATABLE` 属性。 |

它不通过 `REVMIDLNKG` 反查原始符号。

还有一个访问级 helper：

```c++
static bool
isKnownSafePointerStorageAccess(int nme, int baseSym, LL_Type *accessTy)
{
  if (!accessTy || accessTy->data_type != LL_PTR)
    return false;
  if (isPointerSymbol(baseSym))
    return false;

  for (; nme != 0;) {
    switch (NME_TYPE(nme)) {
    default:
      return false;
    case NT_IND:
      return false;
    case NT_MEM:
      if (isKnownSafePointerStorageSymbol(NME_SYM(nme)))
        return true;
      nme = NME_NM(nme);
      break;
    case NT_ARR:
    case NT_SAFE:
      nme = NME_NM(nme);
      break;
    }
  }
  return false;
}
```

逐层看这个访问级 helper：

| 检查 | 为什么需要 |
| --- | --- |
| `accessTy->data_type == LL_PTR` | 当前 load/store 的值必须真的是 pointer；读取 `real` 数据不命中。 |
| `!isPointerSymbol(baseSym)` | 外层 base 应是承载 member 的对象，而不是另一条 pointer 基址。 |
| `NT_IND -> false` | 一旦 NME 链经过间接解引用，就不做这个特殊 TBAA 放宽。 |
| `NT_MEM` | 在成员节点上查找安全的 pointer storage symbol。 |
| `NT_ARR/NT_SAFE` | 这两种包装节点可以继续向内追溯。 |

用 `qmt(ivar)%pv(i,j)` 来区分两类访问：

```text
读取 qmt(ivar)%pv$p 这个隐藏 pointer 值：
  accessTy == LL_PTR
  NME 链能走到 pv$p 的 NT_MEM
  可能命中这个 TBAA 特例

通过 pv$p 读取真正的 real(8) 元素：
  accessTy 是浮点类型，或者 NME 已经过 NT_IND
  不命中这个 TBAA 特例
```

最后，`locset_to_tbaa_info()` 新增 `accessTy` 参数，并把原来的判断：

```c++
if ((NME_SYM(nme) != bsym) && assumeWillAlias(nme))
  return omniPtr;
```

改成：

```c++
if ((NME_SYM(nme) != bsym) && assumeWillAlias(nme) &&
    !isKnownSafePointerStorageAccess(nme, bsym, accessTy))
  return omniPtr;
```

因此，已知安全的 pointer-valued member storage 不再仅仅因为
`assumeWillAlias()` 为真就退回最宽泛的 `omniPtr` TBAA。这个改动可能帮助 LLVM
区分 descriptor/pointer 字段访问，但它没有给 pointer target 的数据访问凭空
添加 `noalias` 承诺。

## cbf420d7 的测试意图

新增测试 `contig_pointer_component_sve.f90` 关注 SVE LLVM IR。测试中的成员是
二维 `real(8), pointer, contiguous :: pv(:, :)`，内层计算是：

```fortran
b(i) = a(i) / qmt(ivar)%pv(i, j)
```

它现在同时覆盖三条路径：

```text
contiguous pointer component：没有 masked gather，有连续 load 和 fdiv
allocatable dummy：没有 masked gather，有连续 load
普通 non-contiguous pointer：仍然生成 masked gather
```

测试还检查 pointer member load 的 TBAA：metadata 必须先引用一个独立的
`tN.xxx` 节点，而不是直接退回 `unlimited ptr`。这让 TBAA 修改有自己的正面
断言；普通 non-contiguous pointer 则提供负面对照。

另一个测试 `contig_pointer_firstprivate_sve.f90` 专门保护
`decl_private_sym()` 的修改：带 bounds remapping 的 `FIRSTPRIVATE(p)` outlined
函数必须继续生成连续 SVE load，而不是 masked gather。

对于新手，可以不急着看所有 `CHECK` 行，只抓住测试动机：

```text
type 包含 contiguous pointer array
循环访问第一维
检查 LLVM IR 里出现连续 vector load，并且不出现 masked gather
```

## cbf420d7 的效果小结

这个 commit 做了五件相互配合的事：

1. flang1 lowering 阶段把 `CONTIGUOUS` 属性传播到 MIDNUM 和 descriptor。
2. OpenMP private/firstprivate symbol copy 保留 `CONTIGATTR`。
3. flang2 地址计算阶段用 `ALLOCATTRG` 和 `CONTIGATTRG` 识别 known contiguous ref。
4. 对 known contiguous pointer，避免第一维 multiplier、section
   stride/offset 和 pointer byte-length 的一部分通用展开。
5. 对已知安全的 pointer-valued member storage，避免过早退回最宽泛的 TBAA。

结果是：descriptor 地址公式更简单，LLVM 更容易生成连续向量访问。

---

# cbf420d7 中 squash 的 ALLOCATTR 修正

## 这个 commit 想解决什么

这个修正历史上曾是独立 commit `6abbd567`，标题是：

```text
[flang] Use ALLOCATTR instead of ALLOC for contiguity check
```

重写历史后，它已经属于 `cbf420d7`，这里单独讲只是为了说明为什么 getter
必须选择 `ALLOCATTRG`。

`cbf420d7` 里判断 allocatable 使用了：

```c
ALLOCG(sptr)
```

但这里真正应该问的是：

```c
ALLOCATTRG(sptr)
```

## ALLOCG 和 ALLOCATTRG 的区别

对新手来说，可以先这么区分：

| 名称 | 粗略含义 |
| --- | --- |
| `ALLOCATTRG(sptr)` | 前端传播进来的、源码声明层面的 Fortran `ALLOCATABLE` 属性 |
| `ALLOCG(sptr)` | classic-flang 的内部 `ALLOC` 标志；它不会被导入这里的 flang2 符号，因此在这个判断点不会置位 |

我们在这里想判断的是：

```text
Fortran 源码声明里，它是不是 allocatable？
```

所以应该使用 `ALLOCATTRG`。

## 具体改动

真实 diff 只改了 `is_known_contiguous_symbol()` 中两个 getter。修改前的核心是：

```c
if (ALLOCG(sptr) || CONTIGATTRG(sptr))
  return true;
#ifdef REVMIDLNKG
sptr = (SPTR)REVMIDLNKG(sptr);
if (sptr > NOSYM && (ALLOCG(sptr) || CONTIGATTRG(sptr)))
  return true;
#endif
return false;
```

修改后：

```c
if (ALLOCATTRG(sptr) || CONTIGATTRG(sptr))
  return true;
#ifdef REVMIDLNKG
sptr = (SPTR)REVMIDLNKG(sptr);
if (sptr > NOSYM && (ALLOCATTRG(sptr) || CONTIGATTRG(sptr)))
  return true;
#endif
return false;
```

逐行解释修改后版本：

| 代码 | 解释 |
| --- | --- |
| `if (ALLOCATTRG(sptr) || CONTIGATTRG(sptr))` | 如果符号是 allocatable，或显式 contiguous，就认为已知连续。 |
| `return true;` | 当前符号自己已经足够证明连续。 |
| `sptr = REVMIDLNKG(sptr);` | 当前符号可能是 MIDNUM，反查原始符号。 |
| 第二个 `if (...)` | 反查符号如果是 allocatable 或 contiguous，也认为连续。 |
| 函数末尾的 `return false` | 两条路径都没有语义证据时保持保守。 |

## 这个修正为什么重要

假设 Fortran 里有：

```fortran
real, allocatable :: a(:,:,:,:)
```

编译器应该能把 `a(k,i,j,n)` 看成连续数组访问。因为 `ALLOC` 标志不会导入
flang2，在这个位置使用 `ALLOCG` 不是“偶尔漏判”，而是不能依靠它识别前端的
`ALLOCATABLE` 声明。改成 `ALLOCATTRG` 后，当前符号和由 `REVMIDLNKG` 找回的
原始符号都能使用正确属性。

这个修正不是新增一套优化，而是修复 known-contiguous recognizer 的一个
确定性错误。评审后还把 `cgmain.cpp` 新增 helper 中同类的 `ALLOCG` 检查改成
`ALLOCATTRG`。这仍不是把代码库中所有 `ALLOCG` 全局替换掉；只修改 flang2
需要读取“源码声明了 ALLOCATABLE”这一语义事实的位置。

---

# commit 043ee782

## 这个 commit 想解决什么

commit 标题是：

```text
[flang2] Canonicalize contiguous pointer component raw bases
```

它对应我们之前讨论里的 Solution 1。

`cbf420d7` 已经能让编译器知道“这个 pointer component 是连续的”，
并跳过部分通用 pointer stride 扩展。但还有一个问题：对 derived type
component 访问，例如：

```fortran
Var(ivar)%via(k,i,j,n)
```

其 descriptor-derived 线性下标仍然把第一维 `k` 和外层维度 `i/j/n` 放在同一
个 `subscr.offset` 表达式里。随后 `finish_array()` 再统一完成 `zbase` 修正和
元素大小缩放，后端未必能得到最理想的 `outer_base + k` 形状。

`043ee782` 做的是：在确认是 contiguous pointer component 后，保守地重排
raw base 地址公式，让它更规则。注意它不跳过 `DIM_LMULT` 或
`DESC_HDR_LBASE` 读取，也不假设不同 component instance 具有相同 shape；它
仍然保留 descriptor 语义，只改变等价表达式的组织方式。

## 新增文档

commit 添加了：

```text
docs/known-contiguous-pointer-component-raw-base.md
```

这份文档记录了问题、方案、保护条件和后续 Solution 2 的方向。

对新手来说，它说明一个重点：

```text
Solution 1 不是删除 descriptor 读取，
而是在 known-contiguous pointer component 场景下重排 raw-base 公式。
```

## 新增 XBIT

代码里新增了一个临时开关：

```c
#define XBIT_CONTIG_MEMBER_RAW_BASE XBIT(183, 0x1000000)
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `#define` | 定义一个宏，后面可以用短名字引用。 |
| `XBIT_CONTIG_MEMBER_RAW_BASE` | 这个名字表示“连续成员 pointer raw base canonicalization”。 |
| `XBIT(183, 0x1000000)` | classic-flang 的实验开关位。使用 `-Mx,183,0x1000000` 才会启用。 |

为什么用 XBIT？

因为这是比较敏感的优化。用 XBIT 可以：

1. 默认不改变所有用户的编译行为。
2. 方便 A/B 测试性能和正确性。
3. 如果发现回归，可以快速关闭。

这个 XBIT 只控制 `043ee782` 的 raw-base canonicalization。即使不开它，
`cbf420d7` 的 `CONTIGATTR` 传播和 known-contiguous 简化仍然生效。

## 识别 deferred character element

新增 helper：

```c
static bool
is_deferred_char_element(DTYPE eldt)
{
  return eldt == DT_DEFERCHAR || eldt == DT_DEFERNCHAR;
}
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `static bool is_deferred_char_element(DTYPE eldt)` | 输入元素类型 `eldt`，判断元素是否是 deferred-length character。 |
| `return eldt == DT_DEFERCHAR || eldt == DT_DEFERNCHAR;` | 普通 deferred character 和 national character 都排除。 |

为什么要排除它？

deferred-length character 的元素大小需要从运行时信息获得，地址计算更复杂。
Solution 1 明确排除 `DT_DEFERCHAR` 和 `DT_DEFERNCHAR`。这里不能反推成“只接受
数值类型”；代码写出的精确限制只是排除这两种 deferred character 元素类型。

## 严格识别直接可见的 pointer-component owner

如果原始 owner symbol 在 flang2 中可见，helper 要求所有证据都精确匹配：

```c
static bool
is_contiguous_pointer_component_owner(SPTR sptr, SPTR sdsc)
{
  if (sptr <= NOSYM || STYPEG(sptr) != ST_MEMBER || !POINTERG(sptr) ||
      !CONTIGATTRG(sptr) || ALLOCATTRG(sptr) || CLASSG(sptr))
    return false;

  return SDSCG(sptr) == sdsc;
}
```

| 检查 | 含义 |
| --- | --- |
| `ST_MEMBER` | 必须是 derived type 成员，不接受普通 pointer 变量。 |
| `POINTERG` 和 `CONTIGATTRG` | 必须同时是 pointer 和显式 contiguous。 |
| `!ALLOCATTRG` | allocatable component 不混入第一版 pointer-only 优化。 |
| `!CLASSG` | 排除 polymorphic/class 语义。 |
| `SDSCG(sptr) == sdsc` | 不再接受“没有 SDSC 也算匹配”；owner 必须精确拥有当前 descriptor。 |

最后一条是评审后的重要收紧。旧版本写成“只有 `SDSCG > 0` 时才检查是否相等”，
会让 `SDSCG == 0` 的无关 hidden symbol 通过。

## 验证 flang2 导入的 `$p -> $o -> $sd` 链

实际的 pointer component owner 通常不会作为 owner symbol 导入 flang2。后端看见
的是三个 `ST_MEMBER` hidden symbol：数据指针 `$p`、offset `$o` 和 descriptor
`$sd`。`upper.cpp` 已把结构约定记录为：

```text
$p -> $o -> $sd
```

新 recognizer 不靠字符串后缀猜测，而是验证 symbol link 和两个反向
`MIDNUM`：

```c
static bool
is_contiguous_pointer_component_data_member(SPTR sptr, SPTR sdsc)
{
  SPTR offset;

  if (sptr <= NOSYM || STYPEG(sptr) != ST_MEMBER || !DTYPEG(sptr) ||
      DTY(DTYPEG(sptr)) != TY_PTR || !CONTIGATTRG(sptr) ||
      ALLOCATTRG(sptr) || CLASSG(sptr))
    return false;

  offset = (SPTR)SYMLKG(sptr);
  if (offset <= NOSYM || STYPEG(offset) != ST_MEMBER ||
      MIDNUMG(offset) != sptr)
    return false;

  return SYMLKG(offset) == sdsc && MIDNUMG(sdsc) == offset;
}
```

逐段解释：

| 代码 | 解释 |
| --- | --- |
| `DTY(DTYPEG(sptr)) == TY_PTR` | 当前 hidden member 的值确实是地址。 |
| `CONTIGATTRG` | `cbf420d7` 已把 `CONTIGUOUS` 传播到 `$p`。 |
| `offset = SYMLKG(sptr)` | 沿 member chain 从 `$p` 走到 `$o`。 |
| `MIDNUMG(offset) == sptr` | `$o` 必须反向指回同一个 `$p`。 |
| `SYMLKG(offset) == sdsc` | `$o` 的下一个 member 必须正好是当前 `$sd`。 |
| `MIDNUMG(sdsc) == offset` | `$sd` 还必须反向指回 `$o`。 |

因此，一个仅仅带 `CONTIGATTR`、但和当前 descriptor 没有结构关系的 hidden
symbol 不会再被接受。

`contiguous_pointer_component_symbol()` 依次尝试三种可靠表示：直接 owner、
`REVMIDLNKG` 找回的 owner、经过完整校验的 hidden `$p` chain。三种都失败才返回
`SPTR_NULL`。

## 识别 known contiguous member pointer ref

新增 helper 是：

```c
static bool
is_known_contig_member_pointer_ref(SPTR arraysym, SPTR sdsc, ADSC *adp,
                                   DTYPE eldt)
{
  SPTR component;

  if (sdsc <= NOSYM || STYPEG(sdsc) != ST_MEMBER || CLASSG(sdsc))
    return false;

  if (!adp || AD_SDSC(adp) != sdsc)
    return false;

  if (is_deferred_char_element(eldt))
    return false;

  component = contiguous_pointer_component_symbol(arraysym, sdsc);
  if (component <= NOSYM)
    return false;

  return is_known_contiguous_ref(component, sdsc);
}
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `is_known_contig_member_pointer_ref` | 总入口：判断当前引用是否能应用 Solution 1。 |
| `SPTR arraysym` | 当前数组引用对应的 symbol。 |
| `SPTR sdsc` | 当前数组 descriptor symbol。 |
| `ADSC *adp` | 数组 descriptor 的编译器内部结构。 |
| `DTYPE eldt` | 数组元素类型。 |
| `sdsc <= NOSYM` | descriptor 无效时不处理。 |
| `STYPEG(sdsc) != ST_MEMBER` | descriptor 本身必须是 member descriptor。 |
| `CLASSG(sdsc)` | class 相关 descriptor 被排除，避免多态/类语义带来的复杂性。 |
| `!adp || AD_SDSC(adp) != sdsc` | `adp` 不能为空，而且必须精确记录当前 descriptor。 |
| `is_deferred_char_element(eldt)` | deferred character 元素不处理。 |
| `contiguous_pointer_component_symbol(...)` | 只接受精确 owner 或通过完整 link/MIDNUM 校验的 hidden chain。 |
| `is_known_contiguous_ref(component, sdsc)` | 结构归属成立后，还必须有 known-contiguous 语义证据。 |

这个 helper 是 Solution 1 的 recognizer。它的准入逻辑可压缩成下面这张表：

| 必须满足 | 被拒绝的典型情况 |
| --- | --- |
| `sdsc` 有效、是 `ST_MEMBER`、不是 `CLASS` | 普通数组 descriptor、多态/class descriptor |
| `adp` 存在且 `AD_SDSC(adp)` 与 `sdsc` 一致 | 缺少数组类型信息，或 descriptor 不匹配 |
| 元素不是 deferred character | `DT_DEFERCHAR`、`DT_DEFERNCHAR` |
| `is_known_contiguous_ref(...)` 为真 | 普通非连续 pointer component |
| owner 的 `SDSC` 精确匹配，或 `$p -> $o -> $sd` 双向链完整 | 只能看到无关 hidden symbol，或 descriptor 归属不匹配 |

注意 known-contiguous 只是必要条件，不是充分条件。普通 allocatable array 即使
是 known-contiguous，也不会仅凭这一点进入 `043ee782`；recognizer 还要求当前
对象确实属于 member pointer 这条 lowering 路径。

## debug helper

commit 只保留一个成功路径 debug bit：

```c
#define DBG_CONTIG_MEMBER_PTR 0x8000
```

使用下面的选项可以输出成功 canonicalization 记录：

```sh
-Mq,0,1 -Mq,49,0x8000
```

trace 在 `subscr.base`、`subscr.offset` 和 `subscr.zbase` 已经修改之后才调用，
所以日志中的 `canonicalized` 表示变换确实执行，而不是仅仅发现了候选。它的
作用不是改变 ILI，可以理解成：

```text
编译器内部 printf，帮助确认某个数组访问是否走到了 Solution 1 路径。
```

对新手来说，读这类代码时可以先问：

```text
它是否只打印日志？
是否影响条件判断？
是否改变 ILI？
```

这个 debug helper 只打印；真正改变 ILI 的是后面的
`canonicalize_contig_member_raw_base()`。

## 判断是否使用 canonicalization

新增 helper：

```c
static bool
use_contig_member_raw_base_canonicalization(SPTR arraysym, SPTR sdsc,
                                            ADSC *adp, DTYPE eldt,
                                            bool known_contig)
{
  return XBIT_CONTIG_MEMBER_RAW_BASE && known_contig &&
         is_known_contig_member_pointer_ref(arraysym, sdsc, adp, eldt);
}
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `use_contig_member_raw_base_canonicalization` | 语义更清楚的包装函数。 |
| `XBIT_CONTIG_MEMBER_RAW_BASE` | 必须打开实验开关。 |
| `known_contig` | 必须已经通过 `cbf420d7` 中的 known-contiguous 判断。 |
| `is_known_contig_member_pointer_ref(...)` | 必须进一步确认这是可处理的 contiguous member pointer 引用。 |

recognizer 内部也会再次调用 `is_known_contiguous_ref()`，所以当前代码对连续性做
了两层检查。外层参数让调用点清楚表达依赖，内层检查则保证 recognizer 自己被
单独复用时仍保持保守。

## 判断一个 ILI 是否是 KR index

新增 helper 是：

```c
static bool
is_kr_index_ili(int ili)
{
  return ili && IL_RES(ILI_OPC(ili)) == ILIA_KR;
}
```

对新手来说，关键是它想识别：

```text
这个 ILI 节点的结果是不是 KR 类宽整数（这里用于承载宽下标）。
```

为什么需要？

canonicalization 会把不同来源的 index 相加。只要任一操作数已经是 `ILIA_KR`，
就必须使用 `IL_KADD` 并通过 `ikmove()` 把另一个操作数提升到同一宽度，避免在
重排时把宽下标截窄。

## add_index_expr：累加 index 表达式

新增 helper 是：

```c
static int
add_index_expr(int lhs, int rhs, bool use_kr)
{
  if (use_kr || is_kr_index_ili(lhs) || is_kr_index_ili(rhs))
    return ad2ili(IL_KADD, ikmove(lhs), ikmove(rhs));
  return ad2ili(IL_IADD, lhs, rhs);
}
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `add_index_expr` | 把两个 index 相关表达式加起来。 |
| `bool use_kr` | 调用点要求用 KR 宽整数路径时传 true。 |
| `is_kr_index_ili(lhs)` | 如果左操作数已经是 KR 结果，也要走 KR 加法。 |
| `is_kr_index_ili(rhs)` | 如果右操作数已经是 KR 结果，也要走 KR 加法。 |
| `ad2ili(IL_KADD, ikmove(lhs), ikmove(rhs))` | 生成 KR 加法；`ikmove` 把普通整数表达式转换到 KR 形式。 |
| `ad2ili(IL_IADD, lhs, rhs)` | 否则生成普通整数加法。 |

它的作用很小，但很关键：canonicalization 过程中会把多个维度的偏移累加起来，
这个 helper 负责统一选择普通整数加法还是 KR 加法。

## canonicalize_contig_member_raw_base

这是 `043ee782` 的核心 helper。真实代码结构如下：

```c
static void
canonicalize_contig_member_raw_base(SPTR arraysym, SPTR sdsc, int first_offset,
                                    int raw_base_offset, int any_kr,
                                    bool bigobj)
{
  bool use_kr;
  int adjusted_outer;
  int scaled_outer;

  use_kr = bigobj || any_kr || is_kr_index_ili(first_offset) ||
           is_kr_index_ili(raw_base_offset) ||
           is_kr_index_ili(subscr.zbase) || is_kr_index_ili(subscr.elmscz);

  if (use_kr) {
    adjusted_outer =
        ad2ili(IL_KSUB, ikmove(raw_base_offset), ikmove(subscr.zbase));
    scaled_outer = ad2ili(IL_KMUL, adjusted_outer, ikmove(subscr.elmscz));
    scaled_outer = ad1ili(IL_KAMV, scaled_outer);
    subscr.offset = ikmove(first_offset);
    subscr.zbase = ad_kconi(0);
  } else {
    adjusted_outer =
        ad2ili(IL_ISUB, raw_base_offset, kimove(subscr.zbase));
    scaled_outer = ad2ili(IL_IMUL, adjusted_outer, subscr.elmscz);
    scaled_outer = ad1ili(IL_IAMV, scaled_outer);
    subscr.offset = first_offset;
    subscr.zbase = ad_icon(0);
  }
  subscr.base = ad1ili(
      IL_CSEAR,
      ad3ili(IL_AADD, subscr.base, scaled_outer, subscr.scale));

#if DEBUG
  trace_contig_member_raw_base_canonicalization(
      arraysym, sdsc, first_offset, raw_base_offset);
#endif
}
```

传入 helper 的 `raw_base_offset` 已经包含外层维度的 `DIM_LMULT` 项和
`DESC_HDR_LBASE`。它的目标是：

```text
把外层维度偏移 raw_base_offset 从 offset 里拆出来，
减掉原来的 zbase，
乘以元素大小，
然后加到 subscr.base 上。
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `arraysym` / `sdsc` | debug 和识别用的数组 symbol、descriptor symbol。 |
| `first_offset` | 第一维，也就是内层连续维，原本应该保留在 `subscr.offset` 里的 offset。 |
| `raw_base_offset` | 外层维度项加 `LBASE` 后的元素偏移，准备挪到 raw base 里。 |
| `any_kr` / `bigobj` | 判断是否需要使用 KR 宽整数路径。 |
| `use_kr = ...` | 只要对象很大、已有 KR index、`zbase` 或元素大小是 KR，就使用 KR 公式。 |
| `if (use_kr)` | 进入宽整数地址计算路径。 |
| `IL_KSUB(raw_base_offset, subscr.zbase)` | 外层 offset 减去原来的 zero-base 修正。 |
| `IL_KMUL(..., subscr.elmscz)` | 乘以元素大小，把“元素 offset”变成“字节 offset”。 |
| `IL_KAMV` | 把 KR 整数偏移转换成地址偏移形式。 |
| `subscr.offset = ikmove(first_offset)` | 让 `subscr.offset` 只保留第一维 offset。 |
| `subscr.zbase = ad_kconi(0)` | zero-base 修正已经被合并进 base，所以这里清零。 |
| `else` | 普通整数路径，逻辑相同，只是 opcode 换成 `IL_ISUB/IL_IMUL/IL_IAMV`。 |
| 内层 `IL_AADD` | 把缩放后的外层偏移加到 base 地址上。 |
| 外层 `IL_CSEAR` | 为 adjusted base 建立地址 CSE 边界，避免后续 ILI 简化立刻重新合并。 |
| 最后的 trace | 状态修改完成后才报告成功 canonicalization。 |

### 为什么必须有 IL_CSEAR

只生成下面的 ILI 还不够：

```text
adjusted_base = AADD(base, IAMV(outer * element_size))
final_addr    = AADD(adjusted_base, IAMV(first * element_size))
```

`iliutil.cpp:addarth()` 会调用 `red_damv()`，把两个 `IAMV/KAMV` 重新合成：

```text
AADD(base, IAMV((outer + first) * element_size))
```

也就是说，源码刚拆开的 adjusted base 在 LLVM IR 发出前又消失了。旧 debug
trace 发生在修改之前，却仍会打印 `raw-base-canonicalized`，所以原测试无法发现
这个问题。

`IL_CSEAR` 把 adjusted base 表达为一个地址公共子表达式。`finish_array()` 再加
第一维时，`red_damv()` 不会穿过这个边界重新组合。优化后的 IR 因而稳定呈现：

```llvm
%outer_bytes = shl i64 %outer_index, 3
%adjusted_base = getelementptr i8, ptr %data, i64 %outer_bytes

vector.body:
  %addr = getelementptr double, ptr %adjusted_base, i64 %index
```

这才是 Solution 1 想保护的可观察代码形状。

### 为什么重排前后地址完全相同

令：

```text
B = 原 subscr.base
F = first_offset，即第一维 k 项
O = raw_base_offset，即外层 DIM_LMULT 项 + DESC_HDR_LBASE
Z = 原 subscr.zbase
E = subscr.elmscz
```

重排前，`finish_array()` 看到的示意公式是：

```text
old_addr = B + ((F + O) - Z) * E
```

helper 做三件事：

```text
B'      = B + (O - Z) * E
offset' = F
zbase'  = 0
```

重排后：

```text
new_addr = B' + (offset' - zbase') * E
         = B + (O - Z) * E + F * E
         = B + ((F + O) - Z) * E
         = old_addr
```

例如 `F=5`、`O=100`、`Z=1`、`E=8`：旧公式得到
`B + (5 + 100 - 1) * 8 = B + 832`；新公式先生成
`B' = B + (100 - 1) * 8 = B + 792`，再加 `5 * 8`，仍是 `B + 832`。

所以这个变换的本质是结合律和分配律：descriptor 提供的 `O` 没有消失，只是从
最终 index 表达式移进了 raw base。LLVM 随后更容易把变化最快的 `F` 单独看成
unit-stride induction variable。

## compute_sdsc_subscr 中的改动

`compute_sdsc_subscr` 可以理解为“根据 descriptor 计算数组下标偏移”的函数。

`043ee782` 在里面增加了几类局部变量：

```c
bool raw_base_canonical;
int raw_base_offset = 0;
int raw_base_offset_lbase = 0;
int raw_base_first_offset = 0;
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `raw_base_canonical` | 当前引用是否启用 Solution 1 的 raw-base 重排。 |
| `raw_base_offset` | 暂存外层维度 offset。 |
| `raw_base_offset_lbase` | 暂存“外层维度 offset + `DESC_HDR_LBASE`”；`zbase` 稍后在 helper 中处理。 |
| `raw_base_first_offset` | 保存第一维，也就是内层连续维的 offset。 |

随后计算开关：

```c
raw_base_canonical = use_contig_member_raw_base_canonicalization(
    arraysym, sdsc, adp, subscr.eldt, known_contig);
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `arraysym` | 当前数组引用对应的 symbol。 |
| `sdsc` | 当前 descriptor。 |
| `adp` | descriptor 的数组维度信息结构。 |
| `subscr.eldt` | 元素类型，用于排除 deferred character。 |
| `known_contig` | 前面已有的 known contiguous 判断结果。 |

如果 canonicalization 打开，并且 `fi == 1`，保存第一维 offset，同时把当前
offset 放进 raw-base offset：

```c
if (raw_base_canonical && fi == 1) {
  raw_base_first_offset = ili1;
  raw_base_offset = offset;
}
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `raw_base_canonical` | Solution 1 条件通过。 |
| `fi == 1` | 第一维是特殊的连续维，只有这种布局下才做这次重排。 |
| `raw_base_first_offset = ili1` | 保存第一维 offset，后面仍放回 `subscr.offset`。 |
| `raw_base_offset = offset` | 从既有的 0 起点开始收集外层项；`offset` 会按 `any_kr` 选择普通 0 或 KR 0。 |

循环处理后续维度时，原来直接更新 `ili1`；Solution 1 路径改为更新
`raw_base_offset`：

```c
if (raw_base_canonical && fi == 1)
  raw_base_offset =
      add_ptr_subscript(i, subscr.sub[i], raw_base_offset, base, basesym,
                        basenm, adp, ptrexpand, any_kr, known_contig);
else
  ili1 = add_ptr_subscript(i, subscr.sub[i], ili1, base, basesym, basenm,
                           adp, ptrexpand, any_kr, known_contig);
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `add_ptr_subscript(...)` | 仍然使用原来的 descriptor 维度公式计算 offset。 |
| `raw_base_offset` | Solution 1 路径把外层维度贡献收集到这里。 |
| `ili1` | 非 Solution 1 路径保持旧行为。 |
| `known_contig` | 继续传给 `add_ptr_subscript`，避免已知连续时走通用 pointer stride 扩展。 |

然后把第一维和外层维度临时合起来，让后续既有逻辑先照常构造完整
`subscr.offset`：

```c
if (raw_base_canonical && fi == 1)
  ili1 = add_index_expr(raw_base_first_offset, raw_base_offset, any_kr);
```

再读取 `DESC_HDR_LBASE` 时，Solution 1 额外保存不含第一维的部分：

```c
raw_base_offset_lbase =
    add_index_expr(raw_base_offset, ili3, any_kr || bigobj);
```

最后真正重排 raw base：

```c
if (raw_base_canonical && raw_base_offset_lbase)
  canonicalize_contig_member_raw_base(arraysym, sdsc, raw_base_first_offset,
                                      raw_base_offset_lbase, any_kr, bigobj);
```

逐行解释：

| 代码 | 解释 |
| --- | --- |
| `raw_base_offset_lbase` | 说明已经收集到可挪到 raw base 的外层 offset。 |
| `raw_base_first_offset` | 第一维 offset，保留给 `subscr.offset`。 |
| `raw_base_offset_lbase` | 外层 offset，准备缩放后加到 `subscr.base`。 |
| `any_kr, bigobj` | 决定是否使用 KR 路径。 |

调用发生在 `subscr.zbase` 和元素大小等既有状态都准备完成之后。若代码走的是
`XBIT(57, 0x10000)` 控制的特殊 `AD_ZBASE` 路径，就不会设置
`raw_base_offset_lbase`，最终也不会调用 canonicalization helper。换句话说，
recognizer 返回 true 仍不代表每条内部控制流都必然执行重排。

## 为什么没有改 create_sdsc_subscr

`create_sdsc_subscr` 是另一个 descriptor 下标生成路径，但当前唯一调用来自
`exp_array()` 的 `create_array_ref(...)`，传入的 `sdscilix` 是 0。对于
`ST_MEMBER` descriptor，`create_sdsc_subscr` 随后要求这个 member base 非零：

```c
base = sdscilix;
assert(base, "compute_sdsc_subscr: base is NULL", base, ERR_Severe);
```

因此旧版本虽然在这里复制了 canonicalization 代码，实际强制打开相关
`create_array_ref` 路径时会先遇到 null-base internal compiler error，根本没有
一条可测试的 member canonicalization 路径。null-base 问题早于本提交存在，但
Solution 1 不应该在未接通的路径上继续增加未覆盖逻辑。

评审后 `043ee782` 只修改已被正常 Fortran element reference 使用、且有明确
member base 的 `compute_sdsc_subscr`。`create_sdsc_subscr` 仍保留 `cbf420d7`
提供的通用 known-contiguous 处理，但不做 raw-base 重排。将来若调用者正确传入
member descriptor base，应先给该路径添加独立回归测试，再复用 canonicalization。

当 `-Mx,183,0x1000000` 未打开、recognizer 拒绝、`fi != 1`，或特殊控制流没有
形成 `raw_base_offset_lbase` 时，`compute_sdsc_subscr` 的原始
`ili1/subscr.offset` 路径保持不变。

## Solution 1 和 cbf420d7 的关系

可以把两者分成两层：

| 层次 | commit | 做什么 |
| --- | --- | --- |
| 识别连续性 | `cbf420d7` | 让编译器知道这个数组/descriptor 是 known contiguous；其中已包含历史 `6abbd567` 的修正。 |
| 重排地址公式 | `043ee782` | 在 known contiguous pointer component 上整理 raw base。 |

如果没有前一层，`043ee782` 不敢启用，因为它不知道当前 pointer component 是否
真的连续。

如果只有前一层，没有 `043ee782`，编译器可能已经少做了一些 pointer stride
扩展，但 raw base 公式仍然比较复杂。

## Solution 1 和 Solution 2 的区别

虽然本文主要解释 `043ee782`，但该 commit 新增的设计文档还记录了 Solution 2。
Solution 2 没有在这两个 commit 中实现。

| 方案 | 生成的控制流 | descriptor 处理 | 本提交链状态 |
| --- | --- | --- | --- |
| Solution 1 | 不新增运行时分支 | 仍读取 `DIM_LMULT/LBASE`，只重排等价公式 | `043ee782` 已实现，XBIT 控制 |
| Solution 2 | 先检查 descriptor layout；guard 成功走 C++-like raw-pointer fast path，失败走原始 slow path | fast path 可使用 guard 已验证的 layout 事实；slow path 完整保留 descriptor 语义 | 仅记录方案，未实现 |

Solution 2 的 guard 至少需要验证第一维 unit stride、后续维度 multiplier、
lower-bound/`LBASE` 约定，以及必要时的 element byte length。它不是简单地“相信
`CONTIGUOUS` 后删除所有 descriptor load”。

所以 `043ee782` 的策略比较谨慎：它不是直接把 Fortran pointer 当 C 数组，
而是在 descriptor 语义仍被保留的前提下，把地址公式整理成后端更容易优化的
形状。

## 043ee782 的测试

新增测试和 harness 文件包括：

```text
test/llvm_ir_correct/contig_pointer_component_raw_base.f90
test/f90_correct/src/contig_member_raw_base.f90
test/f90_correct/inc/contig_member_raw_base.mk
test/f90_correct/lit/contig_member_raw_base.sh
```

第一个测试直接检查优化后的 LLVM IR 和 AArch64 SVE 汇编，不再依赖 debug
字符串。IR 部分验证：

```text
DIM2/DIM3/DIM4 的 LMULT load 仍然存在
DESC_HDR_LBASE load 仍然存在
adjusted_base = data + outer_bytes 在 vector.body 之前形成
vector.body 通过 adjusted_base + index 访问
non-contiguous control 在循环中保留 stride * IV
```

汇编部分检查 `-112/-64/-16/-216` 对应的 descriptor field loads、vector
preheader 中的 adjusted-base 寄存器，以及 `ld1d [adjusted_base, index, lsl #3]`。
这可以发现“debug 说执行了，但 `red_damv()` 又把表达式合回去”的回归。

第二个是运行时正确性测试。rank-4 部分建立两个 `field` instance：

```fortran
qmt(1)%pv(-2:4,  0:2, -1:1,  2:3)
qmt(2)%pv( 3:8, -3:0,  4:6, -2:1)
```

两者第一维 lower bound、shape 和其他维的 lower bound 都不同。测试还覆盖：

```text
rank 1：pointer bounds remapping + k + 2
rank 3：非默认 lower bounds
rank 4：不同 component instance shape
常量第一维 subscript
```

所有结果逐元素比较并要求打印 `PASS`。这正面覆盖了“不能假设所有 component
instance 拥有同一 layout”以及第一维常量折叠相关风险。

两个测试都显式打开 `-Mx,183,0x1000000`，因为 Solution 1 默认关闭。它们证明
recognizer 的正/负路径和这些 lower-bound/rank 场景正确，但不证明性能一定
提升，也不代表 XBIT 已经适合默认开启。

为什么两个都需要？

因为这个优化既要确认“目标引用确实走了新路径”，也要确认地址重排没有改变
Fortran 语义。

---

# 用一个完整例子串起来

假设源代码是：

```fortran
type :: cell
  real, dimension(:,:,:,:), contiguous, pointer :: via
end type

type(cell), dimension(:), pointer :: Var

Var(ivar)%via(k,i,j,n) = 0.0
```

## 没有这些 commit 时

编译器可能这样想：

```text
via 是 pointer component
pointer 的 multiplier、section stride/offset 等按通用规则处理
我不能轻易相信 k 方向是连续的
生成通用 descriptor 地址公式
```

结果可能是：

```text
load DIM_LMULT(0)
可能 load DIM_SSTRIDE / DIM_SOFFSET
可能 load DESC_HDR_BYTE_LEN
mul/add
...
```

后端看到的内层循环地址比较复杂，向量化时容易出现 gather 风格。

## 加上 cbf420d7 后

编译器多知道了：

```text
via 的原始 symbol 是 CONTIGUOUS
via 的 MIDNUM 得到 CONTIGATTR
via 的 descriptor 得到 S1/contiguous 状态
OpenMP private/firstprivate copy 继续保留 CONTIGATTR
allocatable 使用 ALLOCATTRG，而不是未导入的 ALLOCG
这个 ref 是 known_contig
```

因此第一维可直接使用 `k`，section stride/offset 与 pointer byte-length 的某些
通用展开可以不走；后续维的 `DIM_LMULT` 和 `DESC_HDR_LBASE` 仍然保留。

## 加上 043ee782 并打开 XBIT 后

编译器进一步做：

```text
确认这是 contiguous pointer component
精确验证 owner SDSC 或 $p -> $o -> $sd 双向 link
确认不是 deferred character
保留 descriptor 读取
把外层 DIM_LMULT/LBASE 偏移折进 subscr.base
用 IL_CSEAR 防止 ILI 重新合并 adjusted base
让 subscr.offset 最后只保留第一维 k 项
```

这让后端更容易看到：

```text
内层 k 是线性连续访问
外层 i/j/n 是循环不变或外层变化的偏移
```

---

# 阅读源码时的建议顺序

如果你是新手，建议按这个顺序读：

1. 先看 Fortran 测试文件，确认优化目标是什么。
2. 再看 `lowersym.c`，理解 `CONTIGATTR` 如何传播。
3. 看 `semsym.c::decl_private_sym`，理解 OpenMP symbol copy 为什么也要复制属性。
4. 再看 `exp_ftn.cpp` 的 `is_known_contiguous_symbol` 和
   `is_known_contiguous_ref`。
5. 然后看严格 recognizer、`compute_sdsc_subscr` 和
   `canonicalize_contig_member_raw_base`。
6. 接着看 `iliutil.cpp::red_damv`，理解为什么需要 `IL_CSEAR`。
7. 最后看 `cgmain.cpp` 的 TBAA 改动，因为它和地址公式不是同一条主线。

不要一开始就从 ILI 细节读起。先把“语义事实如何传递”弄清楚，再看地址公式
如何被重排，会容易很多。

## 常见误解

### 误解 1：`CONTIGUOUS` 等于普通 C 指针

不完全是。Fortran pointer 仍然有 descriptor、lower bound、rank 等语义。
`CONTIGUOUS` 只是说明 target 的存储连续，不代表所有 descriptor 信息都可以
随便删掉。

### 误解 2：Solution 1 会跳过 DIM_LMULT/LBASE

不会。Solution 1 的保守点正是在于它仍然读取这些 descriptor 维度信息，只是
重排 raw-base 公式。

### 误解 3：所有 pointer 都能按连续处理

不能。`cbf420d7` 的通用 known-contiguous 判定可以来自
`ALLOCATTRG`、`CONTIGATTRG` 或 descriptor 的 contiguous 状态；普通 pointer
没有这些证据时仍走通用路径。`043ee782` 还会继续要求 member descriptor、精确
owner SDSC 或完整 `$p -> $o -> $sd` 双向链、非 class 和非 deferred-character。

### 误解 4：看到 `XBIT` 就说明优化默认开启

不一定。XBIT 通常表示需要额外编译选项打开的实验路径。`043ee782` 的 raw-base
canonicalization 就是这种受控优化。

### 误解 5：打印 canonicalized 就等于优化后的 IR 已经变好

不一定。旧实现的 trace 在修改 ILI 之前打印，而 `red_damv()` 随后还能把公式
重新合并。现在 trace 移到修改之后，真正的回归保护来自优化 IR 和汇编
FileCheck，而不是日志本身。

---

# 两个 commit 的关系图

```text
Fortran source:
  type(cell)
    real, pointer, contiguous :: via(:,:,:,:)
  end type

        |
        v

cbf420d7:
  把 CONTIGUOUS 从原始符号传播到 MIDNUM / descriptor
  OpenMP private copy 保留 CONTIGATTR
  用 ALLOCATTRG 识别 allocatable
  flang2 能识别 known_contig ref

        |
        v

043ee782:
  在 XBIT 控制下严格验证 pointer-component descriptor
  保留 descriptor 语义
  重排 raw-base 地址公式
  用 IL_CSEAR 保留 adjusted base

        |
        v

LLVM 后端更容易看到:
  内层 k 方向连续 load/store
```

## 对汇编/性能的直觉影响

需要把两个性能目标分开看：

| 改动 | 合理预期 | 不应当期待 |
| --- | --- | --- |
| `cbf420d7` | 第一维更容易被识别为连续；OpenMP firstprivate 不再丢属性；allocatable 进入正确路径；减少 `SSTRIDE/SOFFSET`、第一维 multiplier 或 `BYTE_LEN` 相关计算；gather/scatter 更可能变成连续 vector load/store | 消除后续维全部 descriptor 读取 |
| `043ee782` | 在优化 IR 和 SVE 汇编中保留 adjusted base，让 vector body 使用 `adjusted_base + index` | 减少 `DIM_LMULT/LBASE` load，或保证端到端性能提升 |

尤其是 Solution 1，descriptor load 的数量原则上可以不变；变化的是 ILI/LLVM IR
树的分组。新的分组可能改善 loop preheader 地址准备，也可能增加临时值存活期、
寄存器压力或改变调度。因此判断它是否有价值，必须同时比较热点汇编、采样占比和
端到端性能，不能只凭“公式看起来更像 C++”下结论。

## 最后的小抄

| commit | 关键词 | 新手记忆法 |
| --- | --- | --- |
| `cbf420d7` | preserve contiguous + ALLOCATTR | 把“连续”从前端、OpenMP copy 一路传到后端；allocatable 读取正确属性。 |
| `043ee782` | strict raw-base canonicalization | 精确匹配 descriptor 后，用 `IL_CSEAR` 把 adjusted base 真正保留到后端。 |

如果只记一个核心点，就是：

```text
这些 commit 不是为了改变 Fortran 语义，
而是为了让编译器别忘记 Fortran 已经告诉它的连续性信息，
并把这个信息变成后端更容易优化的地址表达式。
```
