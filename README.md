# inflate

A from-scratch DEFLATE (RFC 1951) and gzip (RFC 1952) codec in one C11 file,
both directions, with `/usr/bin/gzip` as the only test oracle.

## make test

```
$ make clean && make test
rm -f inflate inflate-asan inflate-exact
rm -rf t/tmp
gcc -std=c11 -O2 -Wall -Wextra -Wpedantic -o inflate inflate.c
t/run.sh ./inflate
MEASURED mutated streams: 420 total, 419 refused with a position, 1 accepted and byte-identical to gzip, 0 wrong, 0 crashed
MEASURED ring over the corpus at -9: 504868 matches, largest distance 32485, 0 at exactly 32768, 7296 overlapping, 142 wrapping the read side, 161 the write side, 72 of 73 stored blocks spanning the wrap
MEASURED ring over the hand-built boundary streams: 11 matches, 3 at exactly 32768, 6 overlapping, 3 wrapping the read side, 3 the write side, 5 of 11 stored blocks spanning the wrap

198 passed, 0 failed
[overread] 32768-byte ring: the read past the data is invisible (exit 0)
[overread] ring sized to the data, no plant: decodes clean
[overread] ring sized to the data: reported, exit 86
```

The `MEASURED` lines are printed on every run, failing or not, because the
numbers are the result. Each one also has an assertion of its own, so none of
them is only a report. The counts that mention the corpus move whenever
`inflate.c` does, since one fixture is twenty copies of it.

```
$ make test-asan
gcc -std=c11 -g -O1 -fsanitize=address,undefined -fno-omit-frame-pointer \
	-Wall -Wextra -Wpedantic -o inflate-asan inflate.c
ASAN_OPTIONS=exitcode=86 \
	 UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1:exitcode=86 t/run.sh ./inflate-asan

198 passed, 0 failed
```

`make test-exact` runs the same 198 through a window allocated to the bytes
actually written rather than to 32768, which is the only build a sanitizer can
see the window's boundaries in. It is not part of `make test` because the exact
sizing reallocs once per byte for the first 32K of every member and takes 2m56
against 21s for `test-asan`. It has found nothing, which is a result rather
than a reassurance. `make overread` is part of `make test`, and is described
below.

Usage is stdin to stdout and nothing else:

```
$ ./inflate < file > file.gz      # compress
$ ./inflate -d < file.gz > file   # decompress
$ gzip -d < file.gz               # also works, which is the whole point
```

## Why this exists

DEFLATE is the format you cannot avoid. It is inside gzip, zlib, PNG, zip,
HTTP `Content-Encoding` and git packfiles, and it is small enough that "I use
zlib" and "I understand DEFLATE" can stay separate facts indefinitely. This
closes that gap by writing both halves against the RFCs and then refusing to
believe any of it until an independent implementation agrees.

The decoder is the interesting half, and not because it is clever. It is a
parser for bytes chosen by somebody else, the shape of problem that produces
CVEs: a Huffman tree whose code lengths over-subscribe, a
back-reference pointing before the start of output, a code-length repeat that
runs off the end of the alphabet, a stored block claiming more bytes than
remain. Each of those is a one-line check, and each of those checks is a
one-line vulnerability if you skip it.

## The oracle

**`/usr/bin/gzip` is the authority. If it disagrees with this code, this code
is wrong.** There is not a single hand-written expected bitstream in the test
suite, on purpose: a suite written against my own reading of RFC 1951 would
pass exactly when my misreadings were self-consistent, the failure mode that
matters. Every assertion is a question put to an implementation I did
not write, ranked here by how little control I have over it:

1. `./inflate < X | gzip -d` must reproduce `X`, byte for byte.
2. `gzip -N -c < X | ./inflate -d` must reproduce `X`, for every N in 1..9.
3. `./inflate < X | ./inflate -d` must reproduce `X`. (Weakest: both sides are
   mine, so a shared misunderstanding passes.)

Over twelve fixtures chosen to hit code paths, not to look varied:
empty, one byte, two bytes, 70KB of a single repeated byte, 100KB of zeros,
1.3MB of repetitive text, 1.2MB of `/dev/urandom`, 821KB of real C source
(twenty copies of `inflate.c`), a text+random+text sandwich, a fixture
containing every byte value 0-255, two identical 821KB halves so matches land
past the 32K window limit, and the deep-tree fixture described below. Five are
over 1MB. The random one is load-bearing: it is the only input that forces the
stored-block path on both sides.

Then, because none of that catches a decoder that is merely memory-unsafe:
nine malformed streams must each exit exactly 1 (not "nonzero", a crash is also
nonzero) and must say where they gave up. Ten hand-built streams that each
violate exactly one rule must be rejected by gzip *and* by us, *and* with the
diagnosis that names the rule they broke, not merely with exit 1. Ten more
hand-built streams are valid and sit on the window's boundaries; both decoders
have to produce the same bytes for those. 420 randomly mutated streams are
sorted into refused, accepted, and wrong, and nothing may land in the third
bucket. `make test-asan` reruns the identical suite under
`-fsanitize=address,undefined`.

Asserting the diagnosis and not only the exit status was worth more than
expected. Three mutations that this README listed for months as surviving are
caught by it: deleting the end-of-block check, the stored-length check, or the
repeat-with-no-previous check. All three still produced exit 1, because a
decoder that has lost its bounds check still trips over the CRC-32 a moment
later, so the suite had been reading "refused" where it should have been
reading "refused for the wrong reason".

The gzip CLI never emits `FEXTRA`, `FCOMMENT` or `FHCRC`, so those header-skip
branches would be dead code in every run above. One test builds such members by
hand and asserts that gzip and this code agree member by member.

## Status

Works, and is verified to work by something other than itself: 198 checks pass
clean under `-O2`, under `-fsanitize=address,undefined`, under the exact-window
build, and under valgrind with no leaks in either direction, decoding, encoding
and refusing. 400 additional randomised oracle round-trips and 3100 fuzzed
decoder inputs were run outside the suite without a failure.

The decoder is complete. Stored, fixed-Huffman and dynamic-Huffman blocks;
CRC-32 and ISIZE both verified and both rejected on mismatch; `FEXTRA`,
`FNAME`, `FCOMMENT` and `FHCRC` headers skipped; concatenated members handled,
because `cat a.gz b.gz | gzip -d` handles them.

The encoder emits all three block types and picks per block. Measured against
`gzip -6` on this machine, before and after it learned to build its own trees.
Five of these seven rows reproduce byte for byte today. The two that do not
are marked, and why is worth saying. That `fixed codes` column is a measurement of an encoder that no longer exists, so a row cannot simply be
re-run to refresh it, both columns have to come from the same input, which
is what dates the first row instead of making it wrong:

| input | bytes | fixed codes | own trees | `gzip -6` |
| --- | --- | --- | --- | --- |
| 20 copies of `inflate.c` *(when it was 25694 bytes, and see the note below: this row cannot be re-run, and the fixture no longer behaves the way it did)* | 513880 | 18098 (1.30x) | **13508** (0.97x) | 13880 |
| 30000 repeated lines *(`the quick brown fox jumps over the lazy dog`, 44 bytes with its newline)* | 1320000 | 10984 (2.80x) | 4440 (1.13x) | 3916 |
| 100KB of zeros | 100000 | 656 (4.97x) | 161 (1.22x) | 132 |
| every byte value x400 | 102400 | 1235 (1.67x) | 805 (1.09x) | 739 |
| the deep-tree fixture | 22958 | 22978 (1.40x) | 16378 (1.00x) | 16377 |
| 10MB of docs and man pages *(a local corpus, so not reproducible elsewhere)* | 10000000 | 7887682 (1.02x) | **7715731** (1.00x) | 7731463 |
| 1.2MB of `/dev/urandom` | 1200000 | 1200203 | 1200203 | 1200203 |

The "own trees" column also carries lazy matching, the other half of the gap,
and it is what takes the first two rows below `gzip -6`. A greedy matcher
takes the match in front of it; this one checks whether starting one byte later
is strictly longer and spends the byte as a literal when it is. It was worth
3.9% on text when that row was measured, 14063 to 13508, and 0.3% on the 10MB
corpus, and exactly nothing on the three degenerate rows, because their
matches all run to the 258-byte cap and there is no longer match to find. On
today's text fixture it is worth 2.5%, 285040 to 277956, measured by forcing
`lazy_match` to 0.

Encoding costs 1.50x the time it did before either change: 405ms against 270ms
on the 10MB corpus, where `gzip -6` takes 281ms. The trees are close to free.
Lazy matching is not, because it runs the match search twice at every position
that found a match. Wiring `-1`..`-9` to turn it off is why those flags exist.

Blocks then stopped ending every 32768 input bytes and started ending where
the symbol distribution changes. Tokens accumulate in chunks of 4096 tokens or
8192 input bytes, whichever comes first, and each chunk is priced three ways:
as its own block, as part of the block in progress, and the block in progress
alone. When two blocks come out cheaper than one, the boundary goes there. On
uniform input one header always beats two, so a block grows until the token
buffer forces a boundary at a million tokens.

Measured on the suite's own fixtures, which `t/run.sh` builds, against the
same files before the change. Three rows are built from `inflate.c` and were
measured when it was 32973 bytes, so they move every time this file does and
the "32KB blocks" column cannot be re-run at all, the encoder it describes
having been replaced:

| fixture | bytes in | 32KB blocks | by cost | `gzip -6` |
| --- | --- | --- | --- | --- |
| 20 copies of `inflate.c` | 659460 | 214648 | **213172** | 217870 |
| the same, twice, 659KB apart | 1318940 | 427763 | **424737** | 434443 |
| 30000 repeated lines | 1320000 | 4440 | **3915** | 3916 |
| 70000 `A`s | 70000 | 129 | **104** | 104 |
| 100KB of zeros | 100000 | 161 | **132** | 132 |
| every byte value x400 | 102400 | 805 | **743** | 739 |
| text, random, text | 2518920 | 1630731 | **1627075** | 1640550 |
| 1.2MB of `/dev/urandom` | 1200000 | 1200203 | **1200118** | 1200203 |
| the deep-tree fixture | 22958 | 16378 | 16378 | 16377 |

`inflate.c` is 41050 bytes today, which has changed what those three rows
mean rather than only their values. Twenty copies of a 32973-byte file each
matched the copy before it in full, because 32973 fits inside the 32768-byte
window with room to spare once the first few hundred bytes are literals;
twenty copies of a 41050-byte file cannot, because every such match would need
a distance of 41050. So the fixture has gone from compressing 37:1 as twenty
identical blocks to 3:1 as ordinary C source. Today, at `-6`: 20 copies is
821000 in and 277956 out against `gzip -6`'s 278757, the same twice is 1642020
in and 554717 out against 556428, and text/random/text is 2842000 in and
1756649 out against 1762398. The other six rows are unchanged, being built
from nothing that moves.

That is also what killed one of the mutation survivors listed further down,
and it is the sort of thing a fixture built out of the repository will keep
doing.

Two other corpora, local and so not reproducible elsewhere. A `tar` of
`/usr/include/linux` and `/usr/include/x86_64-linux-gnu`, 7311360 bytes, goes
from 1631836 to 1626345 against `gzip -6`'s 1632111. And 400 files sampled
from `/usr/include`, `/usr/share/doc` and `/usr/bin`, 24095673 bytes of our
output before and 24005928 after, against 24144768 for `gzip -6`.

Ten of those 400 files came out **bigger**, by 1 to 58 bytes, the worst being
0.44% on a 13KB HTML file. The boundary search is greedy: it decides a cut
against the next chunk only, so a cut that pays for itself there can leave the
chunks after it in the wrong block. A margin that required the cut to save
more than it costs was tried and made every corpus worse, so it is not there.

Encoding time went up 4%, 362ms to 376ms on the 7.3MB tar, where `gzip -6`
takes 199ms. Pricing two or three candidate blocks per chunk means building
Huffman trees for each of them, which is the cost.

### Streaming the decoder

Output used to accumulate in one buffer and go to stdout at the end, so a
10GB member needed 10GB. It now goes through a 32768-byte ring and leaves as
the ring fills. 32768 is not a tuning constant: RFC 1951 caps a back-reference
distance at exactly that, so the ring is the smallest thing that can serve
every reference the format permits, and nothing older than it is reachable.

Peak resident set, measured with `/usr/bin/time -f %M`, decoding to
`/dev/null`:

| input | before | after |
| --- | --- | --- |
| 256MB of zeros, 254KB compressed | 263768 KB | 1624 KB |
| 256MB of repeated text, 762KB compressed | 264244 KB | 2144 KB |
| 1GB of zeros, 1017KB compressed | 1050964 KB | 2404 KB |
| 100MB of `/dev/urandom`, 100MB compressed | 206148 KB | 103776 KB |

The last row is the honest one. What is left is linear in the *compressed*
size and constant in the decompressed size, because the whole input is still
read into memory before anything is decoded. On incompressible input that is
still the whole file, so the saving there is only the output half. Feeding the
bit reader from stdin is what would remove the rest, and it is marked as a
`shortcut:` in `main` rather than claimed as done.

Decoding the 1GB member produces the same bytes as `gzip -d` does, which is
what makes the 2404 KB worth quoting at all.

Output across the whole corpus is byte-identical to the buffered decoder it
replaced. Of 120 streams both versions accept, which is 12 fixtures at all
nine levels, the ten boundary streams, a concatenated pair and one mutated
stream that stayed valid, all 120 agree byte for byte. Of 428 streams both refuse, the new one writes the prefix it had already
decoded in 306 cases where the old one wrote nothing, which is the deliberate
part of the change. One stream the old decoder accepted is now refused, and
that was a bug:

**A back-reference could reach into the previous member.** Each gzip member is
its own DEFLATE stream with its own empty window, so a distance pointing
before the start of a member is invalid even when the bytes it names were
emitted moments earlier by the member in front of it. The check was
`dist > o->n` against the whole output rather than against the current
member, and a hand-built two-member stream showed `gzip -d` refusing with
"invalid compressed data--format violated" while this decoder produced three
bytes and exited 0. The window is per-member state now, and that stream is
case ten of the hand-built set. No `gzip` output exercises it, which is why
the concatenated-member tests that have been in this suite since item 04 had
nothing to say about it: every member in them was produced by `gzip`.

#### Refusing a stream you have already written

A streaming decoder emits output before it knows the input is sound, which
makes "truncated output, exit 0" easy to ship and hard to notice. Three things
guard it. A refusal carries a position in both streams, not just a reason:

```
$ head -c 60000 big.gz | ./inflate -d > out; echo $?
inflate: bad literal/length code (input byte 60000 of 60000, output byte 61805192)
1
$ wc -c < out
61800448
```

Nine of the suite's reject cases assert that the message carries a position,
the ten hand-built ones assert the reason it names, and the mutation tally
asserts a position on each of its 419 refusals. The tally is what stops "did
not crash" from standing in for the property: of 420 mutated streams, 419 are
refused with a position, one is accepted and is byte-identical to what
`gzip -d` makes of it, none is wrong, none crashes. Whatever this decoder
accepts, gzip must accept with the same bytes; whatever gzip accepts, this
must accept. And one case cuts a member in half and requires both that the
exit status is 1 and that the several hundred KB already written is a prefix
of the truth, since a ring that drifted would corrupt the earlier bytes too.

#### The boundary cases, and whether anything reaches them

The interesting inputs for a ring are at its edges, and the corpus does not
reach all of them. The decoder counts four cases and prints the counts under
`INFLATE_STATS`, which is where these numbers come from:

| case | corpus at -9 | hand-built |
| --- | --- | --- |
| matches decoded | 504868 | 11 |
| largest distance | 32485 | 32768 |
| distance exactly 32768 | 0 | 3 |
| length greater than distance | 7296 | 6 |
| copy whose source crosses the wrap | 142 | 3 |
| copy whose destination crosses the wrap | 161 | 3 |
| stored block spanning the wrap | 72 of 73 | 5 of 11 |

A distance of exactly 32768 never appears in the corpus and cannot: zlib's
matcher stops at `MAX_DIST`, which is `WSIZE - MIN_LOOKAHEAD` or 32506, so no
`gzip` output reaches the boundary its own format defines. It is legal DEFLATE
and this decoder has to handle it, so ten valid streams are hand-built to sit
on these boundaries: the window exactly full with the source index landing on
the write index, the same distance at a wrapped offset, a copy crossing the
wrap on each side, length 258 at distances 1, 2 and 3, an overlapping copy
that also crosses the wrap, a stored block spanning the wrap, a 65535-byte
stored block that wraps during one block, and a match into a stored block that
wrapped. `gzip -d` has to agree with the expected bytes for each, so a wrong
construction fails as itself rather than as a decoder bug.

#### What the sanitizer cannot see here

A ring is the shape that turns a sanitizer off. The allocation is 32768 bytes
from the first byte decoded and the valid data is however much has been
written, so a read past the data stays inside the allocation and ASan has
nothing to report. Twenty-one buffers across fifteen sibling repositories were
caught by that shape and not one was found by a sanitizer.

Measured here rather than reasoned about, with the same read of `w[have]`
planted in both builds:

```
32768-byte ring holding 4000 bytes      no diagnostic, exit 0
ring sized to the bytes written         heap-buffer-overflow, exit 86
```

Storage class is not the axis, which is worth saying because it is easy to
conclude otherwise. Four reads were planted in a scratch program built the
same way: one byte past the data inside an over-allocated heap block, inside a
standalone static array, and inside a fixed array that is a member of a static
struct are all invisible; one byte past an exactly sized heap block gives
`heap-buffer-overflow` and one byte past the end of a whole static array gives
`global-buffer-overflow`. What ASan sees is a read that leaves the object. So
the fix is to make the object end where the data does, which is what
`-DINFLATE_WINDOW_EXACT` does, and `make overread` asserts the consequence
rather than trusting it.

That target builds the same source three ways and is part of `make test`. The
exactly sized build with the planted read must exit 86; the exactly sized
build *without* it must decode cleanly, or an 86 from any other cause would
satisfy the target; and the two planted builds must disagree, or the plant has
drifted somewhere both can see and the target is measuring nothing. Deleting
the growth step was measured passing the first of those three and failing the
second, which is why the second exists.

Exit 86 rather than a grep for the report text, for the same reason
`test-asan` uses it: a sanitizer report cannot then be confused with a
segfault, a usage error or a clean refusal.

The older instance of this shape is still here and is still blind. The input
buffer grows in 64KB steps, so deleting the stored-block length check is a
real heap overread that ASan says nothing about. The suite now catches that
mutation through the diagnosis it produces instead of through the memory it
touches, which is a weaker instrument for the same defect. Sizing the input
buffer exactly is the next item in the plan.

### What does not work

- Match finding is where the remaining gap is. One lazy pass with a one-byte
  lookahead and a chain limit of 4 to 1024 depending on the level. The two
  degenerate rows that used to sit at 1.13x and 1.22x of `gzip -6` are now
  level with it, because those were block-boundary costs rather than matching
  costs, but nothing here looks for a better match than the first long one it
  finds a byte later.
- The block boundary search is greedy and one chunk deep. It asks whether
  this chunk belongs with the block in front of it, never whether the three
  chunks after it would have changed the answer, and it cannot move a boundary
  once it is placed. That is what makes 10 files in 400 come out a few bytes
  larger than the fixed 32KB grid did. An optimal split is a shortest-path
  problem over chunk boundaries, which is what zopfli does and what this does
  not.
- Blocks cannot grow past a million tokens. The buffer that holds them is
  what forces a boundary, so a uniform file pays a tree header every million
  tokens whether or not the distribution gave any reason for one. Streaming the
  encoder is the item that has to revisit it.
- Over-long codes are corrected by halving frequencies, not by
  package-merge. A block whose natural Huffman tree runs deeper than the 15
  bits RFC 1951 allows has every frequency halved and the tree rebuilt until it
  fits. Correct, and coarse: one halving usually overshoots several levels at
  once, so those blocks pay slightly more than an optimal length-limited code
  would. Rare enough that no fixture reached it until one was built to.
- Half of it streams. The decoder's output does, through the 32K ring, so
  decompressing is constant in the size of what comes out and linear in the
  size of what goes in. Everything else still holds whole files: the input is
  read before decoding starts, the encoder keeps the whole input plus a
  match-chain array of 4 bytes per input byte plus the whole output, so
  compressing an N-byte file still costs roughly 5N. A `.gz` larger than RAM
  still does not decompress, and a file larger than RAM still does not
  compress.
- `-1`..`-9` move two knobs, not three. They set the hash-chain limit (4
  to 1024) and whether lazy matching runs at all, which is where the time
  goes. They do not change the block size or the Huffman strategy. `-6` is the
  default because it is gzip's. On this project's own source they span 26382
  bytes at `-1` to 13297 at `-9`, against 13880 for `gzip -6`.

  They did nothing until recently: they parsed and were discarded. A
  monotonicity check alone would not have caught that, since every level
  produced identical output and identical output is non-increasing, so the
  suite asserts `-1` is *strictly* larger than `-9`.

  They are also not monotone, which the suite claimed they were. A deeper
  chain finds different matches, which changes where the cost puts a block
  boundary, so a level can land a few bytes above the level below it. Over 60
  real files, 6 of 480 level pairs grow, the worst by 0.18%; the encoder before
  cost-chosen boundaries had 2 of 480 growing by up to 0.029%, so the strict
  claim was already false when it was written. It survived because the only
  fixture it runs on happened not to be one of those cases, and it failed the
  first time that fixture changed by a few bytes, that fixture being 20 copies
  of `inflate.c`. The assertion now allows 0.5%.
- Slower than gzip, by about 2.3x decoding and 1.4x encoding on 10MB of
  text. The decoder walks Huffman codes one bit at a time instead of using a
  lookup table.
- `FHCRC` is skipped, not verified. A corrupt header is caught later by the payload CRC-32 instead of up front.
- Incomplete Huffman trees are tolerated, not rejected. An under-subscribed
  tree builds, and an unused bit pattern fails at use time instead of build time. zlib is stricter about the literal/length tree specifically. No gzip
  output exercises the difference, so the oracle cannot tell me which of us is
  right, and I would rather say so than guess.
- No raw-DEFLATE or zlib (RFC 1950) mode, no file arguments, no `-k`/`-f`,
  no preserved filenames or timestamps. The encoder deliberately writes MTIME 0
  and omits `FNAME`.
- Three known-weak assertions. See "Where the tests are still weak" below.
- ISIZE is modulo 2^32, as RFC 1952 specifies, so a member over 4GB cannot be
  length-validated. Moot while nothing streams.

## Design

One file, because the two directions share the gzip framing, the CRC-32 table
and the RFC 1951 length/distance tables; splitting them buys a header whose only
job is to re-join what the RFCs defined together.

Three decisions that look like shortcuts but are not:

- The decoder's window is **one 32768-byte ring and nothing else**, so a
  back-reference is served from a fixed allocation and no output buffer grows
  under it. The encoder's output buffer still stores indices rather than
  interior pointers, for the reason the decoder no longer has: it `realloc`s
  while being written.
- Match copies go **one byte at a time**. `dist < length` is the run-length case
  DEFLATE leans on constantly. There `memcpy` and `memmove` are both wrong, so
  the optimisation would be a correctness bug.
- The fixed distance tree is built with **32 codes, not 30**. RFC 1951 section 3.2.6
  defines the unusable 30 and 31 precisely so the tree comes out complete.
  Symbols 30 and 31 are then rejected at use.

And the deliberate corners, each marked in the source with a `shortcut:` comment
naming its ceiling and upgrade path:

| Where | Shortcut | Upgrade when |
| --- | --- | --- |
| `huf1` | O(n^2) scan for the two lightest nodes, no heap | blocks grow by orders of magnitude |
| `huflen` | Over-long codes halved into range, not package-merged | that fraction of a percent becomes measurable |
| `prev[]` in `deflate_gz` | One chain slot per input byte, 4N memory | a file stops fitting in RAM |
| `main` | The whole input is read before decoding starts | a `.gz` stops fitting in RAM |
| `MAXTOK` | A block cannot outgrow the token buffer | the encoder streams |
| `gunzip` | `FHCRC` skipped, not verified | a caller must reject bad headers before inflating |
| `t/run.sh` | Scratch dir keyed on binary name only | two runs of the *same* binary ever race |

The one piece of compression intelligence that is *not* optional is the
per-block choice of block type, because without it random input grows ~5%
instead of ~0.02%. All three candidate costs are counted in bits before
anything is written: stored, fixed codes, and dynamic codes *including* the
tree header that block would have to carry. Cheapest wins, and dynamic wins
ties, so a block with a flat distribution never pays for a tree it cannot earn
back.

The same cost function then chooses the boundaries, which is why it is
computed from symbol counts rather than from the tokens. Merging a candidate
chunk into the block in progress is 316 additions, so pricing a boundary does
not mean walking a million tokens again.

A block's cost has to be the number of bits the writer then emits, or every
boundary in the file was chosen on a fiction, so the encoder checks: it counts
the bits it wrote and dies if they differ from the price. That check is the
only thing standing behind the two dynamic-header terms. Dropping the `3 *
hclen` term, or the extra bits on code-length symbol 16, leaves every other
assertion in the suite green, and both are caught the moment the writer and
the price disagree. Stored blocks are exempt: their byte alignment is a
worst case, not a count.

A stored block holds 65535 bytes, which a block could not reach while blocks
were cut at 32768; a long stored run is now written in pieces, each with its
own LEN/NLEN pair, and only the last of them carries `BFINAL`.

On `/dev/urandom` this used to land on exactly `gzip -9`'s size: 1200203 bytes
from 1200000, because both fell back to stored blocks and paid the same 5 bytes
per block. It is 1200118 now, 85 bytes smaller, because a stored run is cut at
65535 rather than 32768 and so pays that overhead half as often. The bytes were
never the same anyway, and this README claimed otherwise until the claim was
checked: `gzip` writes a real `MTIME` where we write 0, and it flushes its
stored blocks at 32777 bytes, not 32768.

## Where the tests are still weak

The suite was itself tested, by deleting each of the decoder's ten defensive
checks one at a time and rerunning. All ten deletions are now caught, and
three of them were not until the hand-built streams started asserting the
diagnosis rather than only the exit status. Re-measured today:

- `lens[256] == 0` (no end-of-block code). Deleting it leaves the stream
  rejected, by running out of input instead, so this used to survive. The
  hand-built case for it now requires the message to say "no end-of-block
  code", and the mutant dies.
- `b->n - b->i < len` (stored block longer than the input). Same story, and
  it is the least satisfying of the three: the mutant dies on the diagnosis,
  while the heap overread it opens up is still invisible to ASan, because the
  input buffer grows in 64KB steps and the bogus read lands inside that slack.
  Caught is not the same as seen.
- `i == 0` before a repeat-previous code. Deleting it reads `lens[-1]`. This
  was recorded as surviving, with ASan's stack redzones not flagging it at
  `-O1`; today it segfaults outright at `-O2` and ASan reports it at `-O1`,
  so the suite catches it twice over. The stack layout moved under it, which
  is a reminder that a survivor of this kind is a measurement of one build and
  not a property of the code.

Two more, found while adding the encoder's own Huffman trees:

- The deep-tree fixture can rot without failing. `t/run.sh` builds it from
  a seeded `random.Random(1)`, and its job is to make the natural tree 17 bits
  deep so the 15-bit limiter has to run. Nothing in the suite checks that it
  still does. If a future change to the matcher, or to CPython's
  `random.choices`, flattens that distribution below 16 bits, the fixture
  keeps passing while silently testing nothing. The two bits of headroom are
  deliberate, and are not a substitute for the assertion.
- `cnt[0] = 0` in `hufcode` cannot be killed, and should not be chased.
  Deleting it leaves the suite green, which looks exactly like a coverage gap
  and is not one: without it every `next[l]` comes out as the correct code plus
  `2^l * cnt[0]`, and `wcode` only ever extracts the low `l` bits, so the
  offset always masks off. It is kept because `code[]` holding real canonical
  codes is worth one line to anyone who reads it later without knowing that.

And one from the lazy matcher, which has stopped surviving for a reason
nobody arranged.

- Changing the lazy test from `next > best` to `next >= best` used to
  survive. Preferring an equal-length match one byte later pays for a literal
  and buys nothing, and it cost 1.4% on the text fixture, which was 0.973x of
  `gzip -6` against a bound of 1.00x. It is caught now: the mutant comes out
  at 282201 bytes against `gzip -6`'s 278834 and fails that bound by name.

  What changed is the fixture, not the test. It is twenty copies of
  `inflate.c`, and `inflate.c` has grown past 32768 bytes, so no copy can
  match the one before it any more: every such match would need a distance of
  41050, and the window stops at 32768. The fixture used to compress 37:1 as
  twenty identical blocks and now compresses 3:1 as ordinary C source, which
  leaves only 0.29% of margin against `gzip -6` instead of 2.7%, and 1.4% no
  longer fits inside it.

  Nothing about that is a better test. The same growth would have broken the
  bound outright if this encoder had been a few tenths of a percent worse, and
  a fixture whose character depends on the size of a file in the repository is
  a fixture that will change character again. It is recorded here rather than
  acted on, because the fix is a corpus that does not move, and that is not
  this item.

Seventeen mutations of the block-boundary code were planted and rebuilt.
Thirteen are caught, four are not:

- `stored_cost` returning `parts = 1` for a run of any length. It
  underprices a long stored block by 42 bits per 65535 bytes, which is 0.008%
  of what the block costs, and no decision this feeds turns on a margin that
  thin. Equivalent in every measurable sense; killing it would mean asserting
  on a cost the encoder never prints.
- `CHUNKIN` raised from 8192 to a megabyte, which is the same as removing
  it. This is a tuning constant: it costs 3.5% on 20 copies of a 28KB file,
  where long matches make 4096 tokens cover half a megabyte, and it *gains*
  0.02% on the suite's own fixtures. Pinning it would mean a size bound tight
  enough to fail for the next matcher improvement, and a tuning constant is
  exactly the thing a brittle bound should not be spent on.
- Deleting the cost self-check. An assertion that never fires in a correct
  program cannot be observed on its own, which makes this survivor expected
  rather than informative. What it is worth was measured by planting it
  *together* with a cost defect: with the check deleted, dropping the
  `3 * hclen` term or the `clextra` term from the dynamic price leaves all
  169 assertions green, and with it in place both die immediately. So the
  check is load-bearing and the survivor is the hole it fills, not a hole
  in it.
- `fix < best` becoming `fix <= best` in the block-type chooser. It changes
  which type wins when a fixed-code block and a dynamic one cost the same
  number of bits, and a tie means the output is the same size either way. No
  size assertion can see it and none should be written to.

The thirteen that are caught are worth listing, because they are the shape of
defect this item could plausibly have shipped: never cutting a block, always
cutting one, cutting on a fixed grid (the previous encoder fails 5
assertions), a stored run not split at 65535, `BFINAL` set on every piece of
a split stored run, counting a match as one byte instead of its length, a
million-token buffer shrunk to 16384, and six separate terms removed from the
cost model.

Twenty-three mutations of the streaming decoder were planted and rebuilt.
Twenty are caught, three are not.

Three of the twenty were only caught after the suite was strengthened, which
is the part worth recording. Checking the window's distance against `WIN`
instead of against the current member's output, and not clearing the history
between members, both leave every stream refused, by the CRC-32, after the
decoder has copied whatever the ring happened to hold; they die once the
hand-built streams assert which rule they broke. And deleting the window's
growth step under `-DINFLATE_WINDOW_EXACT` *passed* the first version of
`make overread`, because any ASan report at all produces exit 86 and that was
all the target asked for. It now also requires the exactly sized build to
decode cleanly with no plant.

The three survivors:

- `have` allowed to grow past `WIN`. Equivalent, and provably so: `have` is
  only ever compared against a distance, the format caps a distance at 32768,
  and `have` reaches 32768 before any such comparison can fail. Capping it is
  for the reader.
- Counting an overlapping copy as `len >= dist` rather than `len > dist`. It
  moves a counter the suite only requires to be nonzero, from 7296 to
  slightly more. The exact value moves whenever `inflate.c` does, since the
  fixture is twenty copies of it, so pinning it would buy a brittle number.
- Dropping the `have < WIN` guard on the planted overread. The guard is dead
  code for `make overread`'s own 4KB input, where `have` never reaches 32768,
  so nothing can see its absence. It earns its place only if that input ever
  grows past the window, at which point the plant would read past the
  allocation and both builds would report, which is the case the target's
  "the two builds must disagree" check exists to catch.

The honest summary is that the suite proves interoperability thoroughly and
memory safety only partly. A read that stays inside the window, or inside the
input buffer's 64KB slack, is still invisible to every instrument here except
an exactly sized build.

## A note on being wrong

Three hand-written expectations turned out wrong, and in all three cases the
code or the tool was right.

The fixed distance tree with 30 codes "obviously" matched the 30 usable distance
codes. That RFC spells out 32, and building it with 30 leaves the tree
incomplete. Having fixed it, I then tried to write a test that distinguishes the
two, and could not: valid streams never use codes 30 or 31, and both versions
reject invalid ones, so the two are observationally equivalent and the oracle has
no opinion. The 32-code form is still correct. What I wanted to write does not exist.

I expected the 300-stream mutation fuzz to catch any missing bounds check,
because an out-of-bounds back-reference is *the* classic inflate bug. It did
not. Deleting `dist > o->n` left all 137 assertions green. That is why there is
now a section of hand-built streams that each violate exactly one rule.

Then the same shape of mistake again, on the encoder this time. Dynamic
Huffman went in, all 148 checks passed, and the ratio on the project's own
source went from 1.30x to 1.01x, so the obvious conclusion was that the
existing fixtures covered the new code. They did not cover the part most likely
to be wrong. Raising the 15-bit code-length cap to 16 left the suite green;
deleting the length limiter outright *also* left the suite green, because not
one of the eleven fixtures produced a Huffman tree deeper than 14 bits, and the
limiter had therefore never executed in any test run. The fixture that forces it
had to be constructed: Fibonacci frequencies, which are the deepest tree a given
total can produce, laid out so that every three-byte window in the file is
unique and LZ77 finds no match at all to blur them. With it in place, deleting
the limiter fails against `gzip -d`, as it always should have.

Worst of the three: the hand-built streams did not catch it either, and the
reason was in the Makefile, not the test. A sanitizer abort exits 1 by
default, and `t/run.sh` asserts "exit 1" to mean "cleanly rejected this stream",
so `make test-asan` reported a passing suite while ASan was printing a
heap-buffer-overflow to stderr. `test-asan` could not fail. Setting
`ASAN_OPTIONS=exitcode=86` fixed it, and only then did the deleted bounds check
show up as a failure. The bug was never in the codec. It was in the thing that
was supposed to find bugs in the codec.

## License

GPL-3, matching `gzip` itself: the oracle this is checked against is GPL, and a
reimplementation of its format has no business being less free than the thing it
interoperates with.
