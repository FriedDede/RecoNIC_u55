#!/usr/bin/env bash
# run_order_chk_selftest.sh: compile + run the unit self-test of cache_order_checker (Xcelium, xrun). Usage: run_order_chk_selftest.sh [outdir]
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT=${1:-${CACHE_TB_OUT:-/tmp/cache_tb}/order_chk_selftest}
export CDS_XCELIUM=${CDS_XCELIUM:-/work/eda/cadence/2023-24/RHELx86/XCELIUM_23.03.007}
export PATH="$CDS_XCELIUM/tools/bin:$PATH"; export CDS_LIC_FILE=${CDS_LIC_FILE:-2008@LMW-2D.POLIMI.IT}
mkdir -p "$OUT"; cd "$OUT" || exit 2
xrun -64bit -nocopyright -sv -timescale 1ns/1ps -clean -xmlibdirname "$OUT/xcelium.d" "$HERE/cache_order_checker.sv" "$HERE/tb_cache_order_chk_selftest.sv" \
     -top tb_cache_order_chk_selftest -access +r -l xrun.log -exit > /dev/null 2>&1
grep -E '\*F,' xrun.log | head   # the *E,ERRSEV lines are the intended errors of the illegal cases
grep -E '^(case|SELFTEST|TEST )' xrun.log | grep -E 'SELFTEST|TEST ' 
grep -q '^TEST PASSED' xrun.log && ! grep -qE '\*F,|\*E,(CU|NOT|SV)' xrun.log
