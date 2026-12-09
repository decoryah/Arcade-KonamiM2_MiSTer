r'''check.py LOG: each read's time in the bench log (tb_m2xseek "R ..." lines) against the rule of rtl/m2_m2x.sv's
drive times (the OSD's "DVD-ROM seek time" on).

Two references, each run on the same reads and the same clocks:
  rule   the rule itself, unquantized: no seek for the first read or one that goes on from the last (its start within
         the last read's blocks and its end not past them, or its start at the last one's end); otherwise typ_us(lba -
         last start), the medians measured on an FZ-35S less a 1-block read (0.90 ms), on a log scale between the
         measured distances, plus 200 ms when more than 10 s passed since the last read's answer. A read without a seek:
         0.799 ms (53,248 clocks, under the shortest measured 1-block read, 0.853 ms)
  table  the core's: the seek time from its table (ticks of 2^16 clocks), the same decisions
The core's time = the packet's last word to the interrupt (and to the first status poll without BSY). It is at least
Main's own answer time; the core never adds the two.
A read Main answers with ERR waits for nothing and is not "the last read"; an aborted read (DEVICE RESET during the hold)
counts as the last read and has no time to compare; a read with the option off (opt 0) is not held but is tracked; a read
turned off during its hold (opt 2) is listed apart.
'''
import math, re, sys

CLK = 66666666.67
TICK = 65536 / CLK * 1000.0
MIN_MS = 53248 / CLK * 1000.0

BACK = {1: 17468, 2: 22336, 16: 16189}
FWD = {2: 14254, 8: 17725, 16: 16189}
FAR = {16: 16189, 64: 20003, 300: 19082, 1000: 25814, 3000: 33417, 10000: 55103, 20000: 58409, 50000: 77545,
       100000: 93919, 200000: 124117, 300000: 156264}

def interp(pts, a):
    xs = sorted(pts)
    if a <= xs[0]: return pts[xs[0]]
    if a >= xs[-1]: return pts[xs[-1]]
    i = 0
    while a > xs[i + 1]: i += 1
    y0, y1 = pts[xs[i]], pts[xs[i + 1]]
    return y0 + (y1 - y0) * math.log(a / xs[i]) / math.log(xs[i + 1] / xs[i])

def typ_us(d):
    a = -d if d < 0 else d
    if -16 <= d < 0: return interp(BACK, a)
    if 0 <= d <= 16: return interp(FWD, max(a, 2))
    return interp(FAR, a)

TAB = {0x00: 15, 0x02: 15, 0x03: 16, 0x04: 17, 0x05: 17, 0x06: 18, 0x07: 17, 0x08: 16, 0x09: 18, 0x0a: 19, 0x0b: 20,
       0x0c: 20, 0x0d: 20, 0x0e: 20, 0x0f: 20, 0x10: 19, 0x11: 22, 0x12: 24, 0x13: 26, 0x14: 28, 0x15: 30, 0x16: 34,
       0x17: 37, 0x18: 43, 0x19: 50, 0x1a: 56, 0x1b: 58, 0x1c: 59, 0x1d: 67, 0x1e: 74, 0x1f: 79, 0x20: 90, 0x21: 96,
       0x22: 117, 0x23: 126, 0x40: 18, 0x42: 23, 0x43: 22, 0x44: 20, 0x45: 19, 0x46: 18, 0x47: 17}

def tab_ticks(d):
    a = -d if d < 0 else d
    p = a.bit_length() - 1 if a else 0
    nb = (a >> (p - 1)) & 1 if p >= 1 else 0
    k = ((1 if d < 0 and p < 4 else 0) << 6) | (p << 1) | nb
    return TAB.get(k, 159)

def main(path):
    reads = []
    for line in open(path):
        m = re.match(r'R (\d+) lba (\d+) cnt (\d+) pk (\d+) irq (\d+) notbsy (\d+)', line)
        if not m: continue
        f = dict(re.findall(r' (err|abort|opt) (\d+)', line))
        reads.append(tuple(int(x) for x in m.groups()) + (int(f.get('err', 0)), int(f.get('abort', 0)), int(f.get('opt', 1))))
    known = False; plba = pend = 0; done = 0            # (the last read, and its answer's clock)
    tot = {'core': 0.0, 'rule': 0.0, 'table': 0.0}
    worst = {'rule': (0.0, None), 'table': (0.0, None)}
    nseek = nmin = 0
    print('  i      lba  cnt       d  kind   rule ms  table ms   core irq  core !BSY  core-rule  core-table')
    for i, lba, cnt, pk, irq, nb, err, ab, opt in reads:
        core = (irq - pk) / CLK * 1000.0
        cnb = (nb - pk) / CLK * 1000.0
        if err:
            print('%3d %8d %4d  (ERR: no hold, not the last read; packet to interrupt %.3f ms)' % (i, lba, cnt, core))
            continue
        if not cnt:
            continue
        idle = known and (pk - done) >= 10173 * 65536
        nxt = (lba >= plba and lba + cnt <= pend) or lba == pend
        seek = known and (idle or not nxt)
        d = lba - plba if known else 0
        rule = (typ_us(d) / 1000.0 + (200.0 if idle else 0.0)) if seek else MIN_MS
        table = ((tab_ticks(d) + (203 if idle else 0)) * TICK) if seek else MIN_MS
        known = True; plba = lba; pend = lba + cnt
        done = irq if not ab else pk
        kind = 'seek' if seek else 'read'
        if ab or opt != 1:
            what = 'aborted by DEVICE RESET' if ab else ('option off' if opt == 0 else 'option turned off 1.5 ms after the packet')
            print('%3d %8d %4d %7d  %s (%s: table %.2f ms; interrupt %.3f ms, status without BSY %.3f ms after the packet)' %
                  (i, lba, cnt, d, kind, what, table, core if irq else -1, cnb))
            continue
        nseek += seek; nmin += not seek
        tot['core'] += core; tot['rule'] += rule; tot['table'] += table
        er, et = core - rule, core - table
        if abs(er) > abs(worst['rule'][0]): worst['rule'] = (er, i)
        if abs(et) > abs(worst['table'][0]): worst['table'] = (et, i)
        if seek or abs(et) > 0.01:
            print('%3d %8d %4d %7d  %s %9.2f %9.2f %10.3f %10.3f %10.3f %11.3f' % (i, lba, cnt, d, kind, rule, table, core, cnb, er, et))
    print('%d reads compared: %d with a seek, %d with the read time; totals: core %.2f ms, rule %.2f ms, table %.2f ms' %
          (nseek + nmin, nseek, nmin, tot['core'], tot['rule'], tot['table']))
    print('worst core - rule %.3f ms (read %s); worst core - table %.3f ms (read %s)' %
          (worst['rule'][0], worst['rule'][1], worst['table'][0], worst['table'][1]))

if __name__ == '__main__':
    main(sys.argv[1])
