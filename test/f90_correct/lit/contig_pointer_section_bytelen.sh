# Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
# See https://llvm.org/LICENSE.txt for license information.
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

# 通过 f90_correct 的 runmake 框架编译并执行 runtime test。源码必须真正运行，
# 因为该回归验证的是传递跨步 section 后 descriptor 中 size/byte_len 的值，
# 单纯检查编译成功或 IR 中出现某个字段不足以证明运行时语义正确。

# RUN: env KEEP_FILES=%keep FLAGS=%flags TEST_SRC=%/s MAKE_FILE_DIR=%/S/.. bash %/S/runmake | tee %/t
# RUN: cat %t | FileCheck %S/runmake
