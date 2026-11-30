#!/bin/zsh
# usage: tools/check.sh <module> [samples] [steps]
# Lists every property the simulator breaks in <module>, each with the seed and the length of its trace.
# It runs `quint run` again without the broken properties until none breaks.
# PROPS="a b" restricts the list (or `state`, `progress`). FILE=mutants.qnt or ha.qnt (`calm`) selects the file.
# Output goes to out/.
HERE=${0:A:h}; cd $HERE/..; mkdir -p out
STATE=(settledMatchesL1 settledIsPrefix bodyOfLiveTxHeld nonceUsedOnce noNonceHole aggsenderMatchesL1
       heldBodiesChecked acceptedOnTwoDisks errorOnTwoDisks leaderHoldsAccepted noReplacementWhileTxAlive oneOutputter
       noWipeVerdict neverNotFound liveTxAttemptOnTwoDisks)
PROGRESS=(alwaysRecoverable liveWithOneDown handoverWorks)
case "$PROPS" in
  "") INV=($STATE $PROGRESS) ;;
  state) INV=($STATE) ;;
  progress) INV=($PROGRESS) ;;
  *) INV=(${=PROPS}) ;;
esac
main=$1; n=${2:-20000}; st=${3:-60}; log=out/check_$main.log; bad=()
while (( ${#INV} > 0 )); do
  quint run ${FILE:-setups.qnt} --main=$main --max-samples=$n --max-steps=$st --invariants $INV > $log 2>&1
  v=($(rg -o "❌ (\w+)" -r '$1' $log))
  # With a single invariant quint does not list it.
  if (( ${#v} == 0 && ${#INV} == 1 )) && rg -q "Invariant violated" $log; then v=($INV); fi
  if (( ${#v} == 0 )); then rg -q "ok\]" $log || { echo "$main: ERROR, see $log"; exit 1 }; break; fi
  seed=$(rg -o "seed=(0x[0-9a-f]+)" -r '$1' $log | head -1); len=$(rg -c "^\[State" $log)
  for x in $v; do bad+=("$x(len=$len,seed=$seed)"); INV=(${INV:#$x}); done
done
echo "$main: ${#bad} broken ${bad}"
