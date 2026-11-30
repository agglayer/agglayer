#!/bin/zsh
# usage: tools/matrix.sh <tag> <module>...
# Runs check.sh on each module, five at a time: the state and history properties with NS samples (default
# 20000), then the progress properties with NP samples (default 3000; they cost about ten times more per sample).
# Writes out/matrix_<tag>.txt and prints its summary.
HERE=${0:A:h}; cd $HERE/..; mkdir -p out
tag=$1; shift
one() {
  PROPS=state tools/check.sh $1 ${NS:-20000} 60 > out/$1.state 2>&1
  PROPS=progress tools/check.sh $1 ${NP:-3000} 60 > out/$1.progress 2>&1
}
if [[ $tag == --one ]]; then one $1; exit; fi
print -l "$@" | xargs -P ${JOBS:-5} -n 1 $0 --one
for m in "$@"; do cat out/$m.state out/$m.progress; done > out/matrix_$tag.txt
python3 tools/summary.py out/matrix_$tag.txt
