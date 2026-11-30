#!/usr/bin/env python3
"""usage: tools/mutants.py <baseline matrix file>... -- <mutant matrix file>...

A mutant module is named <setup>_<Mutant>. It kills a property when the property breaks in it and holds in
<setup> (the baseline). Prints the kills of each mutant, then the mutants that kill nothing and the properties
that no mutant kills."""
import re
import sys
from pathlib import Path

args = sys.argv[1:]
cut = args.index("--")
check = (Path(__file__).parent / "check.sh").read_text()
props = []
for name in ("STATE", "PROGRESS"):
    found = re.search(name + r"=\(([^)]*)\)", check)
    assert found, "no %s list in check.sh" % name
    props += found.group(1).split()


def read(paths):
    rows = {}
    for path in paths:
        for line in open(path):
            m = re.match(r"(\S+): (\d+) broken ?(.*)", line.strip())
            if m:
                rows.setdefault(m.group(1), set()).update(re.findall(r"(\w+)\(len=", m.group(3)))
    return rows


base, mut = read(args[:cut]), read(args[cut + 1:])
kills, killers, missing = {}, {p: set() for p in props}, []
for module, broken in sorted(mut.items()):
    setup, mutant = module.split("_", 1)
    if setup not in base:
        missing.append(setup)
        continue
    new = broken - base[setup]
    kills.setdefault(mutant, {})[setup] = new
    for p in new:
        killers[p].add(mutant)
for mutant, by_setup in kills.items():
    print(mutant)
    for setup, new in by_setup.items():
        print("    %-15s %s" % (setup, " ".join(sorted(new)) or "-"))
print()
print("mutants that kill nothing:", ", ".join(k for k, v in kills.items() if not any(v.values())) or "none")
print("properties no mutant kills:", ", ".join(p for p in props if not killers[p]) or "none")
if missing:
    print("no baseline for:", ", ".join(sorted(set(missing))))
