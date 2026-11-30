#!/usr/bin/env python3
"""usage: tools/summary.py [--md] out/matrix_<tag>.txt...

One line per module: the broken properties and trace lengths. With --md: a Markdown table that also gives the
seed of each trace (for tools/trace.sh)."""
import re
import sys

args = [a for a in sys.argv[1:] if a != "--md"]
md = "--md" in sys.argv
rows = {}
for path in args:
    for line in open(path):
        m = re.match(r'(\S+): (\d+) broken ?(.*)', line.strip())
        if not m:
            print('??', line.strip())
            continue
        rows.setdefault(m.group(1), []).extend(re.findall(r'(\w+)\(len=(\d+),seed=(0x[0-9a-f]+)\)', m.group(3)))
if md:
    print("| Module | Broken (states in the trace, seed) |")
    print("|---|---|")
for name, items in rows.items():
    if md:
        print("| `%s` | %s |" % (name, ", ".join("`%s` (%s, `%s`)" % i for i in items) or "none"))
    else:
        print('%-26s %s' % (name, '  '.join('%s:%s' % (a, b) for a, b, _ in items) or '-'))
