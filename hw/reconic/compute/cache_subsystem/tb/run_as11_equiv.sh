#!/usr/bin/env bash
# run_as11_equiv.sh: AS11 of doc/uarch_cache_ways.md: WAYS=1 equivalence with the pre-ways RTL.
# Runs tb_cache_subsystem (all tests of the pre-ways list + as12) on the golden RTL (-D OLD_RTL, files of <pre_rtl_dir>: a copy of
# cache_subsystem/*.sv from before the ways change) and on the current RTL at WAYS=1, records the client + m_axi_mem channel trace
# of both, the common prefix compared (+trace=<file>: one "cycle hash" line per cycle in which any signal of the two interfaces changed) and compares them.
# Usage: run_as11_equiv.sh <pre_rtl_dir> [outroot] [-- "seeds" "lines"]   defaults: seeds "1 2 3", lines "64 128 256"
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PRE=${1:?usage: run_as11_equiv.sh <pre_rtl_dir> [outroot] [seeds] [lines]}
OUT=${2:-${CACHE_TB_OUT:-/tmp/cache_tb}/as11}
SEEDS=${3:-"1 2 3"}; LINES=${4:-"64 128 256"}
mkdir -p "$OUT"; rc=0
SUBST=""
for f in cache_ss_pkg cache_subsystem cache_filter cache_exec cache_axi_wrapper; do SUBST+="$f.sv=$PRE/$f.sv "; done
for L in $LINES; do
  # build once per line size (golden and new), then run the seeds
  first=1
  for sd in $SEEDS; do
    N=""; [[ $first -eq 0 ]] && N="-n"
    (export CACHE_TB_SUBST="$SUBST"; "$HERE/run_tb_cache_subsystem.sh" $N -D OLD_RTL -W 1 -L "$L" -s "$sd" -o "$OUT/old_L$L" -p "+trace=$OUT/old_L${L}_s$sd.trace" > "$OUT/old_L${L}_s$sd.log" 2>&1) &
    "$HERE/run_tb_cache_subsystem.sh" $N -W 1 -L "$L" -s "$sd" -o "$OUT/new_L$L" -p "+trace=$OUT/new_L${L}_s$sd.trace" > "$OUT/new_L${L}_s$sd.log" 2>&1
    wait
    first=0
    nl=$(wc -l < "$OUT/new_L${L}_s$sd.trace"); ol=$(wc -l < "$OUT/old_L${L}_s$sd.trace")
    # the current bench runs the AS tests (as1..as10, probes of the ways RTL) after the common list: compare the common prefix (the golden run's length)
    head -n "$ol" "$OUT/new_L${L}_s$sd.trace" > "$OUT/new_L${L}_s$sd.prefix"
    if [[ -s "$OUT/new_L${L}_s$sd.trace" ]] && cmp -s "$OUT/old_L${L}_s$sd.trace" "$OUT/new_L${L}_s$sd.prefix" && grep -q "TEST PASSED" "$OUT/old_L${L}_s$sd.log"; then
      echo "AS11 L=$L seed=$sd: IDENTICAL ($nl trace lines; golden $(grep -h '^TEST' "$OUT/old_L${L}_s$sd.log" | tail -1 | cut -c1-40), new $(grep -h -o 'TEST [A-Z]*' "$OUT/new_L${L}_s$sd.log" | tail -1))"
    else
      echo "AS11 L=$L seed=$sd: DIFFERENT (golden $ol lines, new $nl lines): $(cmp "$OUT/old_L${L}_s$sd.trace" "$OUT/new_L${L}_s$sd.prefix" 2>&1 | head -1)"; rc=1
    fi
  done
done
[[ $rc -eq 0 ]] && echo "AS11 PASSED" || echo "AS11 FAILED"
exit $rc
