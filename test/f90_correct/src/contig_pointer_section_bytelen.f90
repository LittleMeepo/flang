! Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
! See https://llvm.org/LICENSE.txt for license information.
! SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

! 验证 CONTIGUOUS descriptor 的 SDSCCONTIG/BYTELEN 不变量。测试使用
! host-associated pointer，并在 contained routine 中把跨步 section 当作
! assumed-shape 实参传递，以触发 flang1 内联构造新 section descriptor。
!
! real(8) 路径要求静态 BYTELEN=8；deferred-length character 路径要求从
! runtime descriptor 保留实际 len=3，不能被错误固化成 0 或其它静态值。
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

  ! 构造元素 [1,3,5] 的跨步实参，触发 numeric descriptor copy。
  subroutine check_real_section()
    call consume_real(real_pointer(1:5:2))
  end subroutine

  ! 同时检查 section extent 和按 8-byte element stride 取得的第二个值。
  subroutine consume_real(values)
    real(8), intent(in) :: values(:)

    if (size(values) /= 3) errors = errors + 1
    if (values(2) /= 3.0d0) errors = errors + 1
  end subroutine

  ! 构造元素 ['abc','ghi']；元素长度来自 pointer 当前关联的 target。
  subroutine check_char_section()
    call consume_char(char_pointer(1:3:2))
  end subroutine

  ! size 验证 section 形状，len/value 验证动态 BYTE_LEN 被正确复制。
  subroutine consume_char(values)
    character(len=*), intent(in) :: values(:)

    if (size(values) /= 2) errors = errors + 1
    if (len(values) /= 3) errors = errors + 1
    if (values(2) /= 'ghi') errors = errors + 1
  end subroutine

end program
