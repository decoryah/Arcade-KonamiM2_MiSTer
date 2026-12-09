r'''check.py LOG: each read's hold in the bench log (tb_m2xseek "R ..." lines) against the seek rule.

Two references, each run on the same reads and the same clocks:
  rule  the rule Main used to apply (support/konamim2 m2_fz35.cpp fz35_read_ms and m2lccd::seek_us "table v2"): no hold
        for the first read or one that goes on from the last; otherwise seek_us(lba - last start), plus 200 ms when more
        than 10 s passed since the last read was done; rounded to ms
  table the cheap table the core uses (ticks of 2^16 clocks), the same decisions
A read Main answers with ERR waits for nothing and is not "the last read" (as the old rule for no disc); an aborted read
(DEVICE RESET during the hold) counts as the last read, and has no hold to compare.
The core's hold = the packet's last word to the interrupt (and to the first status poll without BSY); it is at least
Main's own answer time, so reads without a hold show that instead.
'''
import math, re, sys

CLK = 66666666.67
TICK = 65536 / CLK * 1000.0

def seek_us(d):
    far_d = [16, 64, 300, 1000, 3000, 10000, 20000, 50000, 100000, 200000, 300000]
    far_us = [8390, 10390, 17700, 13020, 25800, 49610, 52620, 64920, 87790, 106320, 145240]
    back_d = [1, 2, 16]; back_us = [11150, 10280, 8390]
    fwd_d = [2, 8, 16]; fwd_us = [13200, 9690, 8390]
    a = float(-d if d < 0 else d)
    if -16 <= d < 0: x, y, n = back_d, back_us, 3
    elif 0 <= d <= 16:
        if d <= 2: return int(fwd_us[0])
        x, y, n = fwd_d, fwd_us, 3
    else:
        if a >= far_d[10]: return int(far_us[10])
        x, y, n = far_d, far_us, 11
    if a <= x[0]: return int(y[0])
    i = 0
    while i < n - 2 and a > x[i + 1]: i += 1
    return int(y[i] + (y[i + 1] - y[i]) * math.log(a / x[i]) / math.log(x[i + 1] / x[i]))

TAB = {0x00: 13, 0x02: 13, 0x03: 12, 0x04: 11, 0x05: 10, 0x06: 10, 0x07: 9, 0x08: 9, 0x09: 9, 0x0a: 10, 0x0b: 10,
       0x0c: 12, 0x0d: 13, 0x0e: 15, 0x0f: 17, 0x10: 18, 0x11: 16, 0x12: 15, 0x13: 14, 0x14: 16, 0x15: 20, 0x16: 24,
       0x17: 30, 0x18: 37, 0x19: 44, 0x1a: 49, 0x1b: 52, 0x1c: 54, 0x1d: 58, 0x1e: 63, 0x1f: 70, 0x20: 82, 0x21: 93,
       0x22: 102, 0x23: 121, 0x24: 141, 0x40: 11, 0x42: 10, 0x43: 10, 0x44: 10, 0x45: 9, 0x46: 9, 0x47: 9}

def tab_ticks(d):
    a = -d if d < 0 else d
    p = a.bit_length() - 1 if a else 0
    nb = (a >> (p - 1)) & 1 if p >= 1 else 0
    k = ((1 if d < 0 and p < 4 else 0) << 6) | (p << 1) | nb
    return TAB.get(k, 148)

def main(path):
    reads = []
    for line in open(path):
        m = re.match(r'R (\d+) lba (\d+) cnt (\d+) pk (\d+) irq (\d+) notbsy (\d+)', line)
        e = re.search(r' err (\d) abort (\d)', line)
        if m: reads.append(tuple(int(x) for x in m.groups()) + ((int(e.group(1)), int(e.group(2))) if e else (0, 0)))
    known = False; plba = pend = 0; done_ms = 0.0       # (rule)
    tknown = False; tplba = tpend = 0; tdone = 0          # (table: the core's decisions, in clocks)
    tot_core = tot_rule = tot_tab = 0.0
    worst_rule = worst_tab = (0.0, None)
    nheld = 0
    print('  i      lba  cnt      d   rule ms  table ms   core irq  core !BSY  core-rule  core-table')
    for i, lba, cnt, pk, irq, nb, err, ab in reads:
        now = pk / CLK * 1000.0
        if err:
            print('%3d %8d %4d  (ERR: no hold, not the last read; packet to interrupt %.3f ms)' % (i, lba, cnt, (irq - pk) / CLK * 1000.0))
            continue
        # the rule
        rule = 0
        if cnt:
            idle = known and now - done_ms > 10000
            nxt = (lba >= plba and lba + cnt <= pend) or lba == pend
            if known and (idle or not nxt):
                rule = (seek_us(lba - plba) + (200000 if idle else 0) + 500) // 1000
            d = lba - plba
            known = True; plba = lba; pend = lba + cnt; done_ms = now + rule
        else:
            d = 0
        # the table
        tab = 0.0
        if cnt:
            tidle = tknown and (pk - tdone) >= 10173 * 65536
            tnxt = (lba >= tplba and lba + cnt <= tpend) or lba == tpend
            if tknown and (tidle or not tnxt):
                tab = (tab_ticks(lba - tplba) + (203 if tidle else 0)) * TICK
            tknown = True; tplba = lba; tpend = lba + cnt
        core = (irq - pk) / CLK * 1000.0
        cnb = (nb - pk) / CLK * 1000.0
        tdone = irq if not ab else pk
        if ab:
            print('%3d %8d %4d  (aborted by DEVICE RESET: rule %.2f ms, table %.2f ms; status without BSY %.3f ms after the packet)' % (i, lba, cnt, rule, tab, cnb))
            continue
        if rule or tab:
            nheld += 1
            tot_core += core; tot_rule += rule; tot_tab += tab
            er, et = core - rule, core - tab
            if abs(er) > abs(worst_rule[0]): worst_rule = (er, i)
            if abs(et) > abs(worst_tab[0]): worst_tab = (et, i)
            print('%3d %8d %4d %6d %9.2f %9.2f %10.3f %10.3f %10.3f %11.3f' % (i, lba, cnt, d, rule, tab, core, cnb, er, et))
    unheld = [(irq - pk) / CLK * 1000.0 for i, lba, cnt, pk, irq, nb, err, ab in reads if not ab]
    print('%d reads, %d with a seek time; over those: core %.2f ms, rule %.2f ms, table %.2f ms' % (len(reads), nheld, tot_core, tot_rule, tot_tab))
    print('worst core - rule %.3f ms (read %s); worst core - table %.3f ms (read %s)' % (worst_rule[0], worst_rule[1], worst_tab[0], worst_tab[1]))
    print('all reads, packet to interrupt: total %.2f ms, max %.3f ms' % (sum(unheld), max(unheld)))

if __name__ == '__main__':
    main(sys.argv[1])
