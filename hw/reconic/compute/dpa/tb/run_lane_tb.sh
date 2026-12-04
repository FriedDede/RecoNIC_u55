#!/usr/bin/env bash
# run_lane_tb.sh: build + run the DPA lane / wrapper / dm_control testbenches (Questa), real CE_VEX, cache, desc_mem, kvs_dma.
#
# Usage: run_lane_tb.sh [-b lane|wrapper|dm] [-t test] [-s seed] [-L line_bytes] [-e 0|1] [-g NAME=VAL]... [-p +plusarg]...
#                       [-o outroot] [-w] [-c] [-n]
#   -b bench   lane (tb_dpa_lane, default), wrapper (tb_dpa_wrapper), dm (tb_dpa_dm)
#   -t test    +test=<name> (see the header of tb_dpa_lane.sv / tb_dpa_wrapper.sv / tb_dpa_dm.sv)
#   -s seed    seed (+seed and -sv_seed), default 1
#   -L bytes   CACHE_BLOCK_SIZE (64, 128, 256; always overrides the package default): scratch copy of cache_ss_pkg
#   -e 0|1     ENABLE_CACHE (lane bench: parameter EC; wrapper bench: scratch copy of dpa_pkg)
#   -g N=V     extra top-level parameter override (vopt -G), repeatable
#   -p arg     extra vsim plusarg, repeatable
#   -o dir     output root (default $DPA_TB_OUT or /tmp/dpa_lane_tb)
#   -W ways    lane cache associativity (cache_ss_pkg::CACHE_WAYS: compile define CACHE_WAYS_DEFAULT + firmware CACHE_WAYS), 1/2/4/8, default 4 (= the package default)
#   -H 0|1     lane cache index hash (cache_ss_pkg::CACHE_INDEX_HASH: compile define CACHE_INDEX_HASH_DEFAULT + firmware CACHE_HASH), default 1
#   -F n       coherence payload FLUSH_MODE (0 none, 1 whole D$, 2 single lines); default = the payload Makefile default
#   -w         waves (log -r /*)    -c  coverage (+cover, ucdb)    -n  reuse the compiled library of this config
# Output dir: <outroot>/<bench>_<test>_s<seed>_L<L>_ec<E>/ (simulate.log), compiled library in <outroot>/cfg_<bench>_L<L>_ec<E>/
# Exit status 0 only if TEST PASSED and no unexpected ** Error / ** Fatal lines.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../../../.." && pwd)"
BENCH=lane; TEST=basic; SEED=1; LINE=64; EC=1; GOPTS=(); PLUS=(); OUTROOT=${DPA_TB_OUT:-/tmp/dpa_lane_tb}; WAVES=0; COV=0; REUSE=0; FM=; WAYS=4; HASH=1
while getopts "b:t:s:L:e:g:p:o:F:W:H:wcn" o; do case $o in
  b) BENCH=$OPTARG;; t) TEST=$OPTARG;; s) SEED=$OPTARG;; L) LINE=$OPTARG;; e) EC=$OPTARG;; g) GOPTS+=("-G$OPTARG");;
  p) PLUS+=("$OPTARG");; o) OUTROOT=$OPTARG;; F) FM=$OPTARG;; W) WAYS=$OPTARG;; H) HASH=$OPTARG;; w) WAVES=1;; c) COV=1;; n) REUSE=1;; *) sed -n 2,20p "$0"; exit 2;; esac; done

export QUESTA_HOME=${QUESTA_HOME:-/work/eda/Siemens/2023-24/RHELx86/QUESTA-CORE-PRIME_2023.4/questasim/linux_x86_64}
export PATH="$QUESTA_HOME:$PATH"
export MGLS_LICENSE_FILE=${MGLS_LICENSE_FILE:-2003@LMW-2D.POLIMI.IT}
export DPA_TB_OUT=${DPA_TB_OUT:-}
SIMLIB=/work/amotta/sim_libs/questa2023_4
VIVADO_DIR=$(dirname "$(dirname "$(readlink -f "$(command -v vivado)")")")
BUILD=${DPA_TB_BUILD:-$OUTROOT/build}          # firmware, bootrom, file lists
VEX_RTL=$ROOT/build/au55c/compute_engine/vexriscv/VexRiscvU55.v
case $BENCH in lane) TOP=tb_dpa_lane;; wrapper) TOP=tb_dpa_wrapper;; dm) TOP=tb_dpa_dm;; *) echo "bad bench"; exit 2;; esac
# the cache geometry is part of the build: names get a suffix only for a non-default way count / hash (4 ways, hash on)
WH=""; [[ $WAYS -ne 4 || $HASH -ne 1 ]] && WH=_w${WAYS}h${HASH}
CFG=cfg_${BENCH}_L${LINE}_ec${EC}${WH}${CFGTAG:-}
CFGDIR=$OUTROOT/$CFG
RUNDIR=$OUTROOT/${BENCH}_${TEST}_s${SEED}_L${LINE}_ec${EC}${WH}${CFGTAG:-}${FM:+_f$FM}${RUNTAG:-}
mkdir -p "$BUILD" "$OUTROOT"
# one builder per config: parallel launches wait on the lock, then reuse the finished build (-n)
exec 9>"$OUTROOT/$CFG.lock"; flock 9

# ---- firmware (bootrom with mailbox, loopback payload): once per outroot
if [[ ! -f $BUILD/bootrom/bootrom.sv ]]; then
  make -C "$ROOT/sw/dpa/bootrom/vex" BUILD_DIR="$BUILD/bootrom" all > "$BUILD/bootrom.log" 2>&1 || { echo "bootrom build failed ($BUILD/bootrom.log)"; exit 3; }
fi
if [[ ! -f $BUILD/fw/dpa_loopback.hex ]]; then
  make -C "$ROOT/sw/dpa/payloads/descriptors_test" BUILD_DIR="$BUILD/fw" all > "$BUILD/fw.log" 2>&1 || { echo "payload build failed ($BUILD/fw.log)"; exit 3; }
fi
HEX=$BUILD/fw/dpa_loopback.hex
# coherence payload (CE reads and transforms the packets) for the coh* tests
if [[ $TEST == coh* || $TEST == perf ]]; then
  FWD=fw_coh_L${LINE}${WH}${FM:+_f$FM}
  if [[ ! -f $BUILD/$FWD/dpa_coh.hex ]]; then
    make -C "$ROOT/sw/dpa/payloads/coherence_test" BUILD_DIR="$BUILD/$FWD" CACHE_L=$LINE CACHE_SIZE_LOG2=$(python3 -I -c "import re,sys;m=re.search(r'CACHE_SIZE\s*=\s*([0-9]+)\s*\*\s*([0-9]+)',open(sys.argv[1]).read());print((int(m.group(1))*int(m.group(2))).bit_length()-1)" "$ROOT/hw/reconic/compute/cache_subsystem/cache_ss_pkg.sv") CACHE_WAYS=$WAYS CACHE_HASH=$HASH ${FM:+FLUSH_MODE=$FM} all > "$BUILD/$FWD.log" 2>&1 || { echo "coherence payload build failed ($BUILD/$FWD.log)"; exit 3; }
  fi
  HEX=$BUILD/$FWD/dpa_coh.hex
fi

# ---- compile + elaborate (once per config)
if [[ $REUSE -eq 0 || ! -f $CFGDIR/.done ]]; then
  rm -rf "$CFGDIR"; mkdir -p "$CFGDIR/fl"; cd "$CFGDIR" || exit 2
  cp "$SIMLIB/modelsim.ini" modelsim.ini; chmod u+w modelsim.ini
  python3 -I "$ROOT/hw/reconic/compute/gen_ce_filelist.py" -tool questasim -core vex -bootrom "$BUILD/bootrom/bootrom.sv" -vex-rtl "$VEX_RTL" -o fl > fl.log 2>&1 || { echo "gen_ce_filelist failed"; cat fl.log; exit 3; }
  # scratch package copies (line size / ENABLE_CACHE): the file list holds paths relative to fl/
  CS=$(grep -n 'cache_ss_pkg.sv' fl/dpa.f | head -1 | cut -d: -f1)
  if true; then   # always: the package default line size is not 64 any more
    mkdir -p pk; sed -E "s/(CACHE_BLOCK_SIZE *= *)[0-9]+/\1$LINE/" "$ROOT/hw/reconic/compute/cache_subsystem/cache_ss_pkg.sv" > pk/cache_ss_pkg.sv
    sed -i "${CS}s#.*#$CFGDIR/pk/cache_ss_pkg.sv#" fl/dpa.f
  fi
  if [[ $BENCH != lane && $EC -eq 0 ]]; then
    mkdir -p pk; sed -E "s/(ENABLE_CACHE *= *)1/\10/" "$ROOT/hw/reconic/compute/dpa/dpa_pkg.sv" > pk/dpa_pkg.sv
    DS=$(grep -n 'dpa/dpa_pkg.sv' fl/dpa.f | head -1 | cut -d: -f1)
    sed -i "${DS}s#.*#$CFGDIR/pk/dpa_pkg.sv#" fl/dpa.f
  fi
  # mutation / what-if: DPA_FILTER_OVERRIDE=<alternative cache_filter.sv> replaces the one in the file list
  if [[ -n ${DPA_FILTER_OVERRIDE:-} ]]; then FS=$(grep -n 'cache_filter.sv' fl/dpa.f | head -1 | cut -d: -f1); sed -i "${FS}s#.*#$DPA_FILTER_OVERRIDE#" fl/dpa.f; fi
  vlib work > /dev/null; vmap work work > /dev/null
  COVC=(); [[ $COV -eq 1 ]] && COVC=(+cover=bcesf)
  DPA=$ROOT/hw/reconic/compute/dpa
  SRCS=("$DPA/dpa_lane.sv")
  [[ $BENCH == wrapper ]] && SRCS+=("$DPA/dpa_wrapper.sv")
  if [[ $BENCH == dm ]]; then SRCS=("$ROOT/hw/reconic/compute/packet_writer/dm_control.sv" "$ROOT/hw/reconic/compute/packet_writer/dma_packet_writer.sv"); fi
  CLKIP=$ROOT/sim/build/ip/xlnx_clk_gen_cluster   # Vivado-generated MMCM wrapper of the CE clock generator (sim flow output, read only)
  vlog -64 -timescale 1ns/1ps "$CLKIP/xlnx_clk_gen_cluster_clk_wiz.v" "$CLKIP/xlnx_clk_gen_cluster.v" -work work -l clkip.log > /dev/null
  vlog -64 -sv -mfcu -timescale 1ns/1ps +define+CE_VEX +define+QUESTA +define+CACHE_WAYS_DEFAULT=$WAYS +define+CACHE_INDEX_HASH_DEFAULT=$HASH "${COVC[@]}" -F fl/dpa_inc.f -F fl/dpa.f "${SRCS[@]}" \
       "$HERE/dpa_tb_lib.sv" +incdir+"$HERE" "$HERE/$TOP.sv" "$VIVADO_DIR/data/verilog/src/glbl.v" -l compile.log > /dev/null
  grep -E '^\*\* (Error|Fatal)' compile.log | head -20
  if ! grep -qE 'Errors: 0,' compile.log; then echo "compile FAILED ($CFGDIR/compile.log)"; exit 4; fi
  vopt -64 -suppress 7061 -suppress 10016 "${COVC[@]}" $([[ $WAVES -eq 1 ]] && echo +acc=npr) -L work -L unisims_ver -L xpm -L secureip work.$TOP work.glbl "${GOPTS[@]}" \
       $([[ $BENCH == lane ]] && echo "-GEC=$EC") -o tb_opt -l elaborate.log > /dev/null
  grep -E '^\*\* (Error|Fatal)' elaborate.log | head -20
  [[ -f elaborate.log ]] && grep -qE 'Errors: 0,' elaborate.log || { echo "elaboration FAILED ($CFGDIR/elaborate.log)"; exit 4; }
  touch .done
fi

exec 9>&-   # release the build lock
# ---- run
rm -rf "$RUNDIR"; mkdir -p "$RUNDIR"; cd "$RUNDIR" || exit 2
[[ $TEST == perf ]] && PLUS+=(+perf)
DO=""; [[ $WAVES -eq 1 ]] && DO+="log -r /*; "
[[ $COV -eq 1 ]] && DO+="coverage save -onexit cov.ucdb; "
DO+="run -all; quit -f"
VSIMC=(); [[ $COV -eq 1 ]] && VSIMC=(-coverage)
echo "run: bench=$BENCH test=$TEST seed=$SEED L=$LINE EC=$EC W=$WAYS H=$HASH out=$RUNDIR"
t0=$(date +%s)
vsim -64 -c -modelsimini "$CFGDIR/modelsim.ini" -lib "$CFGDIR/work" "${VSIMC[@]}" -onfinish exit -sv_seed "$SEED" tb_opt \
     +test="$TEST" +seed="$SEED" +payload="$HEX" "${PLUS[@]}" -do "$DO" -l simulate.log > /dev/null 2>&1
t1=$(date +%s)
# allowed DUT-side messages: kvs_dma's reset-with-outstanding check fires by design when a test pulls the reset mid-traffic
ALLOW='NOMATCH^'; [[ $TEST == reset ]] && ALLOW='reset with AXI transactions outstanding'
# T4P.6 enlarges PKT_FIFO_DEPTH to 1024 on purpose: dm_control's own MetaFifoDepthRange init assertion (META >= PKT) fires by construction
[[ $BENCH == dm ]] && ALLOW='MetaFifoDepthRange'
UNEXP=$(grep -E '^# \*\* (Error|Fatal)' simulate.log | grep -vE "$ALLOW" | wc -l)
VERDICT=$(grep -E '^# (TEST PASSED|TEST FAILED)' simulate.log | tail -1 | sed 's/^# //')
grep -E 'T4|T5|T7|D2[0-9]|stats:|arb:|coverage:|NOTE|NEG|payload|COH|PERF|ARB|CROOM|STALEGO' simulate.log | sed 's/^# //' | head -40
[[ $UNEXP -gt 0 ]] && { echo "$UNEXP unexpected Questa error/fatal lines:"; grep -E -A1 '^# \*\* (Error|Fatal)' simulate.log | head -12; }
grep -E 'TBERR' simulate.log | head -8
echo "[$BENCH/$TEST seed $SEED L=$LINE EC=$EC] ${VERDICT:-NO VERDICT (crashed/killed)}  ($((t1-t0)) s wall)  [$RUNDIR/simulate.log]"
[[ "$VERDICT" == TEST\ PASSED* && $UNEXP -eq 0 ]]
