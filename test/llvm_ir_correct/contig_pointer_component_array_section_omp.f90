! Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
! See https://llvm.org/LICENSE.txt for license information.
! SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

! REQUIRES: aarch64-registered-target
! REQUIRES: llvm-13

! RUN: %flang -O3 -fopenmp -S -emit-llvm -target aarch64-linux-gnu \
! RUN:   -march=armv8-a+sve -Mx,183,0x1000000 -mllvm \
! RUN:   -disable-llvm-optzns %s -o - | FileCheck %s --check-prefix=OLD
! RUN: %flang -O3 -fopenmp -S -emit-llvm -target aarch64-linux-gnu \
! RUN:   -march=armv8-a+sve -Mx,183,0x1000000 -Mx,218,0x1 -mllvm \
! RUN:   -disable-llvm-optzns %s -o - | FileCheck %s --check-prefix=META

! A forced width removes LLVM-version-specific cost decisions but does not
! override memory-dependence legality.  The old mode still rejects the copy
! loop, while the new mode may legally vectorize both lowered loops.
! RUN: %flang -O3 -fopenmp -S -target aarch64-linux-gnu \
! RUN:   -march=armv8-a+sve -Mx,183,0x1000000 -mllvm -force-vector-width=4 \
! RUN:   -Rpass=loop-vectorize -Rpass-missed=loop-vectorize \
! RUN:   -Rpass-analysis=loop-vectorize %s -o /dev/null 2>&1 \
! RUN: | FileCheck %s --check-prefix=OLD-VEC
! RUN: %flang -O3 -fopenmp -S -target aarch64-linux-gnu \
! RUN:   -march=armv8-a+sve -Mx,183,0x1000000 -Mx,218,0x1 -mllvm \
! RUN:   -force-vector-width=4 \
! RUN:   -Rpass=loop-vectorize -Rpass-missed=loop-vectorize \
! RUN:   -Rpass-analysis=loop-vectorize %s -o /dev/null 2>&1 \
! RUN: | FileCheck %s --check-prefix=NEW-VEC

module contig_pointer_component_array_section_omp
  implicit none

  type :: field
    real, pointer, contiguous :: pv(:, :)
  end type

  type :: field_list
    type(field), allocatable :: entries(:)
  end type

  type :: noncontiguous_field
    real, pointer :: pv(:, :)
  end type

contains

  subroutine update_sections(list, first, last)
    type(field_list), intent(inout) :: list
    integer, intent(in) :: first, last
    integer :: i

    !$omp parallel do private(i)
    do i = 1, 1
      list%entries(i)%pv(first:last, 2) = &
          list%entries(i)%pv(first:last, 1) + &
          2.0 * list%entries(i)%pv(first:last, 2)
      ! OLD-VEC: f90:[[# @LINE - 3]]:1: loop not vectorized: cannot identify array bounds
      ! OLD-VEC: f90:[[# @LINE - 4]]:1: vectorized loop
      ! NEW-VEC-NOT: f90:[[# @LINE - 5]]:1: loop not vectorized: cannot identify array bounds
      ! NEW-VEC-COUNT-2: f90:[[# @LINE - 6]]:1: vectorized loop
      ! NEW-VEC-NOT: f90:[[# @LINE - 7]]:1: loop not vectorized: cannot identify array bounds
    end do
    !$omp end parallel do
  end subroutine

  subroutine scale_section(item, first, last)
    type(field), intent(inout) :: item
    integer, intent(in) :: first, last

    item%pv(first:last, 1) = item%pv(first:last, 1) + 1.0
  end subroutine

  subroutine copy_noncontiguous(src, dst, n)
    type(noncontiguous_field), intent(in) :: src
    real, intent(out) :: dst(:)
    integer, intent(in) :: n
    integer :: i

    do i = 1, n
      dst(i) = src%pv(i, 1)
    end do
  end subroutine

end module

! The old raw-base switch does not enable scoped alias metadata.
! OLD-LABEL: define internal void @__nv_contig_pointer_component_array_section_omp_update_sections_
! OLD-NOT: !alias.scope
! OLD-NOT: !noalias
! OLD: ret void

! The outlined shared-variable slot, pointer descriptors, compiler-created
! array-assignment temporary, and pointer target use one complementary scope.
! META-LABEL: define internal void @__nv_contig_pointer_component_array_section_omp_update_sections_
! META: load ptr, ptr %{{.*}}Arg2{{.*}}!alias.scope ![[STORAGE_LIST:[0-9]+]]
! META: load float, ptr %{{.*}}, align 4{{.*}}!noalias ![[STORAGE_LIST]]
! META: load ptr, ptr %"entries$f$p_{{[0-9]+}}"{{.*}}!alias.scope ![[STORAGE_LIST]]
! META: store float %{{.*}}, ptr %{{.*}}{{.*}}!alias.scope ![[STORAGE_LIST]]
! META: load ptr, ptr %"entries$f$p_{{[0-9]+}}"{{.*}}!alias.scope ![[STORAGE_LIST]]
! META: load float, ptr %{{.*}}{{.*}}!alias.scope ![[STORAGE_LIST]]
! META: store float %{{.*}}, ptr %{{.*}}{{.*}}!noalias ![[STORAGE_LIST]]
! META: ret void

! A second function gets a distinct scope.  This prevents inlining/LTO from
! pairing a caller expression temporary with a callee pointer target.
! META-LABEL: define void @contig_pointer_component_array_section_omp_scale_section_
! META-NOT: ![[STORAGE_LIST]]
! META: load {{.*}}!alias.scope ![[SECOND_STORAGE_LIST:[0-9]+]]
! META-NOT: ![[STORAGE_LIST]]
! META: ret void

! A noncontiguous pointer component is outside this optimization.
! META-LABEL: define void @contig_pointer_component_array_section_omp_copy_noncontiguous_
! META-NOT: !alias.scope
! META-NOT: !noalias
! META: ret void

! META: ![[STORAGE_LIST]] = !{![[STORAGE_SCOPE:[0-9]+]]}
! META: ![[STORAGE_SCOPE]] = distinct !{![[STORAGE_SCOPE]], ![[STORAGE_DOMAIN:[0-9]+]], !"flang.contiguous.pointer.component.compiler.storage"}
! META: ![[STORAGE_DOMAIN]] = distinct !{![[STORAGE_DOMAIN]], !"flang.contiguous.pointer.component.storage.domain"}
! META: ![[SECOND_STORAGE_LIST]] = !{![[SECOND_STORAGE_SCOPE:[0-9]+]]}
! META: ![[SECOND_STORAGE_SCOPE]] = distinct !{![[SECOND_STORAGE_SCOPE]], ![[SECOND_STORAGE_DOMAIN:[0-9]+]], !"flang.contiguous.pointer.component.compiler.storage"}
! META: ![[SECOND_STORAGE_DOMAIN]] = distinct !{![[SECOND_STORAGE_DOMAIN]], !"flang.contiguous.pointer.component.storage.domain"}
