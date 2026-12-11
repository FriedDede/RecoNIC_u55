#!/usr/bin/env bash
# run_as11_equiv.sh: AS11 (uarch_cache_ways.md) / F13 (uarch_cache_v3.md section 17): the current RTL with OOO_EN=0 is cycle-exact with the golden RTL.
# Runs tb_cache_subsystem (all tests; the OOO-only tests are SKIPPED on both sides and leave no trace) on the golden RTL (the files of <golden_rtl_dir>: a copy of
# cache_subsystem/*.sv, e.g. of git HEAD before the change) and on the current RTL at OOO_EN=0 (-O 0 when the package has CACHE_OOO_EN), records the client + m_axi_mem channel
# trace of both ("cycle hash" per cycle in which any signal of the two interfaces changed, +trace=<file>) and compares them. The same bench source is used on both sides.
# SUBST: every file of the current cache_subsystem/*.sv (cache_ss_pkg, cache_subsystem, cache_filter, cache_exec, cache_axi_wrapper, cache_wbuf, cache_mem_if,
# cache_line_splitter, cache_fifo, ... and the new v3 files) is replaced by its golden copy of the same name; a file that the golden dir does not have is dropped from the list.
# Usage: run_as11_equiv.sh <golden_rtl_dir> [outroot] [seeds] [lines] [ways]     defaults: seeds "1 2 3", lines "64 128 256", ways "1 4"
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PRE=${1:?usage: run_as11_equiv.sh <golden_rtl_dir> [outroot] [seeds] [lines] [ways]}
OUT=${2:-${CACHE_TB_OUT:-/tmp/cache_tb}/as11}
SEEDS=${3:-"1 2 3"}; LINES=${4:-"64 128 256"}; WAYSL=${5:-"1 4"}
mkdir -p "$OUT"; rc=0
SUBST=""
for f in "$HERE"/../*.sv; do
  b=$(basename "$f")
  if [[ -f $PRE/$b ]]; then SUBST+="$b=$PRE/$b "; else SUBST+="$b=- "; fi
done
OOOARG=""; grep -q 'CACHE_OOO_EN' "$HERE/../cache_ss_pkg.sv" && OOOARG="-O 0"
echo "AS11: golden $PRE, current RTL ${OOOARG:-(no OOO_EN in the package: v2)}; ways [$WAYSL] lines [$LINES] seeds [$SEEDS]"
for W in $WAYSL; do for L in $LINES; do
  # build once per (W, L) (golden and new), then run the seeds
  first=1
  for sd in $SEEDS; do
    N=""; [[ $first -eq 0 ]] && N="-n"
    tag=W${W}_L${L}_s$sd
    (export CACHE_TB_SUBST="$SUBST"; "$HERE/run_tb_cache_subsystem.sh" $N -W "$W" -L "$L" -s "$sd" -o "$OUT/old_W${W}_L$L" -p "+trace=$OUT/old_$tag.trace" > "$OUT/old_$tag.log" 2>&1) &
    "$HERE/run_tb_cache_subsystem.sh" $N $OOOARG -W "$W" -L "$L" -s "$sd" -o "$OUT/new_W${W}_L$L" -p "+trace=$OUT/new_$tag.trace" > "$OUT/new_$tag.log" 2>&1
    wait
    first=0
    nl=$(wc -l < "$OUT/new_$tag.trace"); ol=$(wc -l < "$OUT/old_$tag.trace")
    if [[ -s "$OUT/new_$tag.trace" ]] && cmp -s "$OUT/old_$tag.trace" "$OUT/new_$tag.trace" && grep -q "TEST PASSED" "$OUT/old_$tag.log" && grep -q "TEST PASSED" "$OUT/new_$tag.log"; then
      echo "AS11 W=$W L=$L seed=$sd: IDENTICAL ($nl trace lines; golden: $(grep -h -o 'TEST PASSED.*' "$OUT/old_$tag.log" | tail -1 | cut -c1-60), new: $(grep -h -o 'TEST PASSED.*' "$OUT/new_$tag.log" | tail -1 | cut -c1-60))"
    else
      echo "AS11 W=$W L=$L seed=$sd: DIFFERENT (golden $ol lines, new $nl lines; verdicts: golden '$(grep -h -E '^TEST (PASSED|FAILED)' "$OUT/old_$tag.log" | tail -1 | cut -c1-50)' new '$(grep -h -E '^TEST (PASSED|FAILED)' "$OUT/new_$tag.log" | tail -1 | cut -c1-50)'): $(cmp "$OUT/old_$tag.trace" "$OUT/new_$tag.trace" 2>&1 | head -1)"; rc=1
    fi
  done
done; done
[[ $rc -eq 0 ]] && echo "AS11 PASSED" || echo "AS11 FAILED"
exit $rc
