CC      = gcc
CFLAGS  = -std=c11 -O2 -Wall -Wextra -Wpedantic

inflate: inflate.c
	$(CC) $(CFLAGS) -o $@ $<

test: inflate
	t/run.sh ./inflate
	@$(MAKE) --no-print-directory overread

# A decompressor parses untrusted bytes, so the same tests have to pass with
# the sanitizers on. Separate binary so `make test` stays fast.
#
# exitcode=86 is load-bearing, not decoration. By default a sanitizer abort
# exits 1, and t/run.sh cannot tell that apart from the clean "exit 1, rejected
# this stream" it is asserting - so test-asan silently could not fail. UBSan
# needs halt_on_error too, because it only prints and keeps going otherwise.
SANOPT = ASAN_OPTIONS=exitcode=86 \
	 UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1:exitcode=86

test-asan: inflate.c
	$(CC) -std=c11 -g -O1 -fsanitize=address,undefined -fno-omit-frame-pointer \
		-Wall -Wextra -Wpedantic -o inflate-asan inflate.c
	$(SANOPT) t/run.sh ./inflate-asan

# A buffer larger than its data turns the sanitizer off, and the decoder's
# window is exactly that shape: the ring is 32768 bytes from the first byte
# decoded, and the valid data is however much has been written, so a read past
# the data stays inside the allocation and ASan has nothing to report. Twenty-
# one buffers in fifteen sibling repositories were caught by this and not one
# was found by a sanitizer. It is not about storage class: a read one byte past
# the data was measured blind in a 32K heap block, in a standalone static array
# and in a fixed member of a static struct alike. What ASan sees is a read that
# leaves the object, so the fix is to make the object end where the data does.
#
# This measures it rather than reasoning about it. The same source is built
# twice with the same planted read of w[have], one byte past the data:
#
#   plain ring, 32768 bytes holding 4000      no diagnostic, exit 0
#   ring sized to the bytes written           heap-buffer-overflow, exit 86
#
# Only the second is asserted. The first is reported with whatever it actually
# did, because a sanitizer that starts seeing it is good news and should not
# turn this red.
#
# A third build runs the exact sizing with no planted read and has to come out
# CLEAN, and that one is not ceremony either: exit 86 means "the sanitizer said
# something", so without it any mutation that makes the exactly sized ring
# misbehave satisfies this target instead of failing it. Deleting the growth
# step entirely was measured doing exactly that.
#
# exit 86 and not a grep for the report text: the convention test-asan uses,
# so "the sanitizer reported something" cannot be confused with a segfault
# (139), a usage error (2) or a clean refusal (1).
SANCC = $(CC) -std=c11 -g -O1 -fsanitize=address,undefined \
	-fno-omit-frame-pointer -Wall -Wextra -Wpedantic

overread: inflate.c
	@set -e; mkdir -p t/tmp; head -c 4000 inflate.c > t/tmp/over.in; \
	gzip -6 -c < t/tmp/over.in > t/tmp/over.gz; \
	$(SANCC) -DINFLATE_PLANT_OVERREAD -o t/tmp/over-blind inflate.c; \
	$(SANCC) -DINFLATE_PLANT_OVERREAD -DINFLATE_WINDOW_EXACT \
		-o t/tmp/over-seen inflate.c; \
	$(SANCC) -DINFLATE_WINDOW_EXACT -o t/tmp/over-clean inflate.c; \
	$(SANOPT) t/tmp/over-blind -d < t/tmp/over.gz >/dev/null 2>&1 \
		&& b=0 || b=$$?; \
	$(SANOPT) t/tmp/over-seen -d < t/tmp/over.gz >/dev/null 2>&1 \
		&& s=0 || s=$$?; \
	if [ $$b -eq $$s ]; then \
		echo "FAIL [overread] both builds exited $$b, so this target is not"; \
		echo "     measuring anything. Either the planted read has drifted to"; \
		echo "     somewhere both builds can see (check the have < WIN guard),"; \
		echo "     or the sanitizer has started seeing a read that stays"; \
		echo "     inside an allocation, which would be news worth having."; \
		exit 1; \
	fi; \
	echo "[overread] 32768-byte ring: the read past the data is invisible (exit $$b)"; \
	$(SANOPT) t/tmp/over-clean -d < t/tmp/over.gz | cmp - t/tmp/over.in \
		&& c=0 || c=$$?; \
	if [ $$c -ne 0 ]; then \
		echo "FAIL [overread] the exactly sized window does not decode"; \
		echo "     cleanly (exit $$c), so the exit 86 below says nothing"; \
		echo "     about the planted read."; \
		exit 1; \
	fi; \
	echo "[overread] ring sized to the data, no plant: decodes clean"; \
	if [ $$s -eq 86 ]; then \
		echo "[overread] ring sized to the data: reported, exit 86"; \
	else \
		echo "FAIL [overread] the read one byte past the data is invisible even"; \
		echo "     with the window sized exactly (exit $$s). Every ASan result"; \
		echo "     over the decoder's window is then worth less than it looks."; \
		exit 1; \
	fi

# The whole suite through a window allocated to the bytes actually written, so
# the sanitizer can see the ring's boundaries for every fixture rather than
# only for the planted read above. Deliberately not part of `make test`: the
# exact sizing reallocs once per byte for the first 32K of every member, which
# costs 2m14 against 21s for test-asan. It has found nothing so far, which is
# a result and not a reassurance.
test-exact: inflate.c
	$(SANCC) -DINFLATE_WINDOW_EXACT -o inflate-exact inflate.c
	$(SANOPT) t/run.sh ./inflate-exact

clean:
	rm -f inflate inflate-asan inflate-exact
	rm -rf t/tmp

.PHONY: test test-asan test-exact overread clean
