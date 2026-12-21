#!/usr/bin/env python3
r"""cmp.py <bench.ppm> --ram ram.bin --fv0 HEX --fv1 HEX [--one] [--snap snap.png]: sim/p480's picture against

  the buffer: both display lists walked here from the RAM image (list A = FV1A's, FV0A's if FV1A is 0; list B = FV0A's), each list
  line l from 15 to 254 giving the output rows 2(l - 15) (A's) and 2(l - 15) + 1 (B's; A's again with --one, a one-list picture):
  a row's pixel x is the buffer's pixel (x + 112 - hstart) >> hdouble from the line's address, if the block is shown and that is
  under hwidth, else black; 16-bit pixels 5:5:5 widened as the VDU does (each 5 bits then its top 3);
  the snapshot: the M2 emulator's own picture of the same frame (vcap.lua), 640 x 480.

Prints the pixels that differ (and the first few). Exit 0 when all match. No PIL: the PNG is read here (8-bit RGB/RGBA)."""
import argparse, struct, sys, zlib

def png(path):
    d = open(path, 'rb').read()
    assert d[:8] == b'\x89PNG\r\n\x1a\n'
    p, idat = 8, b''
    while p < len(d):
        n, = struct.unpack('>I', d[p:p + 4]); k = d[p + 4:p + 8]; c = d[p + 8:p + 8 + n]; p += 12 + n
        if k == b'IHDR': w, h, bd, ct, _, _, il = struct.unpack('>IIBBBBB', c)
        elif k == b'IDAT': idat += c
    assert bd == 8 and ct in (2, 6) and il == 0, (bd, ct, il)
    bpp = 3 if ct == 2 else 4
    raw = zlib.decompress(idat); s = w * bpp
    out, prev, o = [], bytearray(s), 0
    for y in range(h):
        f = raw[o]; line = bytearray(raw[o + 1:o + 1 + s]); o += 1 + s
        for i in range(s):
            a = line[i - bpp] if i >= bpp else 0; b = prev[i]; c = prev[i - bpp] if i >= bpp else 0
            if f == 1: line[i] = (line[i] + a) & 255
            elif f == 2: line[i] = (line[i] + b) & 255
            elif f == 3: line[i] = (line[i] + ((a + b) >> 1)) & 255
            elif f == 4:
                pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                line[i] = (line[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        out.append([(line[x * bpp] << 16) | (line[x * bpp + 1] << 8) | line[x * bpp + 2] for x in range(w)])
        prev = line
    return out

def ppm(path):
    d = open(path, 'rb').read()
    parts, p = [], 0
    while len(parts) < 4:
        while d[p:p + 1].isspace(): p += 1
        q = p
        while not d[q:q + 1].isspace(): q += 1
        parts.append(d[p:q]); p = q
    p += 1
    w, h = int(parts[1]), int(parts[2])
    return [[(d[p + 3 * (y * w + x)] << 16) | (d[p + 3 * (y * w + x) + 1] << 8) | d[p + 3 * (y * w + x) + 2] for x in range(w)] for y in range(h)]

ap = argparse.ArgumentParser()
ap.add_argument('bench'); ap.add_argument('--ram', required=True)
ap.add_argument('--fv0', required=True); ap.add_argument('--fv1', required=True)
ap.add_argument('--one', action='store_true'); ap.add_argument('--snap')
a = ap.parse_args()
ram = open(a.ram, 'rb').read()
def u32(addr): o = (addr - 0x40000000) & 0xffffff; return struct.unpack('>I', ram[o:o + 4])[0]
def u16(addr): o = (addr - 0x40000000) & 0xffffff; return struct.unpack('>H', ram[o:o + 2])[0]

def walk(head):
    """each list line 0-259: (shown, address, hs, hw, hd, fmt32), as the VDU follows the list (VDOUBLE, blocks, the modulo)"""
    lines, addr, v = [], head, 0
    hs = hw = hd = vd = f32 = 0
    while v < 260 and addr:
        ctl, lower, nxt = u32(addr), u32(addr + 4), u32(addr + 12)
        for k in range(4, (ctl >> 9) & 63):
            c = u32(addr + 4 * k)
            if c >> 29 == 5:
                if c >> 17 & 1: hs = c >> 18 & 2047
                if c >> 5 & 1: hw = c >> 6 & 2047
                if c >> 2 & 1: hd = c >> 4 & 1
                if c >> 1 & 1: vd = c >> 3 & 1
            elif c >> 29 == 6 and c >> 12 & 1: f32 = c >> 23 & 1
        n = ctl & 511 or 260 - v
        en = ctl >> 21 & 1
        for i in range(n):
            reps = 2 if en and vd else 1
            for r in range(reps):
                if v < 260: lines.append((en, lower, hs, hw, hd, f32)); v += 1
            if en: lower = (lower + ((ctl >> 24) << 5)) & 0xffffffff
        if (ctl & 511) == 0: break
        addr = nxt
    while len(lines) < 260: lines.append((0, 0, 0, 0, 0, 0))
    return lines

def pixel(st, x):
    en, lower, hs, hw, hd, f32 = st
    X = x + 112
    if not en or X < hs: return 0
    i = (X - hs) >> hd
    if i >= hw: return 0
    if f32: return u32(lower + 4 * i) & 0xffffff
    p = u16(lower + 2 * i)
    r, g, b = p >> 10 & 31, p >> 5 & 31, p & 31
    return ((r << 3 | r >> 2) << 16) | ((g << 3 | g >> 2) << 8) | (b << 3 | b >> 2)

fv0, fv1 = int(a.fv0, 16), int(a.fv1, 16)
A = walk(fv1 if fv1 else fv0)
B = A if a.one or not fv1 else walk(fv0)
want = []
for l in range(15, 255):
    want.append([pixel(A[l], x) for x in range(640)])
    want.append([pixel(B[l], x) for x in range(640)])
got = ppm(a.bench)
bad = 0
def compare(name, ref):
    n, first = 0, []
    if len(got) != len(ref) or any(len(r) != 640 for r in got):
        print('%s: the bench gave %d rows of %s pixels, the reference %d rows' % (name, len(got), sorted(set(len(r) for r in got)), len(ref)))
        return 1
    for y in range(len(ref)):
        for x in range(640):
            if got[y][x] != ref[y][x]:
                n += 1
                if len(first) < 6: first.append('(%d,%d) %06x want %06x' % (x, y, got[y][x], ref[y][x]))
    nz = sum(1 for r in ref for p in r if p)
    print('%s: %d of %d pixels differ (%d not black in the reference)%s' % (name, n, len(ref) * 640, nz, ': ' + ', '.join(first) if first else ''))
    return n
bad += compare('buffer', want)
if a.snap:
    s = png(a.snap)
    print('snapshot %d x %d' % (len(s[0]), len(s)))
    bad += compare('snapshot', s)
print('PASS' if bad == 0 else 'FAIL')
sys.exit(1 if bad else 0)
