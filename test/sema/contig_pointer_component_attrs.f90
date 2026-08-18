!
! Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
! See https://llvm.org/LICENSE.txt for license information.
! SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception
!

! Ensure lowering preserves CONTIGUOUS on the hidden data pointer and marks
! the pointer-component descriptor as contiguous with a unit-stride leading
! dimension.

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

  logical function has_target(q)
    type(field), intent(in) :: q

    has_target = associated(q%pv)
  end function
end module
