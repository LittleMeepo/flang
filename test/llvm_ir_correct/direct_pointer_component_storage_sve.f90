! Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
! See https://llvm.org/LICENSE.txt for license information.
! SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

! REQUIRES: aarch64-registered-target
! REQUIRES: llvm-13

! RUN: %flang -O3 -S -emit-llvm -target aarch64-linux-gnu -march=armv8-a+sve %s -o - | FileCheck %s --check-prefix=DISABLED
! RUN: %flang -O3 -S -emit-llvm -target aarch64-linux-gnu -march=armv8-a+sve -Mx,219,0x1 %s -o - | FileCheck %s

! 两个正例与两个负例共同限定 pointer 成员地址槽优化的语义边界。
module direct_pointer_component_storage_sve
  implicit none

  ! 连续 pointer 成员提供目标复现中的直接隐藏地址槽形状。
  type :: field
    real(8), pointer, contiguous :: pv(:, :)
  end type

  ! 外层 pointer 成员用于构造含 NT_IND 的嵌套反例。
  type :: nested_field
    type(field), pointer :: inner
  end type

  ! allocatable 数组成员覆盖 halo 中“allocatable 成员 -> pointer 成员”的路径。
  type :: field_list
    type(field), allocatable :: entries(:)
  end type

contains

  ! 正例：直接读取 qmt(ivar)%pv 的地址槽，应生成连续 SVE 访存。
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

  ! 正例二：allocatable 父路径不应使内层 pv 地址槽丢失精确 TBAA。
  subroutine allocatable_component_kernel(qmt, a, b, n, j, ivar)
    type(field_list), intent(in) :: qmt
    real(8), intent(in) :: a(:)
    real(8), intent(out) :: b(:)
    integer, intent(in) :: n, j, ivar
    integer :: i

    !dir$ ivdep
    do i = 1, n
      b(i) = a(i) / qmt%entries(ivar)%pv(i, j)
    end do
  end subroutine

  ! 负例一：普通非连续 pointer 的地址与步长仍必须按保守路径处理。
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

  ! 负例二：经 qmt%inner 解引用后的 pv 访问不得匹配直接成员 helper。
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

! 默认关闭时，两个正例都保留 e73d6aa5 之前的保守 gather 形状。
! DISABLED-LABEL: define void @direct_pointer_component_storage_sve_kernel_
! DISABLED: call <vscale x 2 x double> @llvm.masked.gather
! DISABLED-LABEL: define void @direct_pointer_component_storage_sve_allocatable_component_kernel_
! DISABLED: call <vscale x 2 x double> @llvm.masked.gather

! 正例既要消除 gather，也要保留地址槽精确、payload 保守的 TBAA 分界。
! CHECK-LABEL: define void @direct_pointer_component_storage_sve_kernel_
! CHECK-NOT: llvm.masked.gather
! CHECK: load ptr, ptr {{.*}}, {{.*}}!tbaa ![[PTR_TBAA:[0-9]+]]
! CHECK: load <vscale x 2 x double>, {{.*}}!tbaa ![[INPUT_TBAA:[0-9]+]]
! CHECK: load <vscale x 2 x double>, {{.*}}!tbaa ![[INPUT_TBAA]]
! CHECK: load <vscale x 2 x double>, {{.*}}!tbaa ![[PAYLOAD_TBAA:[0-9]+]]
! CHECK-NOT: llvm.masked.gather
! CHECK: fdiv <vscale x 2 x double>
! CHECK-NOT: llvm.masked.gather
! CHECK: ret void

! 外层 allocatable 槽与内层 pv 槽应共享精确 TBAA，并生成连续 SVE 访存。
! CHECK-LABEL: define void @direct_pointer_component_storage_sve_allocatable_component_kernel_
! CHECK-NOT: llvm.masked.gather
! CHECK: load ptr, ptr {{.*}}, {{.*}}!tbaa ![[ALLOC_PTR_TBAA:[0-9]+]]
! CHECK: load ptr, ptr {{.*}}, {{.*}}!tbaa ![[ALLOC_PTR_TBAA]]
! CHECK: load <vscale x 2 x double>, {{.*}}!tbaa ![[ALLOC_INPUT_TBAA:[0-9]+]]
! CHECK: load <vscale x 2 x double>, {{.*}}!tbaa ![[ALLOC_INPUT_TBAA]]
! CHECK: load <vscale x 2 x double>, {{.*}}!tbaa ![[ALLOC_PAYLOAD_TBAA:[0-9]+]]
! CHECK-NOT: llvm.masked.gather
! CHECK: fdiv <vscale x 2 x double>
! CHECK-NOT: llvm.masked.gather
! CHECK: ret void

! 普通 pointer 仍无精确 TBAA，并继续形成 masked gather。
! CHECK-LABEL: define void @direct_pointer_component_storage_sve_noncontiguous_pointer_kernel_
! CHECK: load ptr, ptr %"p$p", align 8, !dbg !{{[0-9]+}}, !llvm.access.group
! CHECK: call <vscale x 2 x double> @llvm.masked.gather
! CHECK: ret void

! 第一层直接成员可精确，跨 NT_IND 的第二层成员必须回到 omnipotent TBAA。
! CHECK-LABEL: define void @direct_pointer_component_storage_sve_nested_pointer_kernel_
! CHECK: %[[INNER:[0-9]+]] = load ptr, ptr %qmt, {{.*}}!tbaa ![[NESTED_DIRECT_TBAA:[0-9]+]]
! CHECK: load ptr, ptr %[[INNER]], {{.*}}!tbaa ![[NESTED_OMNI_TBAA:[0-9]+]]
! CHECK: ret void

! 元数据关系再次锁定：地址槽节点以 omni 为父，而 payload 直接使用 omni。
! CHECK: ![[PTR_TBAA]] = !{![[PTR_NODE:[0-9]+]], ![[PTR_NODE]], i64 0}
! CHECK-NEXT: ![[PTR_NODE]] = !{!"t{{[0-9]+}}.{{[0-9a-f]+}}", ![[OMNI_NODE:[0-9]+]], i64 0}
! CHECK: ![[PAYLOAD_TBAA]] = !{![[OMNI_NODE]], ![[OMNI_NODE]], i64 0}
! allocatable 父路径只改变地址槽分类，payload 仍直接使用对应 omni 节点。
! CHECK: ![[ALLOC_PTR_TBAA]] = !{![[ALLOC_PTR_NODE:[0-9]+]], ![[ALLOC_PTR_NODE]], i64 0}
! CHECK-NEXT: ![[ALLOC_PTR_NODE]] = !{!"t{{[0-9]+}}.{{[0-9a-f]+}}", ![[ALLOC_OMNI_NODE:[0-9]+]], i64 0}
! CHECK: ![[ALLOC_PAYLOAD_TBAA]] = !{![[ALLOC_OMNI_NODE]], ![[ALLOC_OMNI_NODE]], i64 0}
! CHECK: ![[NESTED_DIRECT_TBAA]] = !{![[NESTED_DIRECT_NODE:[0-9]+]], ![[NESTED_DIRECT_NODE]], i64 0}
! CHECK-NEXT: ![[NESTED_DIRECT_NODE]] = !{!"t{{[0-9]+}}.{{[0-9a-f]+}}", ![[NESTED_OMNI_NODE:[0-9]+]], i64 0}
! CHECK: ![[NESTED_OMNI_TBAA]] = !{![[NESTED_OMNI_NODE]], ![[NESTED_OMNI_NODE]], i64 0}
