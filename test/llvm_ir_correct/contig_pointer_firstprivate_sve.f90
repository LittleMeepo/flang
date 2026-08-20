! Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
! See https://llvm.org/LICENSE.txt for license information.
! SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

! REQUIRES: aarch64-registered-target
! REQUIRES: llvm-13

! RUN: %flang -O3 -fopenmp -S -emit-llvm -target aarch64-linux-gnu -march=armv8-a+sve %s -o - | FileCheck %s

! 验证 OpenMP FIRSTPRIVATE 为 pointer 创建新 owner/descriptor 后，仍保留
! CONTIGATTR/SDSCS1。若 private copy 丢失该语义，第一维 i 会重新走 runtime
! stride 地址并形成 masked gather；传播正确时应是 unit-stride vector load。
module contig_pointer_firstprivate_sve
  implicit none
contains
  ! 非默认下界 -3 同时验证“连续”不会错误删除 descriptor 的下界修正。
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

! 只检查 outlined worker：这里才使用 FIRSTPRIVATE 的 p，而不是外层函数中
! 建立 pointer association 的代码。连续路径必须无 gather 并含 SVE load。
! CHECK-LABEL: define internal void @__nv_contig_pointer_firstprivate_sve_kernel_
! CHECK-NOT: llvm.masked.gather
! CHECK: load <vscale x 2 x double>
! CHECK-NOT: llvm.masked.gather
! CHECK: ret void
