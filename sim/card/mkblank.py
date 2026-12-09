#!/usr/bin/env python3
"""mkblank.py <m2_card_blank.h> <out.bin>: the formatted blank card (m2_card_blank.h, the image the M2 OS's own format
makes: what Main serves or writes for a new card) as a 128 KB file. Checks the whole image's md5 against the header's and
that every byte outside the header's runs (0x000-0x97F, then 34 sectors of 128 bytes at 0x980 + k * 0xF00) is 0xFF.
"""
import hashlib, re, sys

src = open(sys.argv[1], encoding='utf-8').read()
arrays = {m.group(1): bytes(int(x, 16) for x in re.findall(r'0x([0-9a-fA-F]{2})', m.group(2)))
          for m in re.finditer(r'static const uint8_t (blank_\d+)\[\] = \{([^}]*)\};', src)}
runs = [(int(a, 16), int(n), b) for a, n, b in re.findall(r'\{ (0x[0-9a-f]+), (\d+), (blank_\d+) \}', src)]
img = bytearray(b'\xff' * 0x20000)
for at, n, name in runs:
    assert len(arrays[name]) == n, name
    img[at:at + n] = arrays[name]
want = re.search(r'md5 of the whole 128 KB: ([0-9a-f]{32})', src).group(1)
got = hashlib.md5(img).hexdigest()
assert got == want, (got, want)
HEAD, STEP, NSEC = 0x980, 0xF00, 34
for a in range(0x20000):
    inrun = a < HEAD or ((a - HEAD) % STEP < 0x80 and (a - HEAD) // STEP < NSEC)
    assert inrun or img[a] == 0xff, hex(a)
nonff = sum(1 for x in img if x != 0xff)
print('md5 %s ok; %d bytes not 0xFF; runs span %d' % (got, nonff, sum(n for _, n, _ in runs)))
open(sys.argv[2], 'wb').write(img)
