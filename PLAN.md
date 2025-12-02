# PLAN

## Contract

One C11 file and a CLI. `inflate < X > X.gz` writes a gzip (RFC 1952) stream
wrapping DEFLATE (RFC 1951). `inflate -d < X.gz > X` reads one back. stdin to
stdout only, no file arguments, no zlib, no third-party code of any kind. Both
directions must handle every input shape: empty, one byte, incompressible,
highly repetitive, and larger than a megabyte.

## Hard invariant

**`gzip -d` accepts everything we emit, and we decode everything `gzip` emits,
at every level, byte for byte.**

Nothing else in this project is worth anything if that is false. Ratio is a
preference; speed is a preference; interoperability is the product. A violation
is a failed project instead of something to triage. Secondary but non-negotiable. No
input, however malformed, may make the decoder read or write out of bounds:
`exit 1` with a message is the only acceptable response to garbage.

## Oracle

Ranked by how little control I have over them, most independent first:

1. `/usr/bin/gzip`: a GPL implementation written by other people against
   the same RFCs, with no shared code and no shared assumptions. Both
   directions are checked against it. This is the only judge whose agreement
   means anything, and where it disagrees with me, I am wrong.
2. The RFCs themselves: 1951 and 1952. Authoritative but inert: they cannot
   tell me I misread them, exactly the failure that matters.
3. AddressSanitizer / UBSan / valgrind: independent of my intent but not of
   my test inputs; they only see the paths something else drove them down.
4. Mutation testing: delete one defensive check, confirm the suite goes
   red. Judges the tests, not the code, and catches the suite agreeing
   with itself.
5. Our own round trip: weakest, and listed only for completeness. Both
   sides are mine, so a shared misunderstanding passes silently. It exists to
   catch regressions, never to establish correctness.

## Non-goals

- zlib/RFC 1950 framing, raw headerless DEFLATE, or the zip container.
- Streaming as an interface: no `-c` chunked API, no callbacks, stdin to
  stdout only. The decoder's output does stream through the 32K window as of
  item 23, because the alternative was needing 10GB of RAM for a 10GB member,
  and milestone 2 is taking the rest of it. What stays out of scope is a
  caller-driven streaming API.
- Beating gzip on ratio or speed. Being *accepted by* gzip is the goal.
- File arguments, `-k`, `-f`, timestamp or filename preservation, `-1`..`-9`
  actually selecting anything.
- Optimal length-limited Huffman (package-merge). Over-long codes are brought
  into range by halving frequencies, which is correct but not optimal.
- Threads, SIMD, or any platform beyond x86-64 Linux.

## Commit sequence

- [x] 01 decoder skeleton: buffer, CRC-32, bit reader, gzip framing, stored blocks
      why: the smallest thing that decodes a whole member end to end, so the
      framing and checksum are under test before Huffman can hide a bug in them.
- [x] 02 decoder: RFC 1951 tables, canonical Huffman, fixed-Huffman blocks
      why: fixed blocks exercise the tree decoder and both extra-bit tables with
      no tree-reading code in the way.
- [x] 03 decoder: dynamic Huffman blocks
      why: this is what gzip actually emits at every level, so until it works
      the oracle cannot be consulted at all.
- [x] 04 decoder: optional gzip header fields and concatenated members
      why: gzip sets FNAME whenever it compresses a file, and `cat a.gz b.gz`
      is a legal stream; refusing either would fail interoperability.
- [x] 05 tests: fixtures and the gzip -1..-9 oracle, plus `make test`
      why: half the hard invariant becomes checkable the moment the decoder is
      complete; no reason to wait for the encoder.
- [x] 06 tests: handcrafted FEXTRA/FCOMMENT/FHCRC members
      why: the gzip CLI never emits those, so without hand-built members three
      header branches are dead code in every run.
- [x] 07 tests: eight malformed streams must exit exactly 1
      why: "nonzero" is not good enough, because a segfault is also nonzero.
- [x] 08 tests: nine hand-built streams that each violate exactly one rule
      why: random mutation missed the `dist > o->n` check entirely; narrow
      checks need narrow tests.
- [x] 09 Makefile: test-asan target
      why: a decompressor parses hostile bytes, so the suite has to run again
      with the sanitizers on.
- [x] 10 tests: 300 mutated valid streams must not crash
      why: cheap breadth over the paths no hand-written case thought of.
- [x] 11 encoder: gzip framing with stored blocks only
      why: proves the framing, CRC and ISIZE we *write* against gzip -d before
      any Huffman coding exists to be blamed.
- [x] 12 tests: ours -> gzip -d, round trip, concatenated members
      why: completes the hard invariant; passes with a stored-only encoder,
      which is the point - correctness first, ratio second.
- [x] 13 encoder: LZ77 hash chains, fixed Huffman, per-block type chooser
      why: the first commit that actually compresses, and the stored-block
      escape is what keeps random data from growing 5%.
- [x] 14 tests: ratio sanity
      why: a regression to "store everything" would pass all 144 correctness
      assertions, so one test has to care about size.
- [x] 15 fix: give each suite run its own scratch directory
      why: two concurrent runs wiped each other's fixtures and reported 39
      bogus failures; `make -j test test-asan` could never have worked.
- [x] 16 fix: free both buffers on the error paths
      why: every rejected stream leaked 192KB, and LeakSanitizer had been
      reporting it unseen for the entire project.
- [x] 17 fix: a sanitizer abort must not look like a clean rejection
      why: ASan exits 1, exactly what the reject tests assert, so
      test-asan could not fail. It silently had not been failing.
- [x] 18 docs: README, PLAN, LICENSE
      why: last, so they describe what was built, not what was hoped.

### Milestone 1 - make the encoder competitive

- [x] 19 dynamic Huffman in the encoder
      why: the single largest gap. Fixed codes cost ~1.35x gzip -6 on text and
      ~2.8x on highly repetitive input, and no amount of better matching fixes
      that; the symbol frequencies have to reach the tree.
      done: 1.30x -> 1.01x on text, 2.80x -> 1.13x on repetitive input. Found
      that no fixture reached a tree deeper than 14 bits, so deleting the
      15-bit limiter left the suite green; the fixture that forces it is now
      in t/run.sh. Also found the README claiming byte-identical output to
      gzip -9 on random input, which was only ever identical in size.
- [x] 20 lazy match evaluation
      why: greedy matching takes the first long match even when starting one
      byte later would be longer. Classic ~3-5% for about fifteen lines, and
      with the trees now fitted per block the match search is what the whole
      remaining gap is made of: 1.13x on repetitive input, 1.22x on zeros.
      done: 3.9% on text, which takes it from 1.013x of gzip -6 to 0.973x,
      smaller than gzip's own output. 0.3% on the 10MB corpus, and nothing at
      all on the repetitive, zeros and every-byte fixtures, whose matches all
      run to the 258-byte cap so there is no longer match to look for. Costs
      1.18x the encode time, because the match search now runs twice at every
      position that found one. The ratio bound on text went from 120% to 100%,
      which is the only value that separates lazy from greedy; one mutant
      survives (>= instead of >) and is documented in the README,
      not chased with a brittle bound.
- [x] 21 wire `-1`..`-9` to CHAIN and the lazy threshold
      why: those flags currently parse and lie. Either make them mean
      something or remove them. Raised in value by item 20: lazy matching
      costs 1.18x the encode time for 3.9% on text and 0% on anything whose
      matches saturate, so there is now a real reason to want it off, and
      -1..-3 is where that belongs.
      done: chain limits 4 to 1024, lazy matching off for -1..-3 and on from
      -4 up, default 6 because that is gzip's and this is a drop-in. 26382
      bytes at -1 to 13297 at -9 on the project's own source, against 13880
      for gzip -6. Four assertions: gzip -d accepts all nine levels, size
      never grows as the level rises, -1 is STRICTLY larger than -9, and no
      level equals -6.
      The strict comparison is the one that matters. While the flags were
      ignored every level produced identical output, and identical output is
      non-increasing, so a monotonicity check on its own would have been
      green for a program where the flags did nothing, exactly the
      state this item existed to fix. Reverting the wiring now fails that one
      assertion by name.
- [x] 22 choose block boundaries by cost, not at a fixed 32KB
      why: with dynamic trees in place, a block should end where the symbol
      distribution changes, not on a round number.
      done: tokens accumulate in chunks of 4096 tokens or 8192 input bytes,
      and a chunk starts a new block when pricing it separately beats folding
      it into the block in progress. On the suite's own fixtures: 20 copies of
      inflate.c 214648 -> 213172 against gzip -6's 217870, the same file twice
      659KB apart 427763 -> 424737 against 434443, 30000 repeated lines
      4440 -> 3915 against 3916, 100KB of zeros 161 -> 132 against 132, 70000
      A's 129 -> 104 against 104, every byte value x400 805 -> 743 against 739,
      text/random/text 1630731 -> 1627075 against 1640550, 1.2MB of urandom
      1200203 -> 1200118 against 1200203. A 7.3MB tar of /usr/include goes
      1631836 -> 1626345 against 1632111, and 400 files from /usr/include,
      /usr/share/doc and /usr/bin go 24095673 -> 24005928 against 24144768.
      Ten of those 400 came out BIGGER, by 1 to 58 bytes, worst 0.44% on a
      13KB HTML file: the search is greedy one chunk deep. A margin requiring
      the cut to clear a threshold was measured and made every corpus worse.
      Encoding is 4% slower.
      Two things the tokens-only version got wrong, both measured rather than
      reasoned: a chunk bounded by token count alone covers half a megabyte
      when matches are long, which put boundaries nowhere near the change of
      distribution and cost 3.5% on repetitive text, and a block that can now
      outgrow 65535 bytes has to split its stored form, which the LEN field
      cannot express otherwise.
      The suite grew a DEFLATE block walker (7 assertions) that measures the
      shape of our own output: it has to reproduce the input from the blocks
      it claims to find before any of its numbers count. The previous encoder
      fails 5 of the suite's assertions, among them a block spanning more than
      65536 bytes and a cut within 8192 bytes of each distribution change, at
      offsets deliberately placed as far from a 32768-byte grid as possible.
      Found that "sizes never grow as the level rises" was false before this
      change and is more false after it: 6 of 480 level pairs over 60 real
      files grow, worst 0.18%, against 2 of 480 at 0.029% before. It had
      passed only because the one fixture it runs on is 20 copies of
      inflate.c and happened not to be such a case; editing a comment in this
      file broke it. The bound is 0.5% now.
      Also found that the two dynamic-header terms in the cost model were
      untestable from outside: deleting them changed no assertion. The encoder
      now counts the bits it writes and dies if they differ from the price the
      boundary search paid, which kills both.

### Milestone 2 - stop holding whole files in memory

- [x] 23 stream the decoder through a 32K ring buffer
      why: output currently grows without bound, so a 10GB member needs 10GB.
      The window is 32K; nothing older is reachable.
      done: output goes through a 32768-byte ring and leaves as the ring
      fills. Peak RSS decoding a 1GB member of zeros: 1050964 KB -> 2404 KB,
      and 256MB of repeated text 264244 KB -> 2144 KB. On 100MB of urandom it
      is 206148 KB -> 103776 KB, because the input is still read whole; what
      is left is linear in the compressed size and constant in the
      decompressed size, and the remaining half is marked as a shortcut in
      main rather than claimed.
      Output is byte-identical to the buffered decoder for all 120 streams
      both versions accept (12 fixtures x 9 levels, 10 boundary streams, a
      concatenated pair, one mutant). Of 428 both refuse, the new one writes
      the prefix it had decoded in 306 where the old one wrote nothing.
      Found a real bug on the way, which is why the window is per-member
      state: the bounds check was dist > o->n against the whole output, so a
      back-reference in member 2 could reach into member 1. gzip -d refuses
      such a stream and this decoder produced three bytes and exited 0. It is
      case ten of the hand-built set now; no gzip output reaches it.
      Took incremental CRC-32 and a per-member byte count with it, which was
      item 25's decoder half: a streaming decoder cannot checksum a buffer it
      no longer has. 25 is now the encoder's half alone.
      The boundary cases were built rather than hoped for, and the decoder
      counts what the corpus reaches so the assertions cannot pass vacuously:
      over the corpus at -9, 500463 matches, 7296 overlapping, 139 copies
      wrapping on the read side, 163 on the write side, 72 of 73 stored
      blocks spanning the wrap, and 0 at a distance of exactly 32768, which
      the corpus CANNOT reach because zlib's matcher stops at 32506. Ten
      hand-built valid streams reach it 3 times and cover each of the other
      cases; gzip -d has to agree with the expected bytes for all ten.
      23 mutants: 20 killed, 3 survivors recorded in the README. Three of the
      20 died only after the suite was strengthened, and those are the
      interesting ones. Checking the distance against WIN rather than against
      the member, and not clearing the history between members, both leave
      every stream refused, by the CRC-32, after the ring has been copied out
      of; they die once the hand-built streams assert WHICH rule was broken
      rather than only exit 1. The same change killed all three mutants this
      README had listed as surviving for months.
      Deleting the exact-window growth step PASSED the first `make overread`,
      because any sanitizer report at all exits 86 and that was all the gate
      asked. It now also requires the exactly sized build to decode cleanly
      and the two planted builds to disagree.
      The ring is the sanitizer blind spot in its purest form: 32768 bytes
      allocated, `have` bytes valid, so a read past the data stays inside the
      allocation. Measured, with the same planted read: invisible in the
      plain build, heap-buffer-overflow in the exactly sized one. Storage
      class is not the axis, which four planted reads in a scratch program
      settled: over-allocated heap, a standalone static array and a fixed
      member of a static struct are all blind one byte past the data.
      Also found that the text fixture has quietly changed character. It is
      twenty copies of inflate.c, which has grown past 32768 bytes, so the
      copies no longer match each other: 37:1 has become 3:1 and the ratio
      bound's margin has gone from 2.7% to 0.23%. That killed the documented
      lazy-matcher survivor by accident, and it will keep happening while a
      fixture is built out of the repository.
- [ ] 24 stream the encoder, replacing prev[] with a window-sized ring
      why: `prev[]` is one slot per input byte, so compressing costs 4N on top
      of the input. A ring makes it constant.
- [ ] 25 incremental CRC-32 and ISIZE in the encoder, and read the input in
      pieces instead of whole
      why: the decoder's half of this came with item 23, because a streaming
      decoder cannot checksum a buffer it no longer holds. What is left is the
      encoder, which still calls crc32b over the whole input at the end, and
      the input read in main, which is now the only reason decoding a 10GB
      member needs 10GB of anything. Both are marked as shortcuts in the
      source.

### Milestone 3 - close the testing gaps the mutation sweep found

- [ ] 26 size the input buffer exactly, so the stored-length overread is SEEN
      and not merely caught
      why: all three of those mutants die now, and this item is no longer
      about them. Asserting the diagnosis on the hand-built streams (item 23)
      kills the stored-length check, the EOB check and the
      repeat-with-no-previous check, because a decoder that has lost a bounds
      check is still refused by the CRC-32 a moment later and the suite can
      now tell those two refusals apart. What is left is the memory: deleting
      the stored-length check is a real heap overread and ASan still says
      nothing, because the input buffer grows in 64KB steps and the bogus read
      lands in that slack. Caught on the message is a weaker instrument than
      seen by the sanitizer, and the window already has the pattern to copy in
      INFLATE_WINDOW_EXACT and `make overread`.
- [ ] 27 assert on stderr content for the rest of the suite
      why: the ten hand-built streams each assert the diagnosis now, and the
      nine refusal cases assert that a position is in the message, both from
      item 23. That left three mutants dead that had survived for months,
      so the remaining uses of exit status alone are worth the same treatment:
      the eight malformed streams in section 6 assert a position but not a
      reason, and the mutation tally only asserts that a position is present.
- [ ] 28 run the mutation sweep from `make`
      why: it found three real problems and currently lives in my shell
      history, which means it will rot. Raised in priority by item 19: the
      deep-tree fixture exists only to drive the length limiter, and nothing
      asserts it still does, so if that distribution ever flattens the suite
      goes on passing while testing nothing. A sweep from `make` is what
      notices.

### Milestone 4 - formats the shortcut corners rule out today

- [ ] 29 raw DEFLATE and zlib (RFC 1950) modes behind a flag
      why: the inflate core already handles both; only framing differs, and
      PNG and git packfiles need exactly that.
- [ ] 30 verify FHCRC instead of skipping it
      why: a corrupt header is currently caught only after inflating the whole
      payload, the wrong order for a hostile input.
