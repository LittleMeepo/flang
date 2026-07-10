# Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
# See https://llvm.org/LICENSE.txt for license information.
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

build:
	@echo ------------------------------------ building test $(TEST)
	$(FC) $(FFLAGS) $(LDFLAGS) -Mx,183,0x1000000 $(SRC)/$(TEST).f90 -o $(TEST).$(EXESUFFIX)

run:
	@echo ------------------------------------ executing test $(TEST)
	./$(TEST).$(EXESUFFIX)

verify: ;
