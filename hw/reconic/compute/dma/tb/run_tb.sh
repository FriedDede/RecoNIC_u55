#!/usr/bin/env bash
# run_tb.sh: compile and run the kvs_dma block testbench with Questa.
#
# Usage: run_tb.sh [-t test] [-s seed] [-g NAME=VAL]... [-d DEFINE]... [-o outdir] [-p +plusarg]...
#                  [-w] [-c] [-l] [-r rtl_dir]
#   -t test   test name or "all" (default all). See kvs_dma_tb.sv run_one().
#   -s seed   seed (default 1); passed as -sv_seed and +seed.
#   -g N=V    DUT/TB parameter override (MAX_OUTSTANDING_RD, MAX_OUTSTANDING_WR, RD_FIFO_DEPTH,
#             MAX_BURST, RD_CMD_Q_DEPTH, WR_CMD_Q_DEPTH, STS_DEPTH, RD_AR_CREDIT). Repeatable.
#   -d DEF    vlog define (kvs_pkg is fixed 32-bit: no __au280__ variant any more). Repeatable.
#             Repeatable. The out dir name gets a _<DEF> suffix when -o is not given.
#   -o dir    output directory. Default: $KVS_DMA_TB_OUT/<test>_s<seed>[_params] when that
#             variable is set, else /tmp/kvs_dma_tb/... (fallback). One run per directory.
#   -p arg    extra vsim plusarg (e.g. -p +n=100 -p +verbose). Repeatable.
#   -w        waves: +acc=npr and log -r /* into vsim.wlf
#   -c        code coverage + functional coverage UCDB (cov.ucdb, cov.txt)
#   -l        lint only (vlog -lint) and exit
#   -r dir    RTL directory (default: the dma/ folder next to this script)
#
# Exit status: 0 only if the log has "TEST PASSED" and no unexpected Questa errors.
# Expected DUT messages: "unaligned SADDR" $errors from the fields test (A13).
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RTL_DIR="$(cd "$HERE/.." && pwd)"
TEST=all
SEED=1
OUT=""
GOPTS=()
DEFS=()
PLUS=()
WAVES=0
COV=0
LINT=0

while getopts "t:s:g:d:o:p:wclr:h" opt; do
  case $opt in
    t) TEST=$OPTARG ;;
    s) SEED=$OPTARG ;;
    g) GOPTS+=("-G$OPTARG") ;;
    d) DEFS+=("+define+$OPTARG") ;;
    o) OUT=$OPTARG ;;
    p) PLUS+=("$OPTARG") ;;
    w) WAVES=1 ;;
    c) COV=1 ;;
    l) LINT=1 ;;
    r) RTL_DIR=$(cd "$OPTARG" && pwd) ;;
    h|*) sed -n '2,20p' "$0"; exit 2 ;;
  esac
done

# Questa (questasim skill)
QUESTA_HOME=${QUESTA_HOME:-/work/eda/Siemens/2023-24/RHELx86/QUESTA-CORE-PRIME_2023.4/questasim/linux_x86_64}
export PATH="$QUESTA_HOME:$PATH"
export MGLS_LICENSE_FILE=${MGLS_LICENSE_FILE:-2003@LMW-2D.POLIMI.IT}
SIMLIB_INI=/work/amotta/sim_libs/questa2023_4/modelsim.ini   # xpm (uarch §14 R3)

SRCS=()
RTL_FILES=(kvs_pkg.sv kvs_dma_pkg.sv kvs_dma_fifo.sv kvs_dma_sts_q.sv kvs_dma_splitter.sv kvs_dma_rd.sv kvs_dma_wr.sv kvs_dma.sv)
for f in "${RTL_FILES[@]}"; do
  if [[ ! -f "$RTL_DIR/$f" ]]; then echo "run_tb.sh: missing RTL file $RTL_DIR/$f" >&2; exit 2; fi
  SRCS+=("$RTL_DIR/$f")
done
SRCS+=("$HERE/kvs_dma_axi_slave.sv" "$HERE/kvs_dma_tb.sv")

if [[ -z "$OUT" ]]; then
  GTAG=$(printf '%s' "${GOPTS[*]:-}" | tr -c 'A-Za-z0-9=_' '_' | tr -s '_')
  DTAG=$(printf '%s' "${DEFS[*]:-}" | tr -c 'A-Za-z0-9_' '_' | tr -s '_')
  OUT=${KVS_DMA_TB_OUT:-/tmp/kvs_dma_tb}/${TEST}_s${SEED}${GTAG:+_$GTAG}${DTAG:+_$DTAG}
fi
mkdir -p "$OUT"
cd "$OUT" || exit 2
cp -f "$SIMLIB_INI" modelsim.ini
chmod u+w modelsim.ini
rm -rf work
vlib work >/dev/null && vmap work work >/dev/null

COVC=()
[[ $COV -eq 1 ]] && COVC=(+cover=bcesf)

if [[ $LINT -eq 1 ]]; then
  vlog -64 -sv -lint -timescale 1ns/1ps -suppress 8602 "${DEFS[@]}" -work work "${SRCS[@]}" -l lint.log
  st=$?
  grep -E 'Errors: [0-9]+, Warnings: [0-9]+' lint.log | tail -1
  exit $st
fi

echo "run_tb.sh: test=$TEST seed=$SEED params=${GOPTS[*]:-default} defines=${DEFS[*]:-none} out=$OUT"
vlog -64 -sv -timescale 1ns/1ps -suppress 8602 "${COVC[@]}" "${DEFS[@]}" -work work "${SRCS[@]}" -l compile.log > /dev/null
if [[ $? -ne 0 ]]; then
  grep -E '^\*\* (Error|Fatal)' compile.log | head -20
  echo "run_tb.sh: compile FAILED ($OUT/compile.log)"; exit 1
fi

ACC=()
[[ $WAVES -eq 1 ]] && ACC=(+acc=npr)
VCOV=()
[[ $COV -eq 1 ]] && VCOV=(+cover=bcesf)
vopt -64 -suppress 10016 "${ACC[@]}" "${VCOV[@]}" "${GOPTS[@]}" -L work -L xpm work.kvs_dma_tb -o tb_opt -l elaborate.log > /dev/null
if [[ $? -ne 0 ]]; then
  grep -E '^\*\* (Error|Fatal)' elaborate.log | head -20
  echo "run_tb.sh: elaboration FAILED ($OUT/elaborate.log)"; exit 1
fi

DO=""
[[ $WAVES -eq 1 ]] && DO+="log -r /*; "
[[ $COV -eq 1 ]] && DO+="coverage save -onexit cov.ucdb; "
DO+="run -all; quit -f"
VSIMC=()
[[ $COV -eq 1 ]] && VSIMC=(-coverage)

vsim -64 -c "${VSIMC[@]}" -onfinish exit -sv_seed "$SEED" tb_opt +test="$TEST" +seed="$SEED" "${PLUS[@]}" \
     -do "$DO" -l simulate.log > /dev/null
[[ $COV -eq 1 && -f cov.ucdb ]] && vcover report -details -output cov.txt cov.ucdb > /dev/null 2>&1

# verdict
grep -E '==== END|^# COVERAGE|P4:|P5:|P6:|P9|F14:|max outstanding|stall:|awwait:|timeout:' simulate.log | sed 's/^# //'
UNEXP=$(grep -E '^# \*\* (Error|Fatal)' simulate.log | grep -vi 'unaligned' | wc -l)
VERDICT=$(grep -E '^# (TEST PASSED|TEST FAILED)' simulate.log | tail -1 | sed 's/^# //')
if [[ $UNEXP -gt 0 ]]; then
  echo "run_tb.sh: $UNEXP unexpected Questa error/fatal lines (DUT assertions?):"
  grep -E -A2 '^# \*\* (Error|Fatal)' simulate.log | grep -vi 'unaligned' | head -20
fi
echo "${VERDICT:-NO VERDICT (simulation crashed or was killed)}  [$OUT/simulate.log]"
if [[ "$VERDICT" == "TEST PASSED" && $UNEXP -eq 0 ]]; then exit 0; else exit 1; fi
