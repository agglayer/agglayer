#!/bin/zsh
# usage: tools/trace.sh <module> <seed> <property> [samples] [steps]
# Prints the trace that breaks <property> as one line per changed field, then the last state.
# <samples> and <steps> must be the ones of the run that gave the seed (20000 or 3000, and 60, in matrix.sh).
HERE=${0:A:h}; cd $HERE/..; mkdir -p out
main=$1; seed=$2; prop=$3
quint run ${FILE:-setups.qnt} --main=$main --max-samples=${4:-20000} --max-steps=${5:-60} --seed=$seed \
  --invariants $prop --out-itf=out/trace_$main.itf.json > out/trace_$main.log 2>&1
rg "❌|ok\]" out/trace_$main.log
python3 tools/trace.py out/trace_$main.itf.json | sed "s/${main}::ha:://"
LAST=1 python3 tools/trace.py out/trace_$main.itf.json
