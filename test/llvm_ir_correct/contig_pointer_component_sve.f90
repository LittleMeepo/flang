! Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
! See https://llvm.org/LICENSE.txt for license information.
! SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

! REQUIRES: aarch64-registered-target
! REQUIRES: llvm-13

! RUN: %flang -O3 -S -emit-llvm -target aarch64-linux-gnu -march=armv8-a+sve %s -o - | FileCheck %s

! 本测试同时覆盖 pointer-storage TBAA 的正例和两个保守负例。精确 metadata
! 只允许描述隐藏地址槽位（例如 pv$p），不能传播成 pointer target payload
! 的 noalias，也不能跨过普通 pointer 产生的 NT_IND。
module contig_pointer_component_sve
  implicit none

  type :: field
    ! CONTIGATTR 会传播到隐藏 pv$p，作为直接 member storage 的白名单证据。
    real(8), pointer, contiguous :: pv(:, :)
  end type

  type :: nested_field
    ! inner 是普通 pointer，用来强制 qmt%inner%pv 的 NME 中出现 NT_IND。
    type(field), pointer :: inner
  end type

contains

  ! 正例：NME 近似为 NT_MEM(pv$p)->NT_ARR(qmt)->NT_VAR(qmt)，完整路径没有
  ! NT_IND。pv$p 的 pointer-valued load 可用 typed TBAA，payload 仍然保守。
  subroutine kernel(qmt, a, b, n, j, ivar)
    type(field), intent(in) :: qmt(:)
    real(8), intent(in) :: a(:)
    real(8), intent(out) :: b(:)
    integer, intent(in) :: n, j, ivar
    integer :: i

    !dir$ ivdep
    do i = 1, n
      b(i) = a(i) / qmt(ivar)%pv(i, j)
    end do
  end subroutine

  ! ALLOCATABLE 按语言规则始终连续，并通过导入的 ALLOCATTR 进入连续路径。
  subroutine allocatable_kernel(a, b, n)
    real(8), allocatable, intent(in) :: a(:)
    real(8), intent(out) :: b(:)
    integer, intent(in) :: n
    integer :: i

    !dir$ ivdep
    do i = 1, n
      b(i) = a(i)
    end do
  end subroutine

  ! 负例一：普通 pointer 没有安全 storage 属性，必须保留 unlimited-pointer
  ! TBAA 和 gather，证明新例外不会覆盖所有 pointer-valued load。
  subroutine noncontiguous_pointer_kernel(p, b, n)
    real(8), pointer, intent(in) :: p(:)
    real(8), intent(out) :: b(:)
    integer, intent(in) :: n
    integer :: i

    !dir$ ivdep
    do i = 1, n
      b(i) = p(i)
    end do
  end subroutine

  ! 负例二：叶子 pv$p 虽安全，但访问路径先解引用普通 pointer inner：
  ! NT_MEM(pv$p)->NT_IND->NT_MEM(inner$p)->NT_VAR(qmt)。完整扫描遇到 NT_IND
  ! 必须立即失败，防止只检查叶子 member 后过早返回 true。
  subroutine nested_pointer_kernel(qmt, b, n, j)
    type(nested_field), intent(in) :: qmt
    real(8), intent(out) :: b(:)
    integer, intent(in) :: n, j
    integer :: i

    !dir$ ivdep
    do i = 1, n
      b(i) = qmt%inner%pv(i, j)
    end do
  end subroutine
end module

! 直接 pointer component 的 storage load 获得独立 TBAA 后可被提升；这里
! 同时确认 vector payload 使用普通连续 load，而不是 masked gather。
! CHECK-LABEL: define void @contig_pointer_component_sve_kernel_
! CHECK-NOT: llvm.masked.gather
! CHECK: load ptr, ptr {{.*}}, {{.*}}!tbaa ![[PTR_TBAA:[0-9]+]]
! CHECK: load <vscale x 2 x double>
! CHECK-NOT: llvm.masked.gather
! CHECK: fdiv <vscale x 2 x double>
! CHECK-NOT: llvm.masked.gather
! CHECK: ret void

! allocatable 是 known-contiguous 的另一条正例，主要验证 ALLOCATTR 路径。
! CHECK-LABEL: define void @contig_pointer_component_sve_allocatable_kernel_
! CHECK-NOT: llvm.masked.gather
! CHECK: load <vscale x 2 x double>
! CHECK-NOT: llvm.masked.gather
! CHECK: ret void

! CHECK-LABEL: define void @contig_pointer_component_sve_noncontiguous_pointer_kernel_
! 普通 pointer storage 仍保持保守，不得从 pointer-component 例外得到精确
! TBAA tag；因此该路径仍允许生成 masked gather。
! CHECK: load ptr, ptr %"p$p", align 8, !dbg !{{[0-9]+}}, !llvm.access.group
! CHECK: call <vscale x 2 x double> @llvm.masked.gather
! CHECK: ret void

! CHECK-LABEL: define void @contig_pointer_component_sve_nested_pointer_kernel_
! 直接读取 qmt%inner 的 storage 可以保留精确 TBAA；随后经 %[[INNER]] 读取
! pv$p 已跨过 NT_IND，必须使用 unlimited-pointer node。
! CHECK: %[[INNER:[0-9]+]] = load ptr, ptr %qmt, {{.*}}!tbaa ![[NESTED_DIRECT_TBAA:[0-9]+]]
! CHECK: load ptr, ptr %[[INNER]], {{.*}}!tbaa ![[NESTED_OMNI_TBAA:[0-9]+]]
! CHECK: ret void

! metadata 关系检查不仅要求两个 tag 不同，还证明：直接 member 使用函数内
! typed node；嵌套 NT_IND 后的 access tag 本身就是其父 unlimited-ptr node。
! CHECK: ![[PTR_TBAA]] = !{![[PTR_NODE:[0-9]+]], ![[PTR_NODE]], i64 0}
! CHECK-NEXT: ![[PTR_NODE]] = !{!"t{{[0-9]+}}.{{[0-9a-f]+}}", {{.*}}}
! CHECK: ![[NESTED_DIRECT_TBAA]] = !{![[NESTED_DIRECT_NODE:[0-9]+]], ![[NESTED_DIRECT_NODE]], i64 0}
! CHECK-NEXT: ![[NESTED_DIRECT_NODE]] = !{!"t{{[0-9]+}}.{{[0-9a-f]+}}", ![[NESTED_OMNI_NODE:[0-9]+]], i64 0}
! CHECK: ![[NESTED_OMNI_TBAA]] = !{![[NESTED_OMNI_NODE]], ![[NESTED_OMNI_NODE]], i64 0}
