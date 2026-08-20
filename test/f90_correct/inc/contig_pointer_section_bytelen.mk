# Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
# See https://llvm.org/LICENSE.txt for license information.
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

# 该回归必须在 -O2 下运行：flang1 的 section inline/outconv 路径会在此
# 优化级别展开 descriptor 拷贝，正是 SDSCCONTIG 与 BYTELEN 配对的消费点。
build:
	@echo ------------------------------------ building test $(TEST)
	$(FC) $(FFLAGS) $(LDFLAGS) -O2 $(SRC)/$(TEST).f90 -o $(TEST).$(EXESUFFIX)

# 同一个可执行文件同时验证静态 real(8) byte length 和动态 character length。
run:
	@echo ------------------------------------ executing test $(TEST)
	./$(TEST).$(EXESUFFIX)

verify: ;
