#!/usr/bin/env bash
# run_tb.sh: compile and run the packet_reader testbench (tb_packet_reader, uarch_pw_pr.md T3) with Questa.
#
# Usage: run_tb.sh [-t test] [-s seed] [-g NAME=VAL]... [-o outdir] [-p +plusarg]... [-w] [-c] [-l] [-m]
#   -t test   all (default: T3.1-T3.11, T3.13-T3.16, T3.18, rand; not the perf test) | full (all + T3.12) |
#             t1..t16 | t18 | rand | t12 (perf)   (t17 runs inside t4; T3.19 = run with -g FETCH_BURST=1 / 16;
#             T3.20 is deferred to the lane testbench)
#   -s seed   seed (default 1); passed as -sv_seed and +seed
#   -g N=V    TB parameter override: MAX_INFLIGHT, FETCH_BURST, CACHE_LINE_BYTES (MAX_BURST follows L/64),
#             POLL_BACKOFF, RING_BASE, RD_CMD_Q_DEPTH, STS_DEPTH, RD_FIFO_DEPTH. Repeatable.
#   -o dir    output directory (default $PR_TB_OUT/<test>_s<seed>[_params], else the session scratchpad sim dir)
#   -p arg    extra vsim plusarg, e.g. -p +knobs=0 -p +perf_strict -p +perf_n=50 -p +n_rand=4 -p +verbose
#   -w        waves (+acc=npr, log -r /*)
#   -c        code coverage + functional coverage UCDB (cov.ucdb, cov.txt)
#   -l        lint only (vlog -lint) and exit
#   -m        regression matrix: L in {64,128} x FETCH_BURST in {1,8,16} (+ MAX_INFLIGHT=1) with -t all, runs sequentially
#
# Exit status: 0 only if the log has "TEST PASSED" and no unexpected Questa errors.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PW_DIR="$(cd "$HERE/.." && pwd)"                # packet_writer/
COMP_DIR="$(cd "$PW_DIR/.." && pwd)"            # compute/
DMA_DIR="$COMP_DIR/dma"
AXI_DIR="$(cd "$COMP_DIR/../../riscv-cores/hw/infra/axi_pulp" && pwd)"
TEST=all; SEED=1; OUT=""; GOPTS=(); PLUS=(); WAVES=0; COV=0; LINT=0; MATRIX=0
DEF_OUT=/tmp/claude-1001/-work-amotta-RECO-ONIC-V/8de94453-6710-4b6d-bee6-b2872564011e/scratchpad/sim

while getopts "t:s:g:o:p:wclmh" opt; do
  case $opt in
    t) TEST=$OPTARG ;;
    s) SEED=$OPTARG ;;
    g) GOPTS+=("-G$OPTARG") ;;
    o) OUT=$OPTARG ;;
    p) PLUS+=("$OPTARG") ;;
    w) WAVES=1 ;;
    c) COV=1 ;;
    l) LINT=1 ;;
    m) MATRIX=1 ;;
    h|*) sed -n '2,19p' "$0"; exit 2 ;;
  esac
done

if [[ $MATRIX -eq 1 ]]; then
  rc=0
  for cfg in "CACHE_LINE_BYTES=64 FETCH_BURST=8" "CACHE_LINE_BYTES=128 FETCH_BURST=8" "CACHE_LINE_BYTES=64 FETCH_BURST=1" \
             "CACHE_LINE_BYTES=64 FETCH_BURST=16" "CACHE_LINE_BYTES=64 FETCH_BURST=1 MAX_INFLIGHT=1"; do
    ga=(); for kv in $cfg; do ga+=(-g "$kv"); done
    "$0" -t "$TEST" -s "$SEED" "${ga[@]}" "${PLUS[@]/#/-p }" || rc=1
  done
  exit $rc
fi

QUESTA_HOME=${QUESTA_HOME:-/work/eda/Siemens/2023-24/RHELx86/QUESTA-CORE-PRIME_2023.4/questasim/linux_x86_64}
export PATH="$QUESTA_HOME:$PATH"
export MGLS_LICENSE_FILE=${MGLS_LICENSE_FILE:-2003@LMW-2D.POLIMI.IT}
SIMLIB_INI=${COMPILED_LIB_DIR:-/work/amotta/sim_libs/questa2023_4}/modelsim.ini

# compile order: packages, AXI interface, kvs_dma, desc/dpa packages, glue, DUT, models, TB
SRCS=(
  "$AXI_DIR/src/axi_pkg.sv"
  "$AXI_DIR/src/axi_intf.sv"
  "$DMA_DIR/kvs_pkg.sv"
  "$DMA_DIR/kvs_dma_pkg.sv" "$DMA_DIR/kvs_dma_fifo.sv" "$DMA_DIR/kvs_dma_sts_q.sv" "$DMA_DIR/kvs_dma_splitter.sv"
  "$DMA_DIR/kvs_dma_rd.sv" "$DMA_DIR/kvs_dma_wr.sv" "$DMA_DIR/kvs_dma.sv"
  "$COMP_DIR/cache_subsystem/cache_ss_pkg.sv"
  "$PW_DIR/desc_pkg.sv" "$PW_DIR/metadata_pkg.sv"
  "$COMP_DIR/dpa/dpa_pkg.sv"
  "$PW_DIR/kvs_dma_axi.sv" "$PW_DIR/packet_reader.sv"
  "$DMA_DIR/tb/kvs_dma_axi_slave.sv" "$HERE/pr_desc_mem.sv" "$HERE/tb_packet_reader.sv"
)
INCS=(+incdir+"$AXI_DIR/include/axi")
for f in "${SRCS[@]}"; do [[ -f "$f" ]] || { echo "run_tb.sh: missing $f" >&2; exit 2; }; done

if [[ -z "$OUT" ]]; then
  GTAG=$(printf '%s' "${GOPTS[*]:-}" | tr -c 'A-Za-z0-9=_' '_' | tr -s '_')
  OUT=${PR_TB_OUT:-$DEF_OUT}/${TEST}_s${SEED}${GTAG:+_$GTAG}
fi
mkdir -p "$OUT"; cd "$OUT" || exit 2
cp -f "$SIMLIB_INI" modelsim.ini; chmod u+w modelsim.ini
rm -rf work; vlib work >/dev/null && vmap work work >/dev/null
COVC=(); [[ $COV -eq 1 ]] && COVC=(+cover=bcesf)

if [[ $LINT -eq 1 ]]; then
  vlog -64 -sv -lint -pedanticerrors -timescale 1ns/1ps -suppress 8602 "${INCS[@]}" -work work "${SRCS[@]}" -l lint.log
  st=$?; grep -E 'Errors: [0-9]+, Warnings: [0-9]+' lint.log | tail -1; exit $st
fi

echo "run_tb.sh: test=$TEST seed=$SEED params=${GOPTS[*]:-default} out=$OUT"
vlog -64 -sv -timescale 1ns/1ps -suppress 8602 "${COVC[@]}" "${INCS[@]}" -work work "${SRCS[@]}" -l compile.log >/dev/null
if [[ $? -ne 0 ]]; then grep -E '^\*\* (Error|Fatal)' compile.log | head -20; echo "run_tb.sh: compile FAILED ($OUT/compile.log)"; exit 1; fi

ACC=(); [[ $WAVES -eq 1 ]] && ACC=(+acc=npr)
vopt -64 -suppress 10016 "${ACC[@]}" "${COVC[@]}" "${GOPTS[@]}" -L work -L xpm work.tb_packet_reader -o tb_opt -l elaborate.log >/dev/null
if [[ $? -ne 0 ]]; then grep -E '^\*\* (Error|Fatal)' elaborate.log | head -20; echo "run_tb.sh: elaboration FAILED ($OUT/elaborate.log)"; exit 1; fi

DO=""; [[ $WAVES -eq 1 ]] && DO+="log -r /*; "
[[ $COV -eq 1 ]] && DO+="coverage save -onexit cov.ucdb; "
DO+="run -all; quit -f"
VSIMC=(); [[ $COV -eq 1 ]] && VSIMC=(-coverage)
vsim -64 -c "${VSIMC[@]}" -onfinish exit -sv_seed "$SEED" tb_opt +test="$TEST" +seed="$SEED" "${PLUS[@]}" \
     -do "$DO" -l simulate.log >/dev/null
[[ $COV -eq 1 && -f cov.ucdb ]] && vcover report -details -output cov.txt cov.ucdb >/dev/null 2>&1

grep -E '^# (----|PERF|T3\.|tests run)' simulate.log | sed 's/^# //' | tail -60
# kvs_dma A16 ($error on reset with AXI transactions outstanding) is expected in the T3.13 mid-burst/mid-packet resets
UNEXP=$(grep -E '^# \*\* (Error|Fatal)' simulate.log | grep -vc 'reset with AXI transactions outstanding')
VERDICT=$(grep -E '^# (TEST PASSED|TEST FAILED)' simulate.log | tail -1 | sed 's/^# //')
[[ $UNEXP -gt 0 ]] && { echo "run_tb.sh: $UNEXP Questa error/fatal lines:"; grep -E -A2 '^# \*\* (Error|Fatal)' simulate.log | head -20; }
grep -E '^# \[[0-9]+\] ERROR|ERROR:' simulate.log | head -15
echo "${VERDICT:-NO VERDICT (simulation crashed or was killed)}  [$OUT/simulate.log]"
[[ "$VERDICT" == "TEST PASSED"* && $UNEXP -eq 0 ]]
