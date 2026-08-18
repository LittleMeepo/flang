! Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
! See https://llvm.org/LICENSE.txt for license information.
! SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

program contig_pointer_section_bytelen
  implicit none

  integer :: errors
  real(8), pointer, contiguous :: real_pointer(:)
  real(8), target :: real_target(5)
  character(len=:), pointer, contiguous :: char_pointer(:)
  character(len=3), target :: char_target(3)

  errors = 0
  real_target = [1.0d0, 2.0d0, 3.0d0, 4.0d0, 5.0d0]
  char_target = ['abc', 'def', 'ghi']
  real_pointer => real_target
  char_pointer => char_target

  call check_real_section()
  call check_char_section()

  if (errors == 0) then
    print *, 'PASS'
  else
    print *, 'FAIL', errors
    stop 1
  end if

contains

  subroutine check_real_section()
    call consume_real(real_pointer(1:5:2))
  end subroutine

  subroutine consume_real(values)
    real(8), intent(in) :: values(:)

    if (size(values) /= 3) errors = errors + 1
    if (values(2) /= 3.0d0) errors = errors + 1
  end subroutine

  subroutine check_char_section()
    call consume_char(char_pointer(1:3:2))
  end subroutine

  subroutine consume_char(values)
    character(len=*), intent(in) :: values(:)

    if (size(values) /= 2) errors = errors + 1
    if (len(values) /= 3) errors = errors + 1
    if (values(2) /= 'ghi') errors = errors + 1
  end subroutine

end program
