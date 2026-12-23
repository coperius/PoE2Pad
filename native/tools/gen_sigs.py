#!/usr/bin/env python3
"""Signature generator for finding game targets without hard-coded addresses.

Usage: python3 gen_sigs.py <game executable> <spec.py> <sigs_gen.h>
Needs only Python 3: function boundaries, calls and vtable slots are read from the executable itself (arm64 Mach-O):
LC_FUNCTION_STARTS, B/BL branches in __text, pointers in the data (LC_DYLD_CHAINED_FIXUPS).

How a function is found: 0, by a unique masked signature of its start; 1, as the BL/B target in a unique anchor
function; 3, from a vtable slot (the vtable is found by its other slots). At load a signature selects the places that
match its first nmin instructions, and of them the one that matches the most instructions in a row.
Field offsets (OFFSETS in spec.py) are read from the code of a witness function and written to the header as OFF_<name>."""
import bisect, collections, os, re, struct, sys

exe, spec_path, out_path = sys.argv[1:4]
data = open(exe, "rb").read()
spec = {}
exec(open(spec_path, encoding="utf-8").read(), spec)

# ---- Mach-O ----
magic, cpu, sub, ftype, ncmds, szcmds, flags, _ = struct.unpack_from("<8I", data, 0)
assert magic == 0xFEEDFACF, "not a 64-bit Mach-O"
off = 32; sects = {}; segs = {}; fstarts = None; chained = None
for _ in range(ncmds):
    cmd, csz = struct.unpack_from("<2I", data, off)
    if cmd == 0x19:                                                   # LC_SEGMENT_64
        segname = data[off + 8:off + 24].rstrip(b"\0").decode()
        vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<4Q", data, off + 24)
        nsects = struct.unpack_from("<I", data, off + 64)[0]
        so = off + 72
        for _s in range(nsects):
            sn = data[so:so + 16].rstrip(b"\0").decode()
            addr, size, offset = struct.unpack_from("<QQI", data, so + 32)
            sects[(segname, sn)] = (addr, size, offset)
            so += 80
        segs[segname] = (vmaddr, vmsize, fileoff, filesize)
    elif cmd == 0x26:                                                 # LC_FUNCTION_STARTS
        fstarts = struct.unpack_from("<2I", data, off + 8)
    elif cmd == 0x80000034:                                           # LC_DYLD_CHAINED_FIXUPS
        chained = struct.unpack_from("<2I", data, off + 8)
    off += csz
assert fstarts, "no LC_FUNCTION_STARTS"
taddr, tsize, toff = sects[("__TEXT", "__text")]
tbytes = data[toff:toff + tsize]
text = memoryview(tbytes).cast("I")
image_base = segs["__TEXT"][0]
print("__text: address %x, %d words" % (taddr, len(text)))

def word_at(addr):
    return text[(addr - taddr) // 4]

# Function starts: ULEB128 deltas from the start of the __TEXT segment.
starts = []
p, end, a = fstarts[0], fstarts[0] + fstarts[1], image_base
while p < end:
    v = shift = 0
    while True:
        b = data[p]; p += 1
        v |= (b & 0x7F) << shift; shift += 7
        if b < 0x80: break
    if v == 0: break
    a += v
    starts.append(a)
starts_set = set(starts)

def func_of(addr):
    """(start, size) of the function that contains the address."""
    i = bisect.bisect_right(starts, addr) - 1
    st = starts[i]
    nx = starts[i + 1] if i + 1 < len(starts) else taddr + tsize
    return st, min(nx, taddr + tsize) - st

# Pointers in the data: chained fixup format DYLD_CHAINED_PTR_64 (target is an address) or _64_OFFSET (target is an offset from the base).
ptr_format = None
if chained:
    co = chained[0]
    starts_off = struct.unpack_from("<I", data, co + 4)[0]
    si = co + starts_off
    seg_count = struct.unpack_from("<I", data, si)[0]
    fmts = set()
    for k in range(seg_count):
        o = struct.unpack_from("<I", data, si + 4 + 4 * k)[0]
        if o: fmts.add(struct.unpack_from("<IHH", data, si + o)[2])
    assert len(fmts) == 1 and fmts <= {2, 6}, "unknown pointer format: %s" % fmts
    ptr_format = fmts.pop()

def read_ptr(addr):
    for vm, vs, fo, fs in segs.values():
        if vm <= addr < vm + fs:
            v = struct.unpack_from("<Q", data, fo + addr - vm)[0]
            if ptr_format is None: return v
            if v >> 63: return None                                   # bind to an external symbol
            t = v & 0xFFFFFFFFF
            return t + image_base if ptr_format == 6 else t
    return None

# ---- masks ----
def mask_words(ws):
    """Returns the masks: address-dependent parts of instructions are zeroed, field offsets are kept."""
    ms = []
    adrp = {}  # register -> instructions since its ADRP
    for w in ws:
        m = 0xFFFFFFFF
        rn = (w >> 5) & 31; rd = w & 31
        if (w & 0x9F000000) in (0x90000000, 0x10000000):            # ADRP / ADR
            m &= ~((3 << 29) | (0x7FFFF << 5))
            if (w & 0x9F000000) == 0x90000000: adrp[rd] = 0
        elif (w & 0x7C000000) == 0x14000000:                          # B / BL
            m &= ~0x03FFFFFF
        elif (w & 0xFF000010) == 0x54000000:                          # B.cond
            m &= ~(0x7FFFF << 5)
        elif (w & 0x7E000000) == 0x34000000:                          # CBZ / CBNZ
            m &= ~(0x7FFFF << 5)
        elif (w & 0x7E000000) == 0x36000000:                          # TBZ / TBNZ
            m &= ~(0x3FFF << 5)
        elif (w & 0x3B000000) == 0x18000000:                          # LDR (literal)
            m &= ~(0x7FFFF << 5)
        elif rn in adrp and (w & 0x7F800000) == 0x11000000:           # ADD/SUB imm after ADRP
            m &= ~(0xFFF << 10)
        elif rn in adrp and (w & 0x3B000000) == 0x39000000:           # LDR/STR unsigned offset after ADRP
            m &= ~(0xFFF << 10)
        ms.append(m & 0xFFFFFFFF)
        adrp = {r: n + 1 for r, n in adrp.items() if n + 1 < 6}
    return ms

# ---- field offsets in instructions ----
def field_imm(w):
    """(offset, mask of the offset field) for LDR/STR/LDP/STP/LDUR/STUR/ADD with an immediate offset, otherwise None."""
    if (w & 0x3B000000) == 0x39000000:                                # LDR/STR (unsigned offset)
        size, v, opc = w >> 30, (w >> 26) & 1, (w >> 22) & 3
        scale = 4 if v and size == 0 and opc & 2 else size
        return ((w >> 10) & 0xFFF) << scale, 0xFFF << 10
    if (w & 0x3B200C00) == 0x38000000:                                # LDUR/STUR
        imm = (w >> 12) & 0x1FF
        return (imm - 0x200 if imm & 0x100 else imm), 0x1FF << 12
    if (w & 0x3A000000) == 0x28000000 and (w >> 23) & 3:              # LDP/STP (offset, pre- and post-index)
        opc, v = w >> 30, (w >> 26) & 1
        scale = 2 + opc if v else (3 if opc == 2 else 2)
        imm = (w >> 15) & 0x7F
        return (imm - 0x80 if imm & 0x40 else imm) << scale, 0x7F << 15
    if (w & 0x7F000000) == 0x11000000:                                # ADD (imm)
        return ((w >> 10) & 0xFFF) << (12 if (w >> 22) & 1 else 0), 0x1FFF << 10
    return None

# word frequencies, for choosing the anchor word
freq = collections.Counter(text)

def find_matches(ws, ms, anchor):
    key = struct.pack("<I", ws[anchor])
    n, res = len(ws), []
    pos = tbytes.find(key)
    while pos != -1:
        if pos % 4 == 0:
            i = pos // 4 - anchor
            if 0 <= i and i + n <= len(text) and all((text[i + k] & ms[k]) == (ws[k] & ms[k]) for k in range(n)):
                res.append(i)
        pos = tbytes.find(key, pos + 1)
    return res

# A match at load needs the first nmin instructions of a signature: at least SIG_MINW (all of a shorter function), and
# one more than any other place in this build matches in a row. A function that changed further on is still found,
# and a place that only resembles it is not taken for it.
SIG_MINW = 8
def first_part(ws, ms, start):
    """(nmin, anchor) of the signature of the function at start; the anchor is the rarest unmasked word among the
    instructions every match is checked by. (len(ws), None) if there is no unmasked word to look up."""
    n = len(ws)
    cands = [i for i in range(n) if ms[i] == 0xFFFFFFFF]
    if not cands: return n, None
    base = max(min(SIG_MINW, n), cands[0] + 1)
    anchor = min((i for i in cands if i < base), key=lambda i: freq.get(ws[i], 1 << 30))
    rival = 0
    for p in find_matches(ws[:base], ms[:base], anchor):
        if taddr + 4 * p == start: continue
        k = base
        while k < n and p + k < len(text) and (text[p + k] & ms[k]) == (ws[k] & ms[k]): k += 1
        rival = max(rival, k)
    return min(n, max(base, rival + 1)), anchor

def make_sig(start, size, maxw=32):
    n = min(maxw, size // 4)
    ws = [word_at(start + 4 * i) for i in range(n)]
    ms = mask_words(ws)
    nmin, anchor = first_part(ws, ms, start)
    if anchor is None: return None
    pos = find_matches(ws, ms, anchor)
    return {"n": n, "nmin": nmin, "w": ws, "m": ms, "anchor": anchor, "matches": [taddr + 4 * p for p in pos]}

def check_sig(start, size):
    """Masked code of the whole function: checks a target found by a branch or in a vtable."""
    n = max(1, size // 4); ws = [word_at(start + 4 * i) for i in range(n)]; ms = mask_words(ws)
    return {"n": n, "nmin": first_part(ws, ms, start)[0], "w": ws, "m": ms, "anchor": 0, "matches": []}

def bl_target(addr):
    w = word_at(addr)
    if (w & 0x7C000000) != 0x14000000: return None
    imm = w & 0x03FFFFFF
    if imm & 0x02000000: imm -= 0x04000000
    return addr + imm * 4

def callers_of(targets):
    """For each target, the B/BL sites that branch to it from other functions (by ascending address)."""
    res = {t: [] for t in targets}
    for i, w in enumerate(text):
        if (w & 0x7C000000) != 0x14000000: continue
        imm = w & 0x03FFFFFF
        if imm & 0x02000000: imm -= 0x04000000
        pc = taddr + 4 * i
        t = pc + imm * 4
        if t in res:
            st, sz = func_of(pc)
            if st != t: res[t].append({"call": pc, "start": st, "size": sz})
    return res

# ---- symbols ----
syms = []        # {name, old, start, size, sig, method, ...}
index = {}
def add_sym(name, start, size):
    s = {"name": name, "old": start, "size": size, "method": None, "ref": -1, "off": 0}
    index[name] = len(syms); syms.append(s); return s

for n, a in spec["FUNCS"].items():
    assert a in starts_set, "%s: %x is not a function start" % (n, a)
    add_sym(n, a, func_of(a)[1])

report = []
# 1) unique signature of the function itself
for s in syms:
    sg = make_sig(s["old"], s["size"])
    s["sig"] = sg
    if sg and len(sg["matches"]) == 1 and sg["matches"][0] == s["old"]:
        s["method"] = 0
    else:
        report.append("not unique: %s (size %d, matches %s)" % (s["name"], s["size"], len(sg["matches"]) if sg else "no anchor word"))

# 2) BL/B target from a unique anchor function. Any caller can be the anchor, but functions from spec are tried first
# (without them the library does not work anyway), then the smallest: a large function is more likely to change.
anchors = {}   # function start -> index of the anchor symbol
def anchor_for(start, size):
    if start in anchors: return anchors[start]
    sg = make_sig(start, size)
    if sg and len(sg["matches"]) == 1 and sg["matches"][0] == start:
        s = add_sym("ANCHOR_%X" % start, start, size)
        s["sig"] = sg; s["method"] = 0; s["anchor_extra"] = True
        anchors[start] = index[s["name"]]
        return anchors[start]
    anchors[start] = None
    return None

pending = [s for s in syms if s["method"] is None]
spec_starts = set(spec["FUNCS"].values())
calls = callers_of([s["old"] for s in pending]) if pending else {}
for s in pending:
    for c in sorted(calls[s["old"]], key=lambda c: (c["start"] not in spec_starts, c["size"])):
        if bl_target(c["call"]) != s["old"]: continue
        ai = anchor_for(c["start"], c["size"])
        if ai is None: continue
        s["method"] = 1; s["ref"] = ai; s["off"] = c["call"] - c["start"]
        break
    if s["method"] is None:
        report.append("no anchor caller: %s" % s["name"])

# 3) the rest are read from vtable slots
for vt, (base, slots) in spec["VTABLES"].items():
    for slot, name in slots.items():
        s = syms[index[name]]
        if s["method"] is None: s["method"] = 3; s["vtab"] = vt; s["slot"] = slot

for s in syms:
    if s["method"] is None: report.append("CANNOT BE RESOLVED: " + s["name"])
    if s["method"] == 3 or (s["method"] == 1 and s["sig"] is None):   # masked signature of the target, for verification
        s["sig"] = check_sig(s["old"], s["size"])

# ---- call sites ----
# A site is described by the instructions before it, the call included, masked like a signature. The library looks for
# them from the start of the function up to twice its size, so the site is found when the function changes around it;
# the description is made long enough to be unique there. For a BL to a known symbol the callee is checked as well.
# A wrong match would go unnoticed, while no match is logged and falls back to the whole function: hence the length.
SITE_MAXW = 16
def site_matches(st, sz, ws, ms, callee):
    n, res = len(ws), []
    for i in range((st - taddr) // 4, min((st + 2 * sz - taddr) // 4, len(text)) - n + 1):
        if all((text[i + k] & ms[k]) == (ws[k] & ms[k]) for k in range(n)) and \
           (callee is None or bl_target(taddr + 4 * (i + n - 1)) == callee):
            res.append(taddr + 4 * (i + n))
    return res

sites = []
for n, a in spec["SITES"].items():
    st, sz = func_of(a)
    ai = anchor_for(st, sz)
    site = {"name": n, "anchor": ai, "delta": a - st, "size": sz, "w": [], "m": [], "callee": -1}
    sites.append(site)
    if ai is None: report.append("call site without a unique function: " + n); continue
    allw = [word_at(st + 4 * i) for i in range((a - st) // 4)]
    allm = mask_words(allw)  # from the function start: an ADD after an ADRP before the window is masked too
    target = bl_target(a - 4)
    site["callee"] = next((i for i, s in enumerate(syms) if target is not None and s["old"] == target), -1)
    for k in range(min(8, len(allw)), min(SITE_MAXW, len(allw)) + 1):
        if site_matches(st, sz, allw[-k:], allm[-k:], target if site["callee"] >= 0 else None) == [a]:
            site["w"], site["m"] = allw[-k:], allm[-k:]
            break
    else:
        report.append("call site not unique in its function: " + n)

# ---- manager stubs ----
stubs = []
for k, a in enumerate(spec["MGR_STUBS"]):
    cell = read_ptr(spec["MGR_VT"] + 8 * (3 + k))
    assert cell == a, "MGR_VT[%d] = %s, spec.py has %x" % (3 + k, cell and hex(cell), a)
    n = max(1, func_of(a)[1] // 4); ws = [word_at(a + 4 * i) for i in range(n)]
    stubs.append({"old": a, "n": n, "w": ws})

# ---- field offsets ----
# The offset value is read from a game instruction: OFFSETS gives the function and the position in it. The previous
# header remembers the instruction itself: if that position now holds a different one (the function changed), the
# generator looks in the function for the same instruction with any offset and suggests the new position.
# The instruction is written with the ones before it, masked like a signature (the instruction itself exactly): from 4
# to OFF_MAXW of them, as many as make the description unique in the function. If the function changes before the
# instruction, the library finds it by this description.
OFF_MAXW = 8
def off_window(start, size, pos):
    allw = [word_at(start + 4 * i) for i in range(pos // 4 + 1)]
    allm = mask_words(allw); allm[-1] = 0xFFFFFFFF
    if len(allw) < 4: return [], []             # too close to the start to be told apart: only in its place
    for k in range(min(4, len(allw)), min(OFF_MAXW, len(allw)) + 1):
        w, m = allw[-k:], allm[-k:]
        if sum(all((word_at(a + 4 * j) & m[j]) == (w[j] & m[j]) for j in range(k))
               for a in range(start, start + size - 4 * k + 1, 4)) == 1:
            return w, m
    return allw[-OFF_MAXW:], allm[-OFF_MAXW:]   # not unique: the library accepts the instruction only in its place

prev = {}
if os.path.exists(out_path):
    for m in re.finditer(r'\{"(\w+)", SY_(\w+), SY_\w+, 0x([0-9A-F]+), 0x([0-9A-F]{8}), (-?\d+)[,}]', open(out_path, encoding="utf-8").read()):
        prev[m.group(1)] = (m.group(2), int(m.group(3), 16), int(m.group(4), 16), int(m.group(5)))
offs, off_errors, off_notes = [], [], []
for name, spec_off in spec.get("OFFSETS", {}).items():
    fn, pos = spec_off[0], spec_off[1]
    guard = spec_off[2] if len(spec_off) > 2 else fn
    assert guard in index, "%s: no function %s" % (name, guard)
    s = syms[index[fn]]
    w = word_at(s["old"] + pos) if pos + 4 <= s["size"] else None
    fi = field_imm(w) if w is not None else None
    p = prev.get(name)
    pf = field_imm(p[2]) if p and p[0] == fn else None
    keep = ~pf[1] & 0xFFFFFFFF if pf else 0
    if fi and (not pf or p[1] != pos or (w & keep) == (p[2] & keep)):
        offs.append((name, fn, guard, pos, w, fi[0]) + off_window(s["old"], s["size"], pos))
        if p and p[3] != fi[0]: off_notes.append("offset %s: was %d, now %d" % (name, p[3], fi[0]))
        continue
    msg = "offset %s: the previous field access instruction is not at %s+0x%X" % (name, fn, pos)
    if pf:
        near = sorted((abs(4 * k - pos), k) for k in range(s["size"] // 4) if (word_at(s["old"] + 4 * k) & keep) == (p[2] & keep))
        if near:
            k = near[0][1]
            msg += "; the same instruction is at +0x%X (offset %d): enter this position in spec.py" % (4 * k, field_imm(word_at(s["old"] + 4 * k))[0])
    off_errors.append(msg)
fatal = [r for r in report if r.startswith(("CANNOT BE RESOLVED", "call site without a unique function", "call site not unique"))]
if fatal:
    print("\n".join(fatal))
    sys.exit("targets not resolved, header not written")
if off_notes: print("\n".join(off_notes))
if off_errors:
    print("\n".join(off_errors))
    sys.exit("offsets not determined, header not written")

# ---- output ----
def carr(xs): return "{" + ",".join("0x%08X" % x for x in xs) + "}"
o = []
o.append("// Generated by gen_sigs.py. The old addresses are those of the reference build, for reference only. Do not edit.")
o.append("#define SIG_MAXW 32")
o.append("typedef struct { const char *name; uint8_t method, n, nmin, anchor; int16_t ref; int32_t off; uint32_t size; uint64_t old;"
         " uint32_t w[SIG_MAXW], m[SIG_MAXW]; int16_t vtab, slot; } psig_t;")
for i, s in enumerate(syms):
    o.append("#define SY_%s %d" % (s["name"], i))
o.append("#define SIG_N %d" % len(syms))
o.append("static const psig_t SIGS[SIG_N] = {")
vt_names = list(spec["VTABLES"].keys())
for s in syms:
    sg = s["sig"]
    vtab = vt_names.index(s["vtab"]) if s["method"] == 3 else -1
    slot = s.get("slot", -1)
    o.append(' {"%s", %d, %d, %d, %d, %d, %d, %d, 0x%XULL, %s, %s, %d, %d},' % (
        s["name"], s["method"], sg["n"], sg["nmin"], sg["anchor"], s["ref"], s["off"], s["size"], s["old"], carr(sg["w"]), carr(sg["m"]), vtab, slot))
o.append("};")
o.append("typedef struct { const char *name; int n; int16_t slot[8], sym[8]; uint64_t old_base; } vtab_t;")
o.append("static const vtab_t VTABS[] = {")
for vt, (base, slots) in spec["VTABLES"].items():
    ks = sorted(slots)
    o.append(' {"%s", %d, {%s}, {%s}, 0x%XULL},' % (vt, len(ks), ",".join(map(str, ks)), ",".join("SY_" + slots[k] for k in ks), base))
o.append("};")
o.append("#define VTAB_N %d" % len(spec["VTABLES"]))
for i, vt in enumerate(vt_names): o.append("#define VT_%s %d" % (vt, i))
o.append("#define SITE_MAXW %d" % SITE_MAXW)
o.append("typedef struct { const char *name; int16_t anchor, callee; int32_t delta; uint32_t size; uint8_t n;"
         " uint32_t w[SITE_MAXW], m[SITE_MAXW]; } site_gen_t;")
o.append("static const site_gen_t SITES_GEN[] = {")
for s in sites:
    pad = [0] * (SITE_MAXW - len(s["w"]))
    o.append(' {"%s", %d, %d, %d, %d, %d, %s, %s},' % (s["name"], s["anchor"], s["callee"], s["delta"], s["size"], len(s["w"]),
                                                     carr(s["w"] + pad), carr(s["m"] + pad)))
o.append("};")
for i, s in enumerate(sites): o.append("#define SITE_%s %d" % (s["name"], i))
o.append("typedef struct { uint64_t old; int n; uint32_t w[4]; } stub_t;")
o.append("static const stub_t MGR_STUB_GEN[10] = {")
for st in stubs: o.append(" {0x%XULL, %d, %s}," % (st["old"], st["n"], carr(st["w"] + [0] * (4 - len(st["w"])))))
o.append("};")
o.append("#define MGR_VT_OLD 0x%XULL" % spec["MGR_VT"])
o.append("// Field offsets: the values are taken from game instructions. At load the library looks for each instruction in its")
o.append("// place, or else, with the instructions before it (n, w, m), once in the function; if it is not there, it disables")
o.append("// the part the guard function belongs to.")
o.append("#define OFF_MAXW %d" % OFF_MAXW)
o.append("typedef struct { const char *name; int16_t sym, guard; uint32_t pos, word; int32_t val; uint8_t n;"
         " uint32_t w[OFF_MAXW], m[OFF_MAXW]; } offchk_t;")
o.append("static const offchk_t OFFCHK[] = {")
for name, fn, guard, pos, w, val, ow, om in offs:
    pad = [0] * (OFF_MAXW - len(ow))
    o.append(' {"%s", SY_%s, SY_%s, 0x%X, 0x%08X, %d, %d, %s, %s},' % (name, fn, guard, pos, w, val, len(ow), carr(ow + pad), carr(om + pad)))
o.append("};")
for name, fn, guard, pos, w, val, ow, om in offs: o.append("#define OFF_%s %d" % (name, val))
open(out_path, "w", encoding="utf-8", newline="\n").write("\n".join(o) + "\n")
print("symbols: %d (anchor callers among them: %d), offsets: %d" % (len(syms), sum(1 for s in syms if s.get("anchor_extra")), len(offs)))
for s in syms:
    print(" %-22s method %s%s" % (s["name"], s["method"], (" ← " + syms[s["ref"]]["name"] + " +0x%x" % s["off"]) if s["method"] == 1 else (" (from vtable %s[%d])" % (s["vtab"], s["slot"]) if s["method"] == 3 else "")))
print("\n".join(report))
