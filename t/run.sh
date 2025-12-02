#!/bin/sh
# The oracle. /usr/bin/gzip is the authority: if it disagrees with us, we are
# wrong. Everything here is either "gzip accepts what we emit" or "we accept
# what gzip emits", plus a self round-trip and a crash hunt on corrupt input.
#
# Usage: t/run.sh [path-to-inflate-binary]

IN=${1:-./inflate}
case $IN in /*) ;; *) IN="$PWD/$IN" ;; esac

# shortcut: scratch dir is keyed on the binary name, so `make test` and
# `make test-asan` can run concurrently, but two runs of the SAME binary
# still clobber each other. Append $$ if that ever becomes a real workflow.
D=$(dirname "$0")/tmp/$(basename "$IN")
rm -rf "$D"
mkdir -p "$D"
F="$D/fix"
mkdir -p "$F"

pass=0
fail=0
ok()   { pass=$((pass+1)); }
bad()  { fail=$((fail+1)); printf 'FAIL: %s\n' "$1"; }
check() { if [ "$2" = 0 ]; then ok; else bad "$1"; fi; }
# Measurements the README quotes. Printed whether or not anything failed,
# because the numbers are the result; every one of them also has an assertion
# of its own below, so this is a record and not a verdict.
note() { printf 'MEASURED %s\n' "$1"; }

# ---------------------------------------------------------------- fixtures
: > "$F/empty"
printf 'x' > "$F/one"
printf 'ab' > "$F/two"
printf 'A%.0s' $(seq 1 70000) > "$F/allsame"
head -c 100000 /dev/zero > "$F/zeros"
# Highly repetitive, >1MB.
yes 'the quick brown fox jumps over the lazy dog' | head -n 30000 > "$F/rep"
# Incompressible, >1MB: forces the stored-block path.
head -c 1200000 /dev/urandom > "$F/rand"
# Real text, ~300KB.
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	cat "$(dirname "$0")/../inflate.c"
done > "$F/text"
# Compressible and incompressible interleaved in one stream, >1MB: the block
# chooser has to switch strategies mid-file.
cat "$F/text" "$F/rand" "$F/text" > "$F/mixed"
# Every byte value, so no literal symbol goes untested.
python3 -c 'import sys;sys.stdout.buffer.write(bytes(range(256))*400)' > "$F/bytes"
# A tree deeper than RFC 1951 allows. Frequencies on a Fibonacci chain are the
# deepest tree a given total can produce, and every trigram here is unique, so
# LZ77 finds no match at all and those frequencies reach the tree exactly as
# built: 17 bits natural, against a 15-bit ceiling. Without this fixture the
# encoder's length-limiting loop is dead code in every run -- raising its cap to
# 16 left the whole suite green, which is how this got noticed.
python3 > "$F/deep" <<'PY'
import random, sys
cnt, a, b = {}, 1, 1
for i in range(22): cnt[i] = a; a, b = b, a + b
for i in range(22, 96): cnt[i] = 200   # pad the alphabet, not the skew
rnd, out, seen = random.Random(1), bytearray(b'\0\0'), set()
while any(cnt.values()):
    c = [s for s in cnt if cnt[s] and (out[-2], out[-1], s) not in seen]
    if not c: break
    s = rnd.choices(c, [cnt[k] for k in c])[0]
    seen.add((out[-2], out[-1], s)); out.append(s); cnt[s] -= 1
sys.stdout.buffer.write(bytes(out[2:]))
PY
# Long-distance matches: identical halves 500KB apart (beyond the 32K window
# for the second copy's start, so it exercises the window limit too).
cat "$F/text" > "$F/far"; head -c 20 /dev/zero >> "$F/far"; cat "$F/text" >> "$F/far"

FIX="empty one two allsame zeros rep rand text mixed bytes far deep"

# ------------------------------------------- 1. gzip -d accepts our output
# cmp without -s on purpose: a disagreement names the byte, which is the unit
# that matters for a change to how output leaves the decoder, since a ring that
# drifts by one byte still produces exactly the right number of them.
for f in $FIX; do
	"$IN" < "$F/$f" > "$D/c.gz" 2>"$D/err" \
		&& gzip -d < "$D/c.gz" > "$D/out" 2>>"$D/err" \
		&& cmp "$F/$f" "$D/out"
	check "ours -> gzip -d: $f" $?
done

# -------------------------------- 2. we decode gzip at every level -1..-9
for f in $FIX; do
	for L in 1 2 3 4 5 6 7 8 9; do
		gzip -$L -c < "$F/$f" > "$D/g.gz" 2>"$D/err" \
			&& "$IN" -d < "$D/g.gz" > "$D/out" 2>>"$D/err" \
			&& cmp "$F/$f" "$D/out"
		check "gzip -$L -> ours -d: $f" $?
	done
done

# --------------------------------------------------- 3. our own round trip
for f in $FIX; do
	"$IN" < "$F/$f" | "$IN" -d > "$D/out" 2>"$D/err" && cmp "$F/$f" "$D/out"
	check "round trip: $f" $?
done

# ------------------------------- 4. gzip header variants we have to skip
# Compressing a named file makes gzip set FNAME; -9 on stdin does not.
cp "$F/text" "$D/named-input-file"
gzip -k -f "$D/named-input-file" 2>/dev/null \
	&& "$IN" -d < "$D/named-input-file.gz" > "$D/out" \
	&& cmp "$F/text" "$D/out"
check "FNAME header skipped" $?

gzip -9 -c -n < "$F/text" > "$D/noname.gz" \
	&& "$IN" -d < "$D/noname.gz" > "$D/out" && cmp "$F/text" "$D/out"
check "gzip -n (no FNAME)" $?

# Handcrafted members exercising FEXTRA/FCOMMENT/FHCRC, which the gzip CLI
# never emits, so nothing above reaches those header branches. The script
# asserts gzip -d and we agree, member by member.
python3 - "$F/text" "$IN" <<'PY' && ok || bad "FEXTRA/FCOMMENT/FHCRC headers"
import subprocess, sys, zlib
data = open(sys.argv[1], 'rb').read()
B = sys.argv[2]
raw = subprocess.run(['gzip','-9','-c','-n'], input=data,
                     capture_output=True, check=True).stdout
assert raw[3] == 0          # gzip -n on stdin sets no optional header fields
body = raw[10:]

def member(extra=None, name=None, comment=None, hcrc=False):
	flg = ((4 if extra is not None else 0) | (8 if name else 0)
	       | (16 if comment else 0) | (2 if hcrc else 0))
	h = bytes([0x1f, 0x8b, 8, flg, 0, 0, 0, 0, 0, 255])
	if extra is not None: h += len(extra).to_bytes(2, 'little') + extra
	if name: h += name + b'\0'
	if comment: h += comment + b'\0'
	if hcrc: h += (zlib.crc32(h) & 0xffff).to_bytes(2, 'little')
	return h + body

cases = {
	'FEXTRA':       member(extra=b'ab\x04\x00xxxx'),
	'FEXTRA empty': member(extra=b''),
	'FNAME':        member(name=b'some/file.txt'),
	'FCOMMENT':     member(comment=b'a comment'),
	'FHCRC':        member(hcrc=True),
	'all flags':    member(extra=b'QQ\x02\x00hi', name=b'n', comment=b'c', hcrc=True),
}
rc = 0
for label, m in cases.items():
	g = subprocess.run(['gzip', '-d'], input=m, capture_output=True)
	o = subprocess.run([B, '-d'], input=m, capture_output=True)
	gok = g.returncode == 0 and g.stdout == data
	ook = o.returncode == 0 and o.stdout == data
	if gok != ook:
		print('  %s: gzip=%s ours=%s %s'
		      % (label, gok, ook, o.stderr.decode().strip()))
		rc = 1
sys.exit(rc)
PY

# --------------------------------------- 5. concatenated members, both ways
gzip -c < "$F/one" > "$D/a.gz"
gzip -9 -c < "$F/text" > "$D/b.gz"
cat "$D/a.gz" "$D/b.gz" > "$D/cat.gz"
cat "$F/one" "$F/text" > "$D/cat.exp"
"$IN" -d < "$D/cat.gz" > "$D/out" && cmp "$D/cat.exp" "$D/out"
check "multi-member gzip stream" $?

"$IN" < "$F/one" > "$D/oa.gz"; "$IN" < "$F/text" > "$D/ob.gz"
cat "$D/oa.gz" "$D/ob.gz" | gzip -d > "$D/out" 2>/dev/null \
	&& cmp "$D/cat.exp" "$D/out"
check "gzip -d accepts our members concatenated" $?

# ------------------------------------------ 6. corrupt input is rejected
# A streaming decoder emits output before it knows the input is sound, so a
# refusal has to say where it gave up as well as why: "truncated" after one
# byte and "truncated" after a megabyte of correct output are different
# events, and the second is the one that looks like success. Every refusal
# below therefore has to carry a position, not only exit 1.
reject() { # name, file
	"$IN" -d < "$2" > /dev/null 2>"$D/rerr"
	rc=$?
	if [ $rc -ne 1 ]; then bad "$1 (expected exit 1, got $rc)"
	elif ! grep -q 'input byte' "$D/rerr"; then
		bad "$1 (exit 1, but no position: $(cat "$D/rerr"))"
	else ok; fi
}
: > "$D/z"; reject "empty input rejected" "$D/z"
printf 'not a gzip file at all' > "$D/z"; reject "bad magic rejected" "$D/z"
gzip -c < "$F/text" > "$D/v.gz"
head -c 40 "$D/v.gz" > "$D/z"; reject "truncated payload rejected" "$D/z"
head -c 9 "$D/v.gz" > "$D/z"; reject "truncated header rejected" "$D/z"
sz=$(wc -c < "$D/v.gz"); head -c $((sz-4)) "$D/v.gz" > "$D/z"
reject "missing footer rejected" "$D/z"
# Flip one bit inside the stored CRC so only the checksum disagrees.
python3 - "$D/v.gz" "$D/z" <<'PY'
import sys
b = bytearray(open(sys.argv[1],'rb').read())
b[-8] ^= 0x01
open(sys.argv[2],'wb').write(b)
PY
reject "CRC-32 mismatch rejected" "$D/z"
python3 - "$D/v.gz" "$D/z" <<'PY'
import sys
b = bytearray(open(sys.argv[1],'rb').read())
b[-4] ^= 0x10          # ISIZE only
open(sys.argv[2],'wb').write(b)
PY
reject "ISIZE mismatch rejected" "$D/z"
cat "$D/v.gz" > "$D/z"; printf 'junk' >> "$D/z"
reject "trailing garbage rejected" "$D/z"

# The failure mode streaming adds, and the one worth a case of its own. A
# member cut in half has already produced several hundred KB of correct output
# by the time the input runs out, so the decoder must refuse a stream it has
# already partly written: truncated output and exit 0 is the wrong answer, and
# it is the easy one to ship. What it did write has to be a prefix of the
# truth, because a ring that drifted would corrupt the earlier bytes too.
gzip -9 -c < "$F/text" > "$D/t.gz"
tsz=$(wc -c < "$D/t.gz")
head -c $((tsz / 2)) "$D/t.gz" > "$D/half.gz"
"$IN" -d < "$D/half.gz" > "$D/half.out" 2>"$D/rerr"
hrc=$?
hn=$(wc -c < "$D/half.out")
head -c "$hn" "$F/text" > "$D/half.exp"
if [ "$hrc" -ne 1 ]; then
	bad "half a member: expected exit 1, got $hrc"
elif [ "$hn" -lt 100000 ]; then
	bad "half a member: only $hn bytes came out, so nothing was streamed"
elif ! cmp "$D/half.exp" "$D/half.out"; then
	bad "half a member: the $hn bytes written are not a prefix of the input"
elif ! grep -q 'input byte' "$D/rerr"; then
	bad "half a member: refused without a position ($(cat "$D/rerr"))"
else
	ok
fi

# ------------- 6b. hand-built streams that each violate exactly one rule
# Section 7's mutations are random, so they miss narrow checks: deleting the
# `dist > o->n` bounds test left all 137 other assertions passing, which is how
# this section came to exist. Each stream below breaks one rule on purpose, and
# each assertion still belongs to the oracle - gzip -d has to reject it too, so
# "invalid" is never just my opinion.
python3 - "$D/evil" <<'PY'
import sys, zlib
out = sys.argv[1]

class BW:
	def __init__(s): s.b = bytearray(); s.a = 0; s.n = 0
	def bits(s, v, n):
		s.a |= (v & ((1 << n) - 1)) << s.n
		s.n += n
		while s.n >= 8:
			s.b.append(s.a & 0xff); s.a >>= 8; s.n -= 8
	def code(s, c, n):      # Huffman codes are MSB-first, the stream is LSB-first
		r = 0
		for _ in range(n): r = (r << 1) | (c & 1); c >>= 1
		s.bits(r, n)
	def align(s):
		if s.n: s.b.append(s.a & 0xff); s.a = 0; s.n = 0

def flit(w, sym):           # RFC 1951 3.2.6 fixed literal/length code
	if sym < 144:   w.code(0x30 + sym, 8)
	elif sym < 256: w.code(0x190 + sym - 144, 9)
	elif sym < 280: w.code(sym - 256, 7)
	else:           w.code(0xC0 + sym - 280, 8)

def wrap(body, payload=b'A'):
	return (bytes([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 255]) + bytes(body)
	        + zlib.crc32(payload).to_bytes(4, 'little')
	        + len(payload).to_bytes(4, 'little'))

def fixed_one_literal(w):
	w.bits(1, 1); w.bits(1, 2)      # BFINAL, BTYPE=01 fixed
	flit(w, 65)                     # one literal, so output length is exactly 1

def dist_before_start():
	w = BW(); fixed_one_literal(w)
	flit(w, 257); w.code(6, 5); w.bits(1, 2)   # len 3, dist 9+1=10 > 1 byte out
	flit(w, 256); w.align(); return w.b

def bad_length_code():
	w = BW(); fixed_one_literal(w); flit(w, 286); w.align(); return w.b

def bad_dist_code():
	w = BW(); fixed_one_literal(w)
	flit(w, 257); w.code(30, 5)     # distance codes 30 and 31 are undefined
	w.align(); return w.b

ORD = [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15]

def dyn(cl, emit, hlit=257, hdist=1):
	"""cl maps code-length symbol -> bit length; emit writes the length stream."""
	w = BW(); w.bits(1, 1); w.bits(2, 2)       # BFINAL, BTYPE=10 dynamic
	hclen = max(ORD.index(s) for s in cl) + 1
	w.bits(hlit - 257, 5); w.bits(hdist - 1, 5); w.bits(hclen - 4, 4)
	for i in range(hclen): w.bits(cl.get(ORD[i], 0), 3)
	code = 0; prev = None; codes = {}
	for s in sorted(cl, key=lambda s: (cl[s], s)):
		if prev is not None: code = (code + 1) << (cl[s] - prev)
		codes[s] = code; prev = cl[s]
	emit(w, lambda s: w.code(codes[s], cl[s]))
	w.align(); return w.b

def oversubscribed_cl():
	return dyn({16: 1, 17: 1, 18: 1, 0: 1}, lambda w, c: c(16))   # 4 codes of len 1

def no_eob():
	def emit(w, c):
		c(1); c(1)                            # lens[0] = lens[1] = 1
		c(18); w.bits(138 - 11, 7)            # 138 zeros
		c(18); w.bits(117 - 11, 7)            # 117 more, so lens[256] stays 0
		c(1)                                  # the single distance length
	return dyn({18: 1, 1: 1}, emit)

def repeat_overrun():
	def emit(w, c):
		c(1); c(1)
		for _ in range(4): c(18); w.bits(138 - 11, 7)   # 552 lengths, alphabet is 258
	return dyn({18: 1, 1: 1}, emit)

def repeat_no_prev():
	return dyn({16: 1, 1: 1}, lambda w, c: (c(16), w.bits(0, 2)))

def stored_nlen():
	w = BW(); w.bits(1, 1); w.bits(0, 2); w.align()
	w.b += b'\x01\x00\xff\xff' + b'A'         # NLEN should be 0xfffe
	return w.b

def stored_truncated():
	w = BW(); w.bits(1, 1); w.bits(0, 2); w.align()
	w.b += (9999).to_bytes(2, 'little') + (~9999 & 0xffff).to_bytes(2, 'little') + b'A'
	return w.b

# Two members, where the second reaches back into the first one's output. Each
# member is its own DEFLATE stream with its own empty window, so this is a
# distance before the start of output even though the bytes it names were
# emitted moments earlier. Caught nowhere else: every other multi-member test
# uses members gzip produced, and gzip never writes one.
def cross_member():
	w = BW(); w.bits(1, 1); w.bits(0, 2); w.align()
	w.b += (100).to_bytes(2, 'little') + (~100 & 0xffff).to_bytes(2, 'little') + b'A' * 100
	first = (bytes([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 255]) + bytes(w.b)
	         + zlib.crc32(b'A' * 100).to_bytes(4, 'little')
	         + (100).to_bytes(4, 'little'))
	w = BW(); w.bits(1, 1); w.bits(1, 2)
	flit(w, 257); w.code(6, 5); w.bits(1, 2)   # len 3, dist 10, nothing emitted yet
	flit(w, 256); w.align()
	return first, w.b

# Each case carries the diagnosis it must produce, not only "exit 1". Exit
# status alone lets a stream be refused for the wrong reason, which is not a
# hypothetical: with the window's bounds check bypassed, every one of these is
# still refused, by the CRC-32, after the decoder has copied whatever the ring
# happened to hold. The suite could not see the difference until this column
# existed.
cases = [
	('distance before output start', 'distance reaches before output start', dist_before_start()),
	('invalid length code 286',      'invalid length code',      bad_length_code()),
	('invalid distance code 30',     'invalid distance code',     bad_dist_code()),
	('over-subscribed CL tree',      'over-subscribed code-length tree', oversubscribed_cl()),
	('dynamic block with no EOB',    'no end-of-block code',      no_eob()),
	('code-length repeat overrun',   'repeat overruns the alphabet', repeat_overrun()),
	('repeat 16 with no previous',   'repeat with no previous length', repeat_no_prev()),
	('stored LEN/NLEN mismatch',     'LEN/NLEN mismatch',         stored_nlen()),
	('stored block truncated',       'truncated: stored data',    stored_truncated()),
]
prefix, body = cross_member()
cases.append(('distance into the previous member',
              'distance reaches before output start', body))
with open(out + '.list', 'w') as mf:
	for i, (label, why, body) in enumerate(cases):
		# The cross-member case gets a correct footer for what it would
		# produce, so the only reason to reject it is the distance itself.
		if label.endswith('previous member'):
			m = prefix + wrap(body, b'AAA')
		else:
			m = wrap(body)
		open('%s.%02d' % (out, i), 'wb').write(m)
		mf.write(label + '|' + why + '\n')
PY

i=0
while IFS='|' read -r label why; do
	f=$(printf '%s.%02d' "$D/evil" "$i")
	gzip -d < "$f" > /dev/null 2>&1; grc=$?
	"$IN" -d < "$f" > /dev/null 2>"$D/eerr"; orc=$?
	if [ "$grc" -eq 0 ] || [ "$orc" -ne 1 ]; then
		bad "hand-built: $label (gzip rc=$grc, ours rc=$orc)"
	elif ! grep -q "$why" "$D/eerr"; then
		bad "hand-built: $label refused for the wrong reason, wanted '$why': $(cat "$D/eerr")"
	else ok; fi
	i=$((i+1))
done < "$D/evil.list"

# ------------- 6c. valid streams built to sit on the window's boundaries
# The decoder's window is a 32768-byte ring, so the interesting cases are the
# ones at the edge of it, and no fixture reaches them by chance: a distance of
# exactly 32768 is legal DEFLATE that gzip's own matcher never emits, because
# zlib stops at 32506 (MAX_DIST = WSIZE - MIN_LOOKAHEAD). Section 9b counts
# what the corpus does reach, so these are not here on a hunch.
#
# Each stream below is VALID and hand-built, so both decoders have to produce
# the same bytes rather than both refusing. The expected output is written
# alongside, and gzip -d has to agree with it as well: if these two disagree
# the construction is wrong, not the decoder.
python3 - "$D/bnd" <<'PY'
import sys, zlib
out = sys.argv[1]
WIN = 32768

LB = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,
      163,195,227,258]
LE = [0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0]
DB = [1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,
      2049,3073,4097,6145,8193,12289,16385,24577]
DE = [0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13]

class BW:
	def __init__(s): s.b = bytearray(); s.a = 0; s.n = 0
	def bits(s, v, n):
		s.a |= (v & ((1 << n) - 1)) << s.n
		s.n += n
		while s.n >= 8:
			s.b.append(s.a & 0xff); s.a >>= 8; s.n -= 8
	def code(s, c, n):      # Huffman codes are MSB-first, the stream is LSB-first
		r = 0
		for _ in range(n): r = (r << 1) | (c & 1); c >>= 1
		s.bits(r, n)
	def align(s):
		if s.n: s.b.append(s.a & 0xff); s.a = 0; s.n = 0

def flit(w, sym):           # RFC 1951 3.2.6 fixed literal/length code
	if sym < 144:   w.code(0x30 + sym, 8)
	elif sym < 256: w.code(0x190 + sym - 144, 9)
	elif sym < 280: w.code(sym - 256, 7)
	else:           w.code(0xC0 + sym - 280, 8)

def filler(n, seed=0):      # varied, so a copy off by one byte is visible
	return bytes(((i * 37 + seed * 11 + 5) & 0xff) for i in range(n))

class S:
	"""One member, built block by block, carrying the output it should produce."""
	def __init__(s): s.w = BW(); s.out = bytearray(); s.open = False
	def stored(s, data):
		s.open = False
		s.w.bits(0, 1); s.w.bits(0, 2); s.w.align()
		s.w.b += (len(data).to_bytes(2, 'little')
		          + (~len(data) & 0xffff).to_bytes(2, 'little') + data)
		s.out += data
	def _fixed(s):
		if not s.open: s.w.bits(0, 1); s.w.bits(1, 2); s.open = True
	def lit(s, b):
		s._fixed(); flit(s.w, b); s.out.append(b)
	def match(s, n, d):
		s._fixed()
		i = max(j for j in range(29) if LB[j] <= n)
		flit(s.w, 257 + i); s.w.bits(n - LB[i], LE[i])
		j = max(k for k in range(30) if DB[k] <= d)
		s.w.code(j, 5); s.w.bits(d - DB[j], DE[j])
		for _ in range(n): s.out.append(s.out[-d])
	def done(s):
		if s.open: flit(s.w, 256)
		# A final empty fixed block, so every block above can be non-final and
		# the builder never has to know which one came last.
		s.w.bits(1, 1); s.w.bits(1, 2); flit(s.w, 256); s.w.align()
		return (bytes([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 255]) + bytes(s.w.b)
		        + zlib.crc32(s.out).to_bytes(4, 'little')
		        + (len(s.out) & 0xffffffff).to_bytes(4, 'little')), bytes(s.out)

def dist_win_full():
	# The window exactly full and the write index back at 0, so a distance of
	# 32768 names the byte about to be overwritten: the source index and the
	# write index are equal and every byte has to be read before it is written.
	s = S(); s.stored(filler(WIN))
	s.match(258, WIN); s.match(3, WIN); s.lit(65)
	return s.done()

def dist_win_wrapped():
	# The same distance with the write index part-way through the ring.
	s = S(); s.stored(filler(WIN + 77, 1))
	s.match(100, WIN)
	return s.done()

def copy_crosses_wrap():
	# Destination crosses the wrap; distance is larger than the length, so the
	# copy does not overlap itself and this case is only about the ring.
	s = S(); s.stored(filler(WIN - 100, 2))
	s.match(200, 300)
	return s.done()

def source_crosses_wrap():
	# Source region crosses the wrap: 195 bytes from a source 5 bytes short of
	# the end of the ring, still without overlapping.
	s = S(); s.stored(filler(WIN + 10, 3))
	s.match(195, 200)
	return s.done()

def overlap_dist1():
	s = S(); s.lit(0x41); s.match(258, 1); s.match(5, 1)
	return s.done()

def overlap_dist3():
	s = S()
	for b in b'abc': s.lit(b)
	s.match(258, 3); s.match(7, 2)
	return s.done()

def overlap_across_wrap():
	# Both at once: a two-byte run that has to be expanded byte by byte while
	# the destination crosses the wrap.
	s = S(); s.stored(filler(WIN - 60, 4))
	s.match(258, 2)
	return s.done()

def stored_spans_wrap():
	s = S(); s.stored(filler(WIN - 50, 5)); s.stored(filler(200, 6))
	return s.done()

def stored_longer_than_window():
	# 65535 bytes is the most a stored block's LEN can express, which is nearly
	# twice the ring, so this one wraps during a single block.
	s = S(); s.stored(filler(100, 7)); s.stored(filler(65535, 8))
	return s.done()

def match_after_stored_wrap():
	# A back-reference whose source was written by a stored block that wrapped,
	# so the two paths into the ring have to agree about where bytes landed.
	s = S(); s.stored(filler(WIN - 30, 9)); s.stored(filler(120, 10))
	s.match(258, 150)
	return s.done()

cases = [
	('distance 32768, window exactly full', dist_win_full()),
	('distance 32768 at a wrapped offset',  dist_win_wrapped()),
	('copy crosses the wrap',               copy_crosses_wrap()),
	('source crosses the wrap',             source_crosses_wrap()),
	('length 258 at distance 1',            overlap_dist1()),
	('length 258 at distance 3',            overlap_dist3()),
	('overlapping copy across the wrap',    overlap_across_wrap()),
	('stored block spans the wrap',         stored_spans_wrap()),
	('stored block longer than the window', stored_longer_than_window()),
	('match into a wrapped stored block',   match_after_stored_wrap()),
]
with open(out + '.list', 'w') as mf:
	for i, (label, (gz, exp)) in enumerate(cases):
		open('%s.%02d' % (out, i), 'wb').write(gz)
		open('%s.%02d.exp' % (out, i), 'wb').write(exp)
		mf.write(label + '\n')
PY

i=0
while read -r label; do
	f=$(printf '%s.%02d' "$D/bnd" "$i")
	# cmp without -s on purpose: a mismatch names the byte, which is the unit
	# that matters for a change to how output leaves the decoder.
	gzip -d < "$f" > "$D/gout" 2>"$D/err" && cmp "$f.exp" "$D/gout" >"$D/cmp" 2>&1
	check "boundary (gzip agrees the stream is this): $label$(sed -n 1p "$D/cmp" 2>/dev/null | sed 's/^/ -- /')" $?
	"$IN" -d < "$f" > "$D/out" 2>"$D/err" && cmp "$f.exp" "$D/out" >"$D/cmp" 2>&1
	check "boundary: $label$(sed -n 1p "$D/cmp" 2>/dev/null | sed 's/^/ -- /')" $?
	i=$((i+1))
done < "$D/bnd.list"

# ------- 7. mutated streams: no crash, no wrong answer, refusals counted
# This is the test test-asan exists for: a decompressor parses hostile bytes.
#
# Two seeds, because they fail differently. The first is 3000 bytes of a real
# stream, so every mutant of it is truncated as well as corrupt and the only
# correct answer is a refusal. The second is a COMPLETE member whose output
# crosses the ring several times, which is the case a streaming decoder can
# get wrong in a way the first cannot see: output is already on stdout by the
# time the input turns out to be unsound.
#
# Refusals are counted apart from wrong answers on purpose. "Did not crash" is
# satisfied by a decoder that writes half a file and exits 0, so the tally
# names the three outcomes separately and the oracle decides which is which:
# whatever we accept, gzip has to accept with the same bytes, and whatever
# gzip accepts, we have to accept.
gzip -6 -c < "$F/bytes" | head -c 3000 > "$D/seed.gz"
head -c 200000 "$F/text" > "$D/seedc"
gzip -6 -c < "$D/seedc" > "$D/seedc.gz"
python3 - "$D/seed.gz" "$D/mut" 300 1951 <<'PY'
import random, sys
b = open(sys.argv[1], 'rb').read()
random.seed(int(sys.argv[4]))
for i in range(int(sys.argv[3])):
	m = bytearray(b)
	for _ in range(random.randint(1, 6)):
		m[random.randrange(len(m))] = random.randrange(256)
	open('%s.%03d' % (sys.argv[2], i), 'wb').write(m)
PY
python3 - "$D/seedc.gz" "$D/mutc" 120 1952 <<'PY'
import random, sys
b = open(sys.argv[1], 'rb').read()
random.seed(int(sys.argv[4]))
for i in range(int(sys.argv[3])):
	m = bytearray(b)
	for _ in range(random.randint(1, 6)):
		m[random.randrange(len(m))] = random.randrange(256)
	open('%s.%03d' % (sys.argv[2], i), 'wb').write(m)
PY

crashes=0 refused=0 agreed=0 nopos=0 wrong=0 nmut=0
for m in "$D"/mut.[0-9][0-9][0-9] "$D"/mutc.[0-9][0-9][0-9]; do
	nmut=$((nmut+1))
	"$IN" -d < "$m" > "$D/mo" 2>"$D/me"; orc=$?
	gzip -d < "$m" > "$D/go" 2>/dev/null; grc=$?
	if [ $orc -gt 1 ]; then
		crashes=$((crashes+1)); printf '  crash rc=%s on %s\n' "$orc" "$m"
	elif [ $orc -eq 0 ]; then
		# gzip exits 2 for a stream it decoded but complained about; the bytes
		# are still its answer, so compare them rather than reading the status.
		if [ $grc -eq 0 ] || [ $grc -eq 2 ]; then
			if cmp -s "$D/mo" "$D/go"; then agreed=$((agreed+1))
			else
				wrong=$((wrong+1))
				printf '  accepted and disagreed with gzip: %s (%s)\n' \
					"$m" "$(cmp "$D/mo" "$D/go" 2>&1 | head -1)"
			fi
		else
			wrong=$((wrong+1))
			printf '  accepted a stream gzip refused (gzip rc=%s): %s\n' "$grc" "$m"
		fi
	elif [ $grc -eq 0 ]; then
		wrong=$((wrong+1))
		printf '  refused a stream gzip accepted: %s (%s)\n' "$m" "$(cat "$D/me")"
	elif ! grep -q 'input byte' "$D/me"; then
		nopos=$((nopos+1))
		printf '  refused without a position: %s (%s)\n' "$m" "$(cat "$D/me")"
	else
		refused=$((refused+1))
	fi
done
note "mutated streams: $nmut total, $refused refused with a position, $agreed accepted and byte-identical to gzip, $wrong wrong, $crashes crashed"
check "$nmut mutated streams: no crash (saw $crashes)" \
	$([ $crashes -eq 0 ]; echo $?)
check "$nmut mutated streams: no wrong answers ($refused refused, $agreed accepted and byte-identical to gzip)" \
	$([ $wrong -eq 0 ]; echo $?)
check "$nmut mutated streams: every refusal names a position ($nopos without)" \
	$([ $nopos -eq 0 ]; echo $?)

# ------------------------------------------------------- 8. ratio sanity
# Not a correctness property, but a silent regression to "store everything" or
# to fixed-Huffman-only would still pass every test above, and that is worth
# catching.
#
# BTYPE lives in bits 1-2 of the first byte after the 10-byte gzip header, LSB
# first, so 10b (= 2) is a dynamic block. Asserting the structure rather than
# only the size is what makes this independent of which gzip is installed.
"$IN" < "$F/text" > "$D/r.gz"
btype=$(python3 -c 'import sys;print((open(sys.argv[1],"rb").read(11)[10] >> 1) & 3)' "$D/r.gz")
if [ "$btype" = 2 ]; then ok
else bad "block chooser: first block of text is BTYPE $btype, want 2 (dynamic)"; fi

# Both bounds are deliberately unreachable with the strategy one step weaker
# than the current one, because a bound that any version would meet proves
# nothing -- this was 2x before dynamic trees existed, which fixed codes
# already satisfied.
#
# text at 100% means our output must be SMALLER than gzip -6's. Fixed codes
# cost 1.30x and greedy matching with dynamic trees costs 1.013x, so only
# dynamic trees plus lazy matching can pass it. It was measured at 0.973x and
# is 0.997x today, 277956 against 278757, and that is not an encoder
# regression: the fixture is twenty copies of inflate.c, which has grown past
# the 32768-byte window, so the copies no longer match each other and the
# whole fixture compresses like ordinary C source rather than like twenty
# identical blocks. The margin is 0.29% now, and the >= mutant of the lazy
# test costs 1.4%, so this bound catches that mutant today and did not before.
# A fixture whose character depends on the size of a file in the repository
# will do this again; a fixed corpus is the real answer.
#
# rep at 110% is about the trees and the block boundaries, not the matching:
# its matches all run to the 258-byte cap, so lazy evaluation never triggers
# there. It measured 1.13x of gzip -6 with blocks cut every 32768 input bytes
# and 0.9997x with them cut by cost, so a fixed grid misses this bound by a
# wide margin while the current encoder keeps 10% of slack against whichever
# gzip is installed. Tightening it to the measurement would pin this gzip.
for pair in "text 100" "rep 110"; do
	set -- $pair
	ours=$("$IN" < "$F/$1" | wc -c)
	theirs=$(gzip -6 -c < "$F/$1" | wc -c)
	if [ "$((ours * 100))" -lt "$((theirs * $2))" ]; then ok
	else bad "ratio: ours $ours vs gzip -6 $theirs on $1 (want < $2% of it)"; fi
done
# -1..-9 have to mean something, and the something has to be in the right
# direction. Four claims: gzip -d accepts every level, size never increases as
# the level rises, -1 is strictly bigger than -9, and -6 is the default.
#
# The third is the one that stops this passing for nothing: before this change
# the flags parsed and were ignored, so every level produced identical output
# and a monotonicity check alone would have been green.
prev=0
lvlok=1
for l in 1 2 3 4 5 6 7 8 9; do
	"$IN" "-$l" < "$F/text" > "$D/l$l.gz" 2>/dev/null
	if ! gzip -d < "$D/l$l.gz" | cmp -s - "$F/text"; then
		bad "level -$l: gzip -d did not accept it"
		lvlok=0
	fi
	n=$(wc -c < "$D/l$l.gz")
	# Not "never grows", which was never true and is said so in the README.
	# A deeper chain finds different matches, which moves where the cost puts
	# a block boundary, and a level can land a few bytes above the one below
	# it. Measured over 60 real files, 480 level pairs: 6 of them grow, the
	# worst by 0.18%, and the encoder before cost-chosen boundaries had 2 of
	# them growing by up to 0.029%. So the strict form was already false when
	# it was written. It passed because the one fixture it runs on happened
	# not to be one of those cases, and it failed the moment that fixture
	# changed by a few bytes, this file being 20 copies of inflate.c.
	if [ "$prev" -ne 0 ] && [ $((n * 200)) -gt $((prev * 201)) ]; then
		bad "level -$l grew to $n from $prev at the level below (over 0.5%)"
		lvlok=0
	fi
	prev=$n
	eval "sz$l=$n"
done
[ "$lvlok" = 1 ] && ok "-1..-9 all round-trip through gzip -d, within 0.5% of monotone"

if [ "$sz1" -gt "$sz9" ]; then
	ok "-9 beats -1 on text ($sz9 vs $sz1 bytes)"
else
	bad "-1 and -9 produced $sz1 and $sz9: the levels do nothing"
fi

# 6 is gzip's default and has to be this one too, or a drop-in caller that
# passes no level silently gets a different strategy.
"$IN" < "$F/text" > "$D/ldef.gz" 2>/dev/null
if cmp -s "$D/ldef.gz" "$D/l6.gz"; then
	ok "no level is the same as -6"
else
	bad "the default differs from -6 ($(wc -c < "$D/ldef.gz") vs $sz6 bytes)"
fi

raw=$(wc -c < "$F/rand")
ours=$("$IN" < "$F/rand" | wc -c)
# Random data must go through stored blocks: at most 0.2% overhead.
if [ "$ours" -lt $((raw + raw / 500)) ]; then ok
else bad "ratio: random data expanded $raw -> $ours (stored path not taken?)"; fi

# ------------------------------------------- 9. cost-chosen block boundaries
# Blocks used to end every 32768 input bytes. They now end where the symbol
# distribution changes, which is invisible to every test above: all of them
# pass for any boundary policy that produces a decodable stream.
#
# The fixture is text, then random, then the same text, so there are two sharp
# changes at known offsets and a middle that cannot be compressed at all.
#
# The walker below is an instrument, not an oracle. gzip -d in section 1 is
# what says the stream is correct; this only measures its shape, and it checks
# itself by having to reproduce the input byte for byte from the blocks it
# claims to have found. If the walker is wrong, `decoded` is 0 and every
# number after it is worthless.
head -c 212992 "$F/text" > "$D/tri"
head -c 163840 "$F/rand" >> "$D/tri"
head -c 212992 "$F/text" >> "$D/tri"

decoded=0 nblocks=0 maxspan=0 cut1=999999 cut2=999999 midtype=9 maxstored=0
eval "$(python3 - "$D/tri" "$IN" <<'PY'
import subprocess, sys

LB = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,
      163,195,227,258]
LE = [0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0]
DB = [1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,
      2049,3073,4097,6145,8193,12289,16385,24577]
DE = [0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13]
ORD = [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15]

class BR:
	def __init__(s, b, p): s.b, s.pos = b, p * 8
	def bit(s):
		v = (s.b[s.pos >> 3] >> (s.pos & 7)) & 1; s.pos += 1; return v
	def bits(s, n):
		v = 0
		for i in range(n): v |= s.bit() << i
		return v
	def align(s): s.pos = (s.pos + 7) & ~7

def table(lens):            # canonical codes, RFC 1951 3.2.2
	m, code = {}, 0
	for l in range(1, 16):
		for s, sl in enumerate(lens):
			if sl == l: m[(l, code)] = s; code += 1
		code <<= 1
	return m

def dec(br, m):
	l = code = 0
	while l < 15:
		code = (code << 1) | br.bit(); l += 1
		if (l, code) in m: return m[(l, code)]
	raise ValueError('no code')

def walk(gz):
	br, out, blocks = BR(gz, 10), bytearray(), []
	fixlit = [8]*144 + [9]*112 + [7]*24 + [8]*8
	while True:
		final, btype, start = br.bit(), br.bits(2), len(out)
		if btype == 0:
			br.align()
			L, N = br.bits(16), br.bits(16)
			if N != (~L & 0xffff): raise ValueError('NLEN')
			for _ in range(L): out.append(br.bits(8))
		else:
			if btype == 1:
				lt, dt = table(fixlit), table([5] * 30)
			else:
				hlit, hdist = br.bits(5) + 257, br.bits(5) + 1
				hclen = br.bits(4) + 4
				cl = [0] * 19
				for i in range(hclen): cl[ORD[i]] = br.bits(3)
				ct, lens = table(cl), []
				while len(lens) < hlit + hdist:
					s = dec(br, ct)
					if s < 16:    lens.append(s)
					elif s == 16: lens += [lens[-1]] * (br.bits(2) + 3)
					elif s == 17: lens += [0] * (br.bits(3) + 3)
					else:         lens += [0] * (br.bits(7) + 11)
				lt, dt = table(lens[:hlit]), table(lens[hlit:])
			while True:
				s = dec(br, lt)
				if s == 256: break
				if s < 256:
					out.append(s)
				else:
					n = LB[s - 257] + br.bits(LE[s - 257])
					d = dec(br, dt)
					d = DB[d] + br.bits(DE[d])
					for _ in range(n): out.append(out[-d])
		blocks.append((btype, len(out) - start))
		if final: break
	return blocks, bytes(out)

data = open(sys.argv[1], 'rb').read()
gz = subprocess.run([sys.argv[2]], input=data, capture_output=True,
                    check=True).stdout
try:
	blocks, out = walk(gz)
except Exception as e:
	print('# walker failed: %s' % e)
	sys.exit(0)

ends, off, mid = [], 0, 9
for t, nb in blocks:
	if off <= 294912 < off + nb: mid = t
	off += nb
	ends.append(off)
stored = [nb for t, nb in blocks if t == 0]
print('decoded=%d' % (out == data))
print('nblocks=%d' % len(blocks))
print('maxspan=%d' % max(nb for _, nb in blocks))
print('cut1=%d' % min(abs(e - 212992) for e in ends))
print('cut2=%d' % min(abs(e - 376832) for e in ends))
print('midtype=%d' % mid)
print('maxstored=%d' % (max(stored) if stored else 0))
PY
)"

check "block walker reproduces the input from the blocks it found" \
	$([ "$decoded" = 1 ]; echo $?)
# Several blocks, or every assertion below is about one block and the boundary
# logic is never reached at all.
check "block boundaries: 600KB of mixed input needs several blocks ($nblocks)" \
	$([ "$nblocks" -ge 4 ]; echo $?)
# The sharp one. A block covered at most 32768 input bytes plus one trailing
# match until boundaries were chosen by cost, so twice that is a figure no
# fixed 32KB grid can reach.
check "block boundaries: one block spans more than 65536 bytes ($maxspan)" \
	$([ "$maxspan" -gt 65536 ]; echo $?)
# A boundary has to land near each change of distribution. A chunk covers at
# most CHUNKIN = 8192 bytes, so the cut can be one chunk late and no later.
#
# The two changes sit at 212992 and 376832, both odd multiples of 16384 and so
# as far from a 32768-byte grid as an offset can be. That is deliberate:
# cutting every 32768 bytes puts the nearest boundary 16384 away and misses
# both of these by a factor of two.
check "block boundaries: cut within 8192 bytes of the text/random change ($cut1)" \
	$([ "$cut1" -le 8192 ]; echo $?)
check "block boundaries: cut within 8192 bytes of the random/text change ($cut2)" \
	$([ "$cut2" -le 8192 ]; echo $?)
check "block boundaries: the random run lands in a stored block (type $midtype)" \
	$([ "$midtype" = 0 ]; echo $?)
# A stored block's LEN is 16 bits, a limit no block could reach while they
# were capped at 32768 bytes; a 200KB stored run now goes out in pieces.
check "stored blocks are split at the 16-bit LEN limit ($maxstored)" \
	$([ "$maxstored" = 65535 ]; echo $?)

# ----------------------------- 9b. does the corpus reach the ring's edges?
# The window is a 32768-byte ring, so the cases worth testing are the ones at
# its boundary, and an assertion about a boundary is worth nothing until
# something says the input gets there. The decoder counts four of them and
# prints the counts when INFLATE_STATS is set; this sums them over the whole
# corpus at -9, and separately over the hand-built streams of section 6c.
#
# The answer is the reason 6c exists: everything except a distance of exactly
# 32768 turns up in the corpus thousands of times, and that one never does,
# because zlib's matcher stops at MAX_DIST = 32506.
sums() { # file of stats lines, variable prefix
	awk -v p="$2" '{
		for (i = 1; i <= NF; i++) {
			split($i, a, "=")
			if (a[1] == "maxdist") { if (a[2] + 0 > mx) mx = a[2] + 0 }
			else s[a[1]] += a[2]
		}
	} END {
		printf "%smatch=%d %smaxdist=%d %sdistwin=%d %soverlap=%d ", \
			p, s["matches"], p, mx, p, s["dist32768"], p, s["overlap"]
		printf "%swrapsrc=%d %swrapdst=%d %sstored=%d %sstoredwrap=%d\n", \
			p, s["wrapsrc"], p, s["wrapdst"], p, s["stored"], p, s["storedwrap"]
	}' "$1"
}

: > "$D/st.corpus"
for f in $FIX; do
	gzip -9 -c < "$F/$f" > "$D/s9.gz"
	INFLATE_STATS=1 "$IN" -d < "$D/s9.gz" > /dev/null 2>>"$D/st.corpus"
done
: > "$D/st.hand"
for f in "$D"/bnd.[0-9][0-9]; do
	INFLATE_STATS=1 "$IN" -d < "$f" > /dev/null 2>>"$D/st.hand"
done
eval "$(sums "$D/st.corpus" c_)"
eval "$(sums "$D/st.hand" h_)"

note "ring over the corpus at -9: $c_match matches, largest distance $c_maxdist, $c_distwin at exactly 32768, $c_overlap overlapping, $c_wrapsrc wrapping the read side, $c_wrapdst the write side, $c_storedwrap of $c_stored stored blocks spanning the wrap"
note "ring over the hand-built boundary streams: $h_match matches, $h_distwin at exactly 32768, $h_overlap overlapping, $h_wrapsrc wrapping the read side, $h_wrapdst the write side, $h_storedwrap of $h_stored stored blocks spanning the wrap"
check "ring: the corpus reaches $c_overlap overlapping copies (length > distance)" \
	$([ "$c_overlap" -gt 0 ]; echo $?)
check "ring: the corpus wraps $c_wrapdst copies on the write side and $c_wrapsrc on the read side" \
	$([ "$c_wrapdst" -gt 0 ] && [ "$c_wrapsrc" -gt 0 ]; echo $?)
check "ring: the corpus spans the wrap with $c_storedwrap stored blocks (of $c_stored)" \
	$([ "$c_storedwrap" -gt 0 ]; echo $?)
# This one is the reason section 6c is hand-built rather than sampled. If a
# future gzip starts emitting the full 32768 it fails, and the message says so
# with both counts, which is the right thing to read before changing it.
check "ring: no distance of 32768 anywhere in $c_match corpus matches (largest is $c_maxdist)" \
	$([ "$c_distwin" -eq 0 ] && [ "$c_maxdist" -gt 0 ] && [ "$c_maxdist" -le 32768 ]; echo $?)
check "ring: the hand-built streams do reach distance 32768, $h_distwin times" \
	$([ "$h_distwin" -gt 0 ]; echo $?)

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
