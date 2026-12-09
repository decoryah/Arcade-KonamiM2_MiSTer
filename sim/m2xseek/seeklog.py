r'''seeklog.py LOG: the m2boot bench's +seeklog lines (rtl/m2_m2x.sv, M2_FZ35_SEEK) as check.py's "R ..." lines: each read
packet (rd 1) with its packet clock, its first interrupt and its first status read without BSY. Packets that are not reads
are left out (they wait for nothing). Run: python3 seeklog.py out.log > reads.log; python3 check.py reads.log'''
import re, sys

def main(path):
    cur = None
    n = 0
    out = []
    def flush():
        nonlocal n
        if cur and cur.get('rd') and cur.get('irq') is not None:
            nb = cur.get('nb', cur['irq'])
            out.append('R %d lba %d cnt %d pk %d irq %d notbsy %d err %d abort 0' % (n, cur['lba'], cur['cnt'], cur['pk'], cur['irq'], nb, cur.get('err', 0)))
            n += 1
    for line in open(path, errors='replace'):
        m = re.match(r'SEEK (\d+) (\w+)(.*)', line)
        if not m: continue
        clk, what, rest = int(m.group(1)), m.group(2), m.group(3)
        if what == 'pkt':
            flush()
            cur = {'pk': clk}
        elif cur is None:
            continue
        elif what == 'calc':
            f = dict(re.findall(r'(\w+) (\d+)', rest))
            cur['rd'] = int(f['rd']); cur['lba'] = int(f['lba']); cur['cnt'] = int(f['cnt'])
        elif what == 'answer':
            cur['err'] = int(rest.split()[0], 16) >> 8 & 1
        elif what == 'irq' and 'irq' not in cur:
            cur['irq'] = clk
        elif what == 'notbsy' and 'nb' not in cur:
            cur['nb'] = clk
    flush()
    print('\n'.join(out))

if __name__ == '__main__':
    main(sys.argv[1])
