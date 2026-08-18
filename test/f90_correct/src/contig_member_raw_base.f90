! Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
! See https://llvm.org/LICENSE.txt for license information.
! SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

module contig_member_raw_base_m
  implicit none

  type :: field
    real(8), pointer, contiguous :: pv(:, :, :, :)
  end type

  type :: field1
    real(8), pointer, contiguous :: pv(:)
  end type

  type :: field3
    real(8), pointer, contiguous :: pv(:, :, :)
  end type

contains

  subroutine kernel(qmt, out, ivar, ii, j, n)
    type(field), intent(in) :: qmt(:)
    real(8), intent(out) :: out(:)
    integer, intent(in) :: ivar, ii, j, n
    integer :: k

    do k = lbound(qmt(ivar)%pv, 1), ubound(qmt(ivar)%pv, 1)
      out(k - lbound(qmt(ivar)%pv, 1) + 1) = qmt(ivar)%pv(k, ii - 1, j, n)
    end do
  end subroutine

  subroutine kernel_rank1(qmt, out)
    type(field1), intent(in) :: qmt
    real(8), intent(out) :: out(:)
    integer :: k, lb

    lb = lbound(qmt%pv, 1)
    do k = lb, ubound(qmt%pv, 1) - 2
      out(k - lb + 1) = qmt%pv(k + 2)
    end do
  end subroutine

  subroutine kernel_rank3(qmt, out, j, n)
    type(field3), intent(in) :: qmt
    real(8), intent(out) :: out(:)
    integer, intent(in) :: j, n
    integer :: k, lb

    lb = lbound(qmt%pv, 1)
    do k = lb, ubound(qmt%pv, 1)
      out(k - lb + 1) = qmt%pv(k, j, n)
    end do
  end subroutine

  subroutine kernel_constant_first(qmt, value, ivar, ii, j, n)
    type(field), intent(in) :: qmt(:)
    real(8), intent(out) :: value
    integer, intent(in) :: ivar, ii, j, n

    value = qmt(ivar)%pv(0, ii, j, n)
  end subroutine

  subroutine kernel_reassociate(qmt, first, second, values)
    type(field1), intent(inout) :: qmt
    real(8), target, intent(inout) :: first(:), second(:)
    real(8), intent(out) :: values(2)

    qmt%pv => first
    values(1) = qmt%pv(1)
    qmt%pv => second
    values(2) = qmt%pv(1)
  end subroutine

end module

program p
  use contig_member_raw_base_m
  implicit none

  type(field) :: qmt(2)
  type(field1) :: qmt1
  type(field3) :: qmt3
  real(8), allocatable :: out(:)
  real(8), target :: backing1(8)
  real(8), target :: reassoc_first(4), reassoc_second(4)
  real(8) :: value, reassoc_values(2)
  integer :: k, a, b, c, idx, errors

  allocate(qmt(1)%pv(-2:4, 0:2, -1:1, 2:3))
  allocate(qmt(2)%pv(3:8, -3:0, 4:6, -2:1))

  idx = 0
  do c = lbound(qmt(1)%pv, 4), ubound(qmt(1)%pv, 4)
    do b = lbound(qmt(1)%pv, 3), ubound(qmt(1)%pv, 3)
      do a = lbound(qmt(1)%pv, 2), ubound(qmt(1)%pv, 2)
        do k = lbound(qmt(1)%pv, 1), ubound(qmt(1)%pv, 1)
          idx = idx + 1
          qmt(1)%pv(k, a, b, c) = 100000.0d0 + dble(idx)
        end do
      end do
    end do
  end do

  idx = 0
  do c = lbound(qmt(2)%pv, 4), ubound(qmt(2)%pv, 4)
    do b = lbound(qmt(2)%pv, 3), ubound(qmt(2)%pv, 3)
      do a = lbound(qmt(2)%pv, 2), ubound(qmt(2)%pv, 2)
        do k = lbound(qmt(2)%pv, 1), ubound(qmt(2)%pv, 1)
          idx = idx + 1
          qmt(2)%pv(k, a, b, c) = 200000.0d0 + dble(idx)
        end do
      end do
    end do
  end do

  errors = 0

  allocate(out(lbound(qmt(1)%pv, 1):ubound(qmt(1)%pv, 1)))
  call kernel(qmt, out, 1, 2, -1, 3)
  do k = lbound(qmt(1)%pv, 1), ubound(qmt(1)%pv, 1)
    if (out(k) /= qmt(1)%pv(k, 1, -1, 3)) errors = errors + 1
  end do
  deallocate(out)

  allocate(out(lbound(qmt(2)%pv, 1):ubound(qmt(2)%pv, 1)))
  call kernel(qmt, out, 2, -1, 5, 0)
  do k = lbound(qmt(2)%pv, 1), ubound(qmt(2)%pv, 1)
    if (out(k) /= qmt(2)%pv(k, -2, 5, 0)) errors = errors + 1
  end do
  deallocate(out)

  qmt1%pv(-3:4) => backing1
  do k = lbound(qmt1%pv, 1), ubound(qmt1%pv, 1)
    qmt1%pv(k) = 300000.0d0 + dble(k)
  end do
  allocate(out(ubound(qmt1%pv, 1) - lbound(qmt1%pv, 1) - 1))
  call kernel_rank1(qmt1, out)
  do k = lbound(qmt1%pv, 1), ubound(qmt1%pv, 1) - 2
    if (out(k - lbound(qmt1%pv, 1) + 1) /= qmt1%pv(k + 2)) errors = errors + 1
  end do
  deallocate(out)

  allocate(qmt3%pv(0:4, -2:0, 7:8))
  idx = 0
  do c = lbound(qmt3%pv, 3), ubound(qmt3%pv, 3)
    do b = lbound(qmt3%pv, 2), ubound(qmt3%pv, 2)
      do a = lbound(qmt3%pv, 1), ubound(qmt3%pv, 1)
        idx = idx + 1
        qmt3%pv(a, b, c) = 400000.0d0 + dble(idx)
      end do
    end do
  end do
  allocate(out(size(qmt3%pv, 1)))
  call kernel_rank3(qmt3, out, -1, 8)
  do k = lbound(qmt3%pv, 1), ubound(qmt3%pv, 1)
    if (out(k - lbound(qmt3%pv, 1) + 1) /= qmt3%pv(k, -1, 8)) errors = errors + 1
  end do
  deallocate(out)

  call kernel_constant_first(qmt, value, 1, 1, 0, 2)
  if (value /= qmt(1)%pv(0, 1, 0, 2)) errors = errors + 1

  do k = 1, size(reassoc_first)
    reassoc_first(k) = 500000.0d0 + dble(k)
    reassoc_second(k) = 600000.0d0 + dble(k)
  end do
  call kernel_reassociate(qmt1, reassoc_first, reassoc_second, reassoc_values)
  if (reassoc_values(1) /= reassoc_first(1)) errors = errors + 1
  if (reassoc_values(2) /= reassoc_second(1)) errors = errors + 1

  if (errors == 0) then
    print *, 'PASS'
  else
    print *, 'FAIL', errors
    stop 1
  end if
end program
