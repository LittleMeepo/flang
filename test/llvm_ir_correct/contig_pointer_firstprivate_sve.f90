! Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
! See https://llvm.org/LICENSE.txt for license information.
! SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

! REQUIRES: aarch64-registered-target
! REQUIRES: llvm-13

! RUN: %flang -O3 -fopenmp -S -emit-llvm -target aarch64-linux-gnu -march=armv8-a+sve %s -o - | FileCheck %s

module contig_pointer_firstprivate_sve
  implicit none
contains
  subroutine kernel(a, b, n)
    integer, intent(in) :: n
    real(8), target, intent(in) :: a(n)
    real(8), intent(out) :: b(n)
    real(8), pointer, contiguous :: p(:)
    integer :: i

    p(-3:) => a
    !$omp parallel do firstprivate(p)
    !dir$ ivdep
    do i = -3, n - 4
      b(i + 4) = p(i)
    end do
    !$omp end parallel do
  end subroutine
end module

! CHECK-LABEL: define internal void @__nv_contig_pointer_firstprivate_sve_kernel_
! CHECK-NOT: llvm.masked.gather
! CHECK: load <vscale x 2 x double>
! CHECK-NOT: llvm.masked.gather
! CHECK: ret void
