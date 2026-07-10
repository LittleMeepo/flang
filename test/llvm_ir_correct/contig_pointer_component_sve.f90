! Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
! See https://llvm.org/LICENSE.txt for license information.
! SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

! REQUIRES: aarch64-registered-target
! REQUIRES: llvm-13

! RUN: %flang -O3 -S -emit-llvm -target aarch64-linux-gnu -march=armv8-a+sve %s -o - | FileCheck %s

module contig_pointer_component_sve
  implicit none

  type :: field
    real(8), pointer, contiguous :: pv(:, :)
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
end module

! CHECK-LABEL: define void @contig_pointer_component_sve_kernel_
! CHECK-NOT: llvm.masked.gather
! CHECK: load ptr, ptr {{.*}}, {{.*}}!tbaa ![[PTR_TBAA:[0-9]+]]
! CHECK: load <vscale x 2 x double>
! CHECK-NOT: llvm.masked.gather
! CHECK: fdiv <vscale x 2 x double>
! CHECK-NOT: llvm.masked.gather
! CHECK: ret void

! CHECK-LABEL: define void @contig_pointer_component_sve_allocatable_kernel_
! CHECK-NOT: llvm.masked.gather
! CHECK: load <vscale x 2 x double>
! CHECK-NOT: llvm.masked.gather
! CHECK: ret void

! CHECK-LABEL: define void @contig_pointer_component_sve_noncontiguous_pointer_kernel_
! CHECK: call <vscale x 2 x double> @llvm.masked.gather
! CHECK: ret void

! The pointer-component storage has a distinct TBAA node instead of being
! collapsed into the unlimited-pointer node used by unknown pointer storage.
! CHECK: ![[PTR_TBAA]] = !{![[PTR_NODE:[0-9]+]], ![[PTR_NODE]], i64 0}
! CHECK-NEXT: ![[PTR_NODE]] = !{!"t{{[0-9]+}}.{{[0-9a-f]+}}", {{.*}}}
