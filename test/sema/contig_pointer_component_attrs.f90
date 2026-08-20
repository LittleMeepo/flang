!
! Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
! See https://llvm.org/LICENSE.txt for license information.
! SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
!

! 一个源码 pointer component 会展开为 owner `pv`、隐藏 data-pointer
! storage `pv$p` 和 descriptor `pv$sd`。该测试直接检查 flang1 符号输出，
! 确保 CONTIGUOUS 不只停留在 owner：$p 获得 CONTIGATTR，$sd 获得第一维
! unit-stride 与 contiguous 标志。pv$p 的 pointer- 是预期结果，因为它是
! 编译器生成的地址槽位，不是另一个用户可见的 Fortran POINTER 声明。

! RUN: %flang1 %s -opt 0 -q 0 1 -q 47 1 | FileCheck %s

! CHECK: symbol:{{[0-9]+}} Member Based {{.*}} contigattr+ pointer+ {{.*}} 2:pv
! CHECK: symbol:{{[0-9]+}} Member none {{.*}} s1+ isdesc+ contig+ {{.*}} 5:pv$sd
! CHECK: symbol:{{[0-9]+}} Member none {{.*}} contigattr+ pointer- {{.*}} 4:pv$p

module contig_pointer_component_attrs
  implicit none

  type :: field
    real(8), pointer, contiguous :: pv(:)
  end type

contains

  ! 引用 q%pv 迫使该 component 及其隐藏符号进入 lowering/symbol dump。
  logical function has_target(q)
    type(field), intent(in) :: q

    has_target = associated(q%pv)
  end function
end module
