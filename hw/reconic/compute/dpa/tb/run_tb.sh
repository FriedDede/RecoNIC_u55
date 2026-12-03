#!/usr/bin/env bash
# run_tb.sh: compile and run the DPA lane-interconnect testbenches with Questa.
#
# Usage: run_tb.sh [-t tb] [-s seed] [-g NAME=VAL]... [-p +plusarg]... [-o outdir] [-w] [-c] [-l]
#   -t tb     rx_router | tx_arbiter | skid | all (default all). rx_router = T1, tx_arbiter = T2, skid = dpa_axis_skid.
#   -s seed   seed (default 1); passed as -sv_seed and +seed.
#   -g N=V    TB parameter override (L=1|2|3|4, MD_DEPTH, MAX_INFLIGHT, USER_W...). Repeatable.
#   -p arg    extra vsim plusarg, e.g. -p +test=hol  -p +npkts=3000  -p +timeout_us=50000. Repeatable.
#   -o dir    output directory (one run per directory). Default: $DPA_TB_OUT/<tb>_s<seed>_<params>, else
#             /tmp/dpa_tb/... (the lead's runs use the session scratchpad sim/ folder).
#   -d DEF    extra vlog define (e.g. -d TB_PACKED_PORTS when the RTL port arrays are packed). Repeatable.
#   -w        waves (+acc=npr, log -r /*)
#   -c        code + functional coverage (cov.ucdb, cov.txt)
#   -l        lint only (vlog -lint) and exit
# Env: DPA_TB_OUT (output root), DPA_RTL_DIR (alternative RTL dir for dpa_*.sv).
#
# Exit status 0 only if every selected TB printed "TEST PASSED" and no unexpected Questa errors.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DPA_DIR="${DPA_RTL_DIR:-$(cd "$HERE/.." && pwd)}"   # override: DPA_RTL_DIR=<dir with dpa_*.sv, dpa_pkg.sv> (mutation checks)
COMPUTE_DIR="$(cd "$HERE/../.." && pwd)"   # hw/reconic/compute
REPO="$(cd "$COMPUTE_DIR/../../.." && pwd)"
AXI_SRC="$REPO/hw/riscv-cores/hw/infra/axi_pulp/src"
AXI_INC="$REPO/hw/riscv-cores/hw/infra/axi_pulp/include"

TB=all
SEED=1
OUT=""
GOPTS=()
DEFS=()
PLUS=()
WAVES=0
COV=0
LINT=0
while getopts "t:s:g:d:o:p:wclh" opt; do
  case $opt in
    t) TB=$OPTARG ;;
    s) SEED=$OPTARG ;;
    g) GOPTS+=("$OPTARG") ;;
    d) DEFS+=("+define+$OPTARG") ;;
    o) OUT=$OPTARG ;;
    p) PLUS+=("$OPTARG") ;;
    w) WAVES=1 ;;
    c) COV=1 ;;
    l) LINT=1 ;;
    h|*) sed -n '2,19p' "$0"; exit 2 ;;
  esac
done

QUESTA_HOME=${QUESTA_HOME:-/work/eda/Siemens/2023-24/RHELx86/QUESTA-CORE-PRIME_2023.4/questasim/linux_x86_64}
export PATH="$QUESTA_HOME:$PATH"
export MGLS_LICENSE_FILE=${MGLS_LICENSE_FILE:-2003@LMW-2D.POLIMI.IT}
SIMLIB_INI=/work/amotta/sim_libs/questa2023_4/modelsim.ini

# packages first (metadata_pkg, axi_pkg -> dpa_pkg), then the DUTs, then the shared helper
PKGS=("$AXI_SRC/axi_pkg.sv" "$COMPUTE_DIR/packet_writer/metadata_pkg.sv" "$DPA_DIR/dpa_pkg.sv")
DUTS=("$DPA_DIR/dpa_axis_skid.sv" "$DPA_DIR/dpa_rx_router.sv" "$DPA_DIR/dpa_tx_arbiter.sv")
TBS_ALL=(skid rx_router tx_arbiter)
declare -A TBFILE=([skid]=tb_dpa_axis_skid [rx_router]=tb_dpa_rx_router [tx_arbiter]=tb_dpa_tx_arbiter)
if [[ "$TB" == all ]]; then SEL=("${TBS_ALL[@]}"); else SEL=("$TB"); fi
for t in "${SEL[@]}"; do
  [[ -n "${TBFILE[$t]:-}" ]] || { echo "run_tb.sh: unknown tb '$t'" >&2; exit 2; }
done
for f in "${PKGS[@]}" "${DUTS[@]}"; do
  [[ -f "$f" ]] || { echo "run_tb.sh: missing file $f" >&2; exit 2; }
done

VLOG=(vlog -64 -sv -timescale 1ns/1ps -suppress 8602 +incdir+"$AXI_INC" +incdir+"$AXI_INC/axi" "${DEFS[@]}")
rc=0
for t in "${SEL[@]}"; do
  top=${TBFILE[$t]}
  GTAG=$(printf '%s' "${GOPTS[*]:-}" | tr -c 'A-Za-z0-9=_' '_' | tr -s '_')
  if [[ -n "$OUT" && "${#SEL[@]}" -eq 1 ]]; then O=$OUT; else O=${OUT:-${DPA_TB_OUT:-/tmp/dpa_tb}}/${t}_s${SEED}${GTAG:+_$GTAG}; fi
  mkdir -p "$O"; cd "$O" || exit 2
  cp -f "$SIMLIB_INI" modelsim.ini; chmod u+w modelsim.ini
  rm -rf work; vlib work >/dev/null && vmap work work >/dev/null
  FILES=("${PKGS[@]}" "${DUTS[@]}" "$HERE/dpa_tb_bp.sv" "$HERE/$top.sv")
  if [[ $LINT -eq 1 ]]; then
    "${VLOG[@]}" -lint -work work "${FILES[@]}" -l lint.log >/dev/null
    st=$?
    echo "[$t] $(grep -E 'Errors: [0-9]+, Warnings: [0-9]+' lint.log | tail -1)  ($O/lint.log)"
    [[ $st -ne 0 ]] && rc=1
    continue
  fi
  COVC=(); [[ $COV -eq 1 ]] && COVC=(+cover=bcesf)
  echo "run_tb.sh: tb=$t seed=$SEED params=${GOPTS[*]:-default} plusargs=${PLUS[*]:-none} out=$O"
  "${VLOG[@]}" "${COVC[@]}" -work work "${FILES[@]}" -l compile.log >/dev/null
  if [[ $? -ne 0 ]]; then
    grep -E '^\*\* (Error|Fatal)' compile.log | head -20; echo "[$t] compile FAILED ($O/compile.log)"; rc=1; continue
  fi
  ACC=(); [[ $WAVES -eq 1 ]] && ACC=(+acc=npr)
  GARGS=(); for g in "${GOPTS[@]:-}"; do [[ -n "$g" ]] && GARGS+=("-G$g"); done
  vopt -64 -suppress 10016 "${ACC[@]}" "${COVC[@]}" "${GARGS[@]}" -L work -o tb_opt work.$top -l elaborate.log >/dev/null
  if [[ $? -ne 0 ]]; then
    grep -E '^\*\* (Error|Fatal)' elaborate.log | head -20; echo "[$t] elaboration FAILED ($O/elaborate.log)"; rc=1; continue
  fi
  DO=""; [[ $WAVES -eq 1 ]] && DO+="log -r /*; "
  [[ $COV -eq 1 ]] && DO+="coverage save -onexit cov.ucdb; "
  DO+="run -all; quit -f"
  VSIMC=(); [[ $COV -eq 1 ]] && VSIMC=(-coverage)
  vsim -64 -c "${VSIMC[@]}" -onfinish exit -sv_seed "$SEED" tb_opt +seed="$SEED" "${PLUS[@]}" -do "$DO" -l simulate.log >/dev/null
  [[ $COV -eq 1 && -f cov.ucdb ]] && vcover report -details -output cov.txt cov.ucdb >/dev/null 2>&1
  grep -E 'done:|coverage cg|Error count' simulate.log | sed 's/^# //' | tail -12
  UNEXP=$(grep -E '^# \*\* (Error|Fatal)' simulate.log | wc -l)
  VERDICT=$(grep -E '^# (TEST PASSED|TEST FAILED)' simulate.log | tail -1 | sed 's/^# //')
  if [[ $UNEXP -gt 0 ]]; then echo "[$t] $UNEXP Questa error/fatal lines:"; grep -E -A2 '^# \*\* (Error|Fatal)' simulate.log | head -12; fi
  echo "[$t] ${VERDICT:-NO VERDICT (crashed or killed)}  [$O/simulate.log]"
  [[ "$VERDICT" == "TEST PASSED" && $UNEXP -eq 0 ]] || rc=1
done
exit $rc
