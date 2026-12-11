#!/usr/bin/env bash
# run_nmshr_bounds.sh (O16): N_MSHR = 1 and 65 must fail at elaboration (the $error of the initial generate block of cache_sched_ooo / cache_subsystem, spec 1);
# N_MSHR = 2 and 64 must build and run (-t o16). (a rejection by any elaboration error counts: N_MSHR = 1 already fails in cache_fifo before the $fatal asserts)
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; OUT=${CACHE_TB_OUT:-/tmp/cache_tb}/nmshr_bounds; rc=0
grep -q 'CACHE_OOO_EN' "$HERE/../cache_ss_pkg.sv" || { echo "PENDING: no v3 RTL"; exit 3; }
for M in 1 65; do
  r=$("$HERE/run_tb_cache_subsystem.sh" -O 1 -M $M -t o16 -o "$OUT/M$M" 2>&1)
  if echo "$r" | grep -qE 'TEST PASSED'; then echo "N_MSHR=$M: ran to a pass (the elaboration assert is missing)"; rc=1
  elif grep -rqE '\*E.*(N_MSHR|elaboration)|N_MSHR' "$OUT/M$M/build/"*.log "$OUT/M$M/runs/"*/simulate.log 2>/dev/null; then echo "N_MSHR=$M: rejected (OK)"
  elif grep -lE '\*E' "$OUT/M$M/build/"elaborate*.log >/dev/null 2>&1 && ! ls "$OUT/M$M/runs/"*/simulate.log >/dev/null 2>&1; then
    echo "N_MSHR=$M: rejected at elaboration (OK; first error: $(grep -hE '\*E' "$OUT/M$M/build/"elaborate*.log | head -1 | cut -c1-140))"
  else echo "N_MSHR=$M: failed, but no elaboration error and no N_MSHR message found: check $OUT/M$M"; rc=1; fi
done
for M in 2 64; do "$HERE/run_tb_cache_subsystem.sh" -O 1 -M $M -t o16 -o "$OUT/M$M" 2>&1 | grep -E '^\[cache_tb' || rc=1; done
exit $rc
