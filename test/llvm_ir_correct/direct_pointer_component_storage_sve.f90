! Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
! See https://llvm.org/LICENSE.txt for license information.
! SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

! REQUIRES: aarch64-registered-target
! REQUIRES: llvm-13

! RUN: %flang -O3 -S -emit-llvm -target aarch64-linux-gnu -march=armv8-a+sve %s -o - | FileCheck %s

module direct_pointer_component_storage_sve
  implicit none

  type :: field
    real(8), pointer, contiguous :: pv(:, :)
  end type

  type :: nested_field
    type(field), pointer :: inner
  end type

  type :: field_list
    type(field), allocatable :: entries(:)
  end type

contains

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

! CHECK-LABEL: define void @direct_pointer_component_storage_sve_noncontiguous_pointer_kernel_
! CHECK: load ptr, ptr %"p$p", align 8, !dbg !{{[0-9]+}}, !llvm.access.group
! CHECK: call <vscale x 2 x double> @llvm.masked.gather
! CHECK: ret void

! CHECK-LABEL: define void @direct_pointer_component_storage_sve_nested_pointer_kernel_
! CHECK: %[[INNER:[0-9]+]] = load ptr, ptr %qmt, {{.*}}!tbaa ![[NESTED_DIRECT_TBAA:[0-9]+]]
! CHECK: load ptr, ptr %[[INNER]], {{.*}}!tbaa ![[NESTED_OMNI_TBAA:[0-9]+]]
! CHECK: ret void

! CHECK: ![[PTR_TBAA]] = !{![[PTR_NODE:[0-9]+]], ![[PTR_NODE]], i64 0}
! CHECK-NEXT: ![[PTR_NODE]] = !{!"t{{[0-9]+}}.{{[0-9a-f]+}}", ![[OMNI_NODE:[0-9]+]], i64 0}
! CHECK: ![[PAYLOAD_TBAA]] = !{![[OMNI_NODE]], ![[OMNI_NODE]], i64 0}
! CHECK: ![[ALLOC_PTR_TBAA]] = !{![[ALLOC_PTR_NODE:[0-9]+]], ![[ALLOC_PTR_NODE]], i64 0}
! CHECK-NEXT: ![[ALLOC_PTR_NODE]] = !{!"t{{[0-9]+}}.{{[0-9a-f]+}}", ![[ALLOC_OMNI_NODE:[0-9]+]], i64 0}
! CHECK: ![[ALLOC_PAYLOAD_TBAA]] = !{![[ALLOC_OMNI_NODE]], ![[ALLOC_OMNI_NODE]], i64 0}
! CHECK: ![[NESTED_DIRECT_TBAA]] = !{![[NESTED_DIRECT_NODE:[0-9]+]], ![[NESTED_DIRECT_NODE]], i64 0}
! CHECK-NEXT: ![[NESTED_DIRECT_NODE]] = !{!"t{{[0-9]+}}.{{[0-9a-f]+}}", ![[NESTED_OMNI_NODE:[0-9]+]], i64 0}
! CHECK: ![[NESTED_OMNI_TBAA]] = !{![[NESTED_OMNI_NODE]], ![[NESTED_OMNI_NODE]], i64 0}
