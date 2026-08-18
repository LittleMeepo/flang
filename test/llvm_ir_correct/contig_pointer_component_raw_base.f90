! Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
! See https://llvm.org/LICENSE.txt for license information.
! SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

! REQUIRES: aarch64-registered-target
! REQUIRES: llvm-13

! RUN: %flang -O2 -S -emit-llvm -target aarch64-linux-gnu -march=armv8-a+sve -Mx,218,0x2 %s -o - | FileCheck %s --check-prefix=IR
! RUN: %flang -O3 -S -target aarch64-linux-gnu -march=armv8-a+sve -Mx,218,0x2 %s -o - | FileCheck %s --check-prefix=ASM
! RUN: %flang -O2 -S -emit-llvm -target aarch64-linux-gnu -march=armv8-a+sve %s -o - | FileCheck %s --check-prefix=NO-RAW
! RUN: %flang -O2 -S -emit-llvm -target aarch64-linux-gnu -march=armv8-a+sve -Mx,183,0x1000000 %s -o - | FileCheck %s --check-prefix=NO-RAW

module contig_pointer_component_raw_base
  implicit none

  type :: contig_field
    real(8), pointer, contiguous :: pv(:, :, :, :)
  end type

  type :: noncontig_field
    real(8), pointer :: qv(:, :, :, :)
  end type

contains

  subroutine contig_kernel(qmt, a, b, n, ii, j, ivar)
    type(contig_field), intent(in) :: qmt(:)
    real(8), intent(in) :: a(:)
    real(8), intent(out) :: b(:)
    integer, intent(in) :: n, ii, j, ivar
    integer :: k

    do k = 1, n
      b(k) = a(k) * qmt(ivar)%pv(k, ii - 1, j, 1)
    end do
  end subroutine

  subroutine noncontig_kernel(qmt, a, b, n, ii, j, ivar)
    type(noncontig_field), intent(in) :: qmt(:)
    real(8), intent(in) :: a(:)
    real(8), intent(out) :: b(:)
    integer, intent(in) :: n, ii, j, ivar
    integer :: k

    do k = 1, n
      b(k) = a(k) * qmt(ivar)%qv(k, ii - 1, j, 1)
    end do
  end subroutine
end module

! IR-LABEL: define void @contig_pointer_component_raw_base_contig_kernel_
! IR: %[[DATA:[0-9]+]] = load ptr, ptr {{.*}}
! IR: %[[LMULT2_BASE:[0-9]+]] = getelementptr i8, ptr %qmt, i64 -112
! IR: %[[LMULT2_ADDR:[0-9]+]] = getelementptr i8, ptr %[[LMULT2_BASE]], i64 %[[MEMBER_OFFSET:[0-9]+]]
! IR: %[[LMULT2:[0-9]+]] = load i64, ptr %[[LMULT2_ADDR]]
! IR: %[[LMULT3_BASE:[0-9]+]] = getelementptr i8, ptr %qmt, i64 -64
! IR: %[[LMULT3_ADDR:[0-9]+]] = getelementptr i8, ptr %[[LMULT3_BASE]], i64 %[[MEMBER_OFFSET]]
! IR: %[[LMULT3:[0-9]+]] = load i64, ptr %[[LMULT3_ADDR]]
! IR: %[[LMULT4_BASE:[0-9]+]] = getelementptr i8, ptr %qmt, i64 -16
! IR: %[[LMULT4_ADDR:[0-9]+]] = getelementptr i8, ptr %[[LMULT4_BASE]], i64 %[[MEMBER_OFFSET]]
! IR: %[[LMULT4:[0-9]+]] = load i64, ptr %[[LMULT4_ADDR]]
! IR: %[[LBASE_BASE:[0-9]+]] = getelementptr i8, ptr %qmt, i64 -216
! IR: %[[LBASE_ADDR:[0-9]+]] = getelementptr i8, ptr %[[LBASE_BASE]], i64 %[[MEMBER_OFFSET]]
! IR: %[[LBASE:[0-9]+]] = load i64, ptr %[[LBASE_ADDR]]
! IR: %[[OUTER_BYTES:[0-9]+]] = shl i64 %{{[0-9]+}}, 3
! IR: %[[ADJUSTED_BASE:[0-9]+]] = getelementptr i8, ptr %[[DATA]], i64 %[[OUTER_BYTES]]
! IR: vector.body:
! IR: %[[INDEX:.*]] = phi i64
! IR: getelementptr double, ptr %[[ADJUSTED_BASE]], i64 %[[INDEX]]

! The transformation is opt-in on its dedicated XBIT. Neither the default nor
! the pre-existing POWER fast-math bit may form the adjusted raw base.
! NO-RAW-LABEL: define void @contig_pointer_component_raw_base_contig_kernel_
! NO-RAW: %[[NO_RAW_DATA:[0-9]+]] = load ptr, ptr {{.*}}
! NO-RAW-NOT: getelementptr i8, ptr %[[NO_RAW_DATA]], i64 %{{[0-9]+}}
! NO-RAW: vector.body:

! IR-LABEL: define void @contig_pointer_component_raw_base_noncontig_kernel_
! IR: %[[STRIDE_BASE:[0-9]+]] = getelementptr i8, ptr %qmt, i64 -160
! IR: %[[STRIDE_ADDR:[0-9]+]] = getelementptr i8, ptr %[[STRIDE_BASE]], i64 %{{[0-9]+}}
! IR: %[[NONCONTIG_STRIDE:[0-9]+]] = load i64, ptr %[[STRIDE_ADDR]]
! IR: %[[NONCONTIG_IV:.*]] = phi i64
! IR: %[[SCALED_IV:[0-9]+]] = mul nsw i64 %[[NONCONTIG_STRIDE]], %[[NONCONTIG_IV]]
! IR: %[[REASSOCIATED:.*]] = add i64 %[[SCALED_IV]], %{{.*}}
! IR: %[[BYTE_OFFSET:[0-9]+]] = mul nsw i64 %[[REASSOCIATED]], %{{.*}}
! IR: getelementptr i8, ptr {{.*}}, i64 %[[BYTE_OFFSET]]

! ASM-LABEL: contig_pointer_component_raw_base_contig_kernel_:
! ASM: ldur {{x[0-9]+}}, [{{x[0-9]+}}, #-112]
! ASM: ldur {{x[0-9]+}}, [{{x[0-9]+}}, #-64]
! ASM: ldur {{x[0-9]+}}, [{{x[0-9]+}}, #-16]
! ASM: ldur {{x[0-9]+}}, [{{x[0-9]+}}, #-216]
! ASM: ldr [[DATA_REG:x[0-9]+]], [{{x[0-9]+}}]
! ASM: // %bb.{{[0-9]+}}:{{.*}}%vector.memcheck
! ASM: lsl {{x[0-9]+}}, {{x[0-9]+}}, #3
! ASM: lsl {{x[0-9]+}}, {{x[0-9]+}}, #3
! ASM: lsl [[OUTER_REG:x[0-9]+]], {{x[0-9]+}}, #3
! ASM: {{[.]LBB[0-9_]+}}:{{.*}}%vector.ph
! ASM: add [[ADJUSTED_REG:x[0-9]+]], [[DATA_REG]], [[OUTER_REG]]
! ASM: [[VECTOR_LOOP:[.]LBB[0-9_]+]]:{{.*}}%vector.body
! ASM: ld1d { {{z[0-9]+}}.d }, {{p[0-9]+}}/z, {{\[}}[[ADJUSTED_REG]], {{x[0-9]+}}, lsl #3{{\]}}
