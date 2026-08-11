! Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
! See https://llvm.org/LICENSE.txt for license information.
! SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

module contig_pointer_component_alias_scope_m
  implicit none

  type :: field
    real(8), pointer, contiguous :: pv(:)
  end type

contains

  subroutine overlapping_assignment(item)
    type(field), intent(inout) :: item

    ! Intrinsic assignment must behave as though the right hand side were
    ! evaluated before the overlapping left hand side is defined.
    item%pv(2:9) = item%pv(1:8)
  end subroutine

  subroutine reassociate_between_assignments(item, first, second, out)
    type(field), intent(inout) :: item
    real(8), target, intent(in) :: first(:), second(:)
    real(8), intent(out) :: out(:)

    item%pv => first
    out = item%pv
    item%pv => second
    out = out + item%pv
  end subroutine

  subroutine associate_expression_temporary(item, temporary, out)
    type(field), intent(inout) :: item
    real(8), target, intent(in) :: temporary(:)
    real(8), intent(out) :: out(:)

    ! The association is used only while the expression temporary is alive.
    ! Function-local alias scopes must not be merged if this call is inlined.
    item%pv => temporary
    out = item%pv
  end subroutine

end module

program p
  use contig_pointer_component_alias_scope_m
  implicit none

  type(field) :: item
  real(8), target :: backing(9), first(8), second(8)
  real(8) :: original(9), out(8)
  integer :: i, errors

  do i = 1, size(backing)
    backing(i) = 700000.0d0 + dble(i)
  end do
  original = backing

  item%pv(1:9) => backing
  call overlapping_assignment(item)

  errors = 0
  if (backing(1) /= original(1)) errors = errors + 1
  do i = 1, 8
    if (backing(i + 1) /= original(i)) errors = errors + 1
  end do

  do i = 1, 8
    first(i) = 800000.0d0 + dble(i)
    second(i) = 900000.0d0 + dble(i)
  end do
  call associate_expression_temporary(item, first + second, out)
  do i = 1, 8
    if (out(i) /= first(i) + second(i)) errors = errors + 1
  end do

  call reassociate_between_assignments(item, first, second, out)
  do i = 1, 8
    if (out(i) /= first(i) + second(i)) errors = errors + 1
  end do

  if (errors == 0) then
    print *, 'PASS'
  else
    print *, 'FAIL', errors
    stop 1
  end if
end program
