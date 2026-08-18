# Part of the LLVM Project, under the Apache License v2.0 with LLVM Exceptions.
# See https://llvm.org/LICENSE.txt for license information.
# SPDX-License-Identifier: Apache-2.0 WITH LLVM-exception

build:
	@echo ------------------------------------ building test $(TEST)
	$(FC) $(FFLAGS) $(LDFLAGS) -O0 -Mx,218,0x2 $(SRC)/$(TEST).f90 -o $(TEST).o0.$(EXESUFFIX)
	$(FC) $(FFLAGS) $(LDFLAGS) -O3 -Mx,218,0x2 $(SRC)/$(TEST).f90 -o $(TEST).o3.$(EXESUFFIX)

run:
	@echo ------------------------------------ executing test $(TEST)
	./$(TEST).o0.$(EXESUFFIX)
	./$(TEST).o3.$(EXESUFFIX)

verify: ;
