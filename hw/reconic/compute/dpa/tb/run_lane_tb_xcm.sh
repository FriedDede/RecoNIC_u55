#!/usr/bin/env bash
# run_lane_tb_xcm.sh: build + run the DPA lane / wrapper / dm_control testbenches (Xcelium 23.03), real CE (CE_VEX or CE_VEX2), cache, desc_mem, kvs_dma.
#
# Usage: run_lane_tb.sh [-b lane|wrapper|dm] [-t test] [-s seed] [-L line_bytes] [-e 0|1] [-g NAME=VAL]... [-p +plusarg]...
#                       [-o outroot] [-w] [-c] [-n]
#   -b bench   lane (tb_dpa_lane, default), wrapper (tb_dpa_wrapper), dm (tb_dpa_dm)
#   -t test    +test=<name> (see the header of tb_dpa_lane.sv / tb_dpa_wrapper.sv / tb_dpa_dm.sv)
#   -s seed    seed (+seed and -sv_seed), default 1
#   -L bytes   CACHE_BLOCK_SIZE (64, 128, 256; always overrides the package default): scratch copy of cache_ss_pkg
#   -e 0|1     ENABLE_CACHE (lane bench: parameter EC; wrapper bench: scratch copy of dpa_pkg)
#   -g N=V     extra top-level parameter override (xmelab -defparam), repeatable
#   -p arg     extra xmsim plusarg, repeatable
#   -o dir     output root (default $DPA_TB_OUT or /tmp/dpa_lane_tb)
#   -W ways    lane cache associativity (cache_ss_pkg::CACHE_WAYS: compile define CACHE_WAYS_DEFAULT + firmware CACHE_WAYS), 1/2/4/8, default 4 (= the package default)
#   -H 0|1     lane cache index hash (cache_ss_pkg::CACHE_INDEX_HASH: compile define CACHE_INDEX_HASH_DEFAULT + firmware CACHE_HASH), default 1
#   -F n       coherence payload FLUSH_MODE (0 none, 1 whole D$, 2 single lines); default = the payload Makefile default
#   -w         waves (SHM probe)    -c  coverage (-coverage all, cov_work)    -n  reuse the compiled library of this config
# DPA_TB_EXTRA="files..." adds extra TB sources (probes) to the compile.
# CE_CORE=vex|vex2 selects the compute engine (default vex): vex2 = VexiiRiscv (compute_engine_vex2, define CE_VEX2, netlist
#   build/au55c/compute_engine/vexiiriscv/VexiiRiscvU55.v, same bootrom and payloads); its config / run dirs get the suffix _vex2.
# Output dir: <outroot>/<bench>_<test>_s<seed>_L<L>_ec<E>/ (simulate.log), compiled library in <outroot>/cfg_<bench>_L<L>_ec<E>/
# Exit status 0 only if TEST PASSED and no unexpected ** Error / ** Fatal lines.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../../../.." && pwd)"
BENCH=lane; TEST=basic; SEED=1; LINE=64; EC=1; GOPTS=(); PLUS=(); OUTROOT=${DPA_TB_OUT:-/tmp/dpa_lane_tb}; WAVES=0; COV=0; REUSE=0; FM=; WAYS=4; HASH=1
while getopts "b:t:s:L:e:g:p:o:F:W:H:wcn" o; do case $o in
  b) BENCH=$OPTARG;; t) TEST=$OPTARG;; s) SEED=$OPTARG;; L) LINE=$OPTARG;; e) EC=$OPTARG;; g) GOPTS+=("$OPTARG");;
  p) PLUS+=("$OPTARG");; o) OUTROOT=$OPTARG;; F) FM=$OPTARG;; W) WAYS=$OPTARG;; H) HASH=$OPTARG;; w) WAVES=1;; c) COV=1;; n) REUSE=1;; *) sed -n 2,21p "$0"; exit 2;; esac; done

export CDS_XCELIUM=${CDS_XCELIUM:-/work/eda/cadence/2023-24/RHELx86/XCELIUM_23.03.007}
export PATH="$CDS_XCELIUM/tools/bin:$PATH"
export CDS_LIC_FILE=${CDS_LIC_FILE:-2008@LMW-2D.POLIMI.IT}
export DPA_TB_OUT=${DPA_TB_OUT:-}
SIMLIB=${XCM_SIMLIB:-/work/amotta/sim_libs/xcelium}
VIVADO_DIR=$(dirname "$(dirname "$(readlink -f "$(command -v vivado)")")")
BUILD=${DPA_TB_BUILD:-$OUTROOT/build}          # firmware, bootrom, file lists
CE_CORE=${CE_CORE:-vex}
case $CE_CORE in
  vex)  CE_DEF=CE_VEX;  CE_RTL=$ROOT/build/au55c/compute_engine/vexriscv/VexRiscvU55.v;   CE_RTL_OPT=-vex-rtl;  CE_SFX="";;
  vex2) CE_DEF=CE_VEX2; CE_RTL=$ROOT/build/au55c/compute_engine/vexiiriscv/VexiiRiscvU55.v; CE_RTL_OPT=-vex2-rtl; CE_SFX=_vex2;;
  *) echo "bad CE_CORE=$CE_CORE (vex|vex2)"; exit 2;;
esac
case $BENCH in lane) TOP=tb_dpa_lane;; wrapper) TOP=tb_dpa_wrapper;; dm) TOP=tb_dpa_dm;; *) echo "bad bench"; exit 2;; esac
# the cache geometry is part of the build: names get a suffix only for a non-default way count / hash (4 ways, hash on)
WH=""; [[ $WAYS -ne 4 || $HASH -ne 1 ]] && WH=_w${WAYS}h${HASH}
CFG=cfg_${BENCH}_L${LINE}_ec${EC}${WH}${CE_SFX}${CFGTAG:-}
CFGDIR=$OUTROOT/$CFG
RUNDIR=$OUTROOT/${BENCH}_${TEST}_s${SEED}_L${LINE}_ec${EC}${WH}${CE_SFX}${CFGTAG:-}${FM:+_f$FM}${RUNTAG:-}
mkdir -p "$BUILD" "$OUTROOT"
# one builder per config: parallel launches wait on the lock, then reuse the finished build (-n)
exec 9>"$OUTROOT/$CFG.lock"; flock 9

# ---- firmware (bootrom with mailbox, loopback payload): once per outroot. Own lock: configs with different locks share $BUILD
exec 8>"$BUILD/.fw.lock"; flock 8
if [[ ! -f $BUILD/bootrom/bootrom.sv ]]; then
  make -C "$ROOT/sw/dpa/bootrom/vex" BUILD_DIR="$BUILD/bootrom" all > "$BUILD/bootrom.log" 2>&1 || { echo "bootrom build failed ($BUILD/bootrom.log)"; exit 3; }
fi
if [[ ! -f $BUILD/fw/dpa_loopback.hex ]]; then
  make -C "$ROOT/sw/dpa/payloads/descriptors_test" BUILD_DIR="$BUILD/fw" all > "$BUILD/fw.log" 2>&1 || { echo "payload build failed ($BUILD/fw.log)"; exit 3; }
fi
HEX=$BUILD/fw/dpa_loopback.hex
# coherence payload (CE reads and transforms the packets) for the coh* tests
if [[ $TEST == coh* || $TEST == perf ]]; then
  FWD=fw_coh_L${LINE}${WH}${FM:+_f$FM}${CE_SFX}
  if [[ ! -f $BUILD/$FWD/dpa_coh.hex ]]; then
    make -C "$ROOT/sw/dpa/payloads/coherence_test" BUILD_DIR="$BUILD/$FWD" CORE="$CE_CORE" CACHE_L=$LINE CACHE_SIZE_LOG2=$(python3 -I -c "import re,sys;m=re.search(r'CACHE_SIZE\s*=\s*([0-9]+)\s*\*\s*([0-9]+)',open(sys.argv[1]).read());print((int(m.group(1))*int(m.group(2))).bit_length()-1)" "$ROOT/hw/reconic/compute/cache_subsystem/cache_ss_pkg.sv") CACHE_WAYS=$WAYS CACHE_HASH=$HASH ${FM:+FLUSH_MODE=$FM} all > "$BUILD/$FWD.log" 2>&1 || { echo "coherence payload build failed ($BUILD/$FWD.log)"; exit 3; }
  fi
  HEX=$BUILD/$FWD/dpa_coh.hex
fi
exec 8>&-

# ---- compile + elaborate (once per config)
if [[ $REUSE -eq 0 || ! -f $CFGDIR/.done ]]; then
  rm -rf "$CFGDIR"; mkdir -p "$CFGDIR/fl" "$CFGDIR/xcelium_lib/work"; cd "$CFGDIR" || exit 2
  # xmelab UPDATES the .pak of unisims_ver and xpm at every elaboration: with the shared library (/work/amotta/sim_libs/xcelium, world-writable) two parallel
  # elaborations (or other users') corrupt each other's view of it (*E,DLCSMD checksum mismatch / *F,INTERR). Elaborate against a private copy of those two
  # libraries (0.3 s, ~340 MB per config; XCM_SHARED_LIBS=1 uses the shared ones). The shared library is never written. The copy is retried if the source changes while copying.
  PRIVLIB=""
  if [[ ${XCM_SHARED_LIBS:-0} -ne 1 ]]; then
    PRIVLIB="UNDEFINE unisims_ver\nUNDEFINE xpm\nDEFINE unisims_ver $CFGDIR/simlib/unisims_ver\nDEFINE xpm $CFGDIR/simlib/xpm\n"
    sig() { find "$SIMLIB/unisims_ver" "$SIMLIB/xpm" -type f -printf '%p %T@ %s\n' | sort | md5sum; }
    for try in 1 2 3 4 5; do
      s0=$(sig); rm -rf "$CFGDIR/simlib"; mkdir -p "$CFGDIR/simlib"; cp -a "$SIMLIB/unisims_ver" "$SIMLIB/xpm" "$CFGDIR/simlib/"
      [[ $(sig) == "$s0" ]] && break; echo "simlib changed while copying (try $try)"; sleep 2
    done
  fi
  printf 'INCLUDE %s/cds.lib\n'"$PRIVLIB"'DEFINE work %s/xcelium_lib/work\n' "$SIMLIB" "$CFGDIR" > cds.lib
  echo 'DEFINE WORK work' > hdl.var
  python3 -I "$ROOT/hw/reconic/compute/gen_ce_filelist.py" -tool questasim -core "$CE_CORE" -bootrom "$BUILD/bootrom/bootrom.sv" "$CE_RTL_OPT" "$CE_RTL" -o fl > fl.log 2>&1 || { echo "gen_ce_filelist failed"; cat fl.log; exit 3; }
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
  # xmvlog -F does not resolve relative paths against the list file: make the lists absolute
  python3 - fl/dpa.f fl/dpa_inc.f <<'PYEOF'
import os, sys
for f in sys.argv[1:]:
  out = []
  for l in open(f).read().splitlines():
    p = '+incdir+' if l.startswith('+incdir+') else ''
    r = l[len(p):]
    out.append(p + (r if os.path.isabs(r) else os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(f)), r))))
  open(f, 'w').write('\n'.join(out) + '\n')
PYEOF
  COVC=(); [[ $COV -eq 1 ]] && COVC=(-coverage all)
  DPA=$ROOT/hw/reconic/compute/dpa
  SRCS=("$DPA/dpa_lane.sv")
  [[ $BENCH == wrapper ]] && SRCS+=("$DPA/dpa_wrapper.sv")
  if [[ $BENCH == dm ]]; then SRCS=("$ROOT/hw/reconic/compute/packet_writer/dm_control.sv" "$ROOT/hw/reconic/compute/packet_writer/dma_packet_writer.sv"); fi
  CLKIP=$ROOT/sim/build/ip/xlnx_clk_gen_cluster   # Vivado-generated MMCM wrapper of the CE clock generator (sim flow output, read only)
  xmvlog -64bit -nocopyright -work work -vtimescale 1ns/1ps "$CLKIP/xlnx_clk_gen_cluster_clk_wiz.v" "$CLKIP/xlnx_clk_gen_cluster.v" -logfile clkip.log > /dev/null 2>&1
  xmvlog -64bit -nocopyright -sv -work work -vtimescale 1ns/1ps -define "$CE_DEF" -define XCELIUM -define CACHE_WAYS_DEFAULT=$WAYS -define CACHE_INDEX_HASH_DEFAULT=$HASH "${COVC[@]}" -F fl/dpa_inc.f -F fl/dpa.f "${SRCS[@]}" \
       "$HERE/dpa_tb_lib.sv" ${DPA_TB_EXTRA:-} -incdir "$HERE" -incdir "$ROOT/hw/reconic/compute/cache_subsystem" "$HERE/$TOP.sv" "$VIVADO_DIR/data/verilog/src/glbl.v" -logfile compile.log > /dev/null 2>&1
  grep -E '\*(E|F),' compile.log | head -20
  if grep -qE '\*(E|F),' compile.log || [[ ! -s compile.log ]]; then echo "compile FAILED ($CFGDIR/compile.log)"; exit 4; fi
  DEFP=(); for g in "${GOPTS[@]}"; do DEFP+=(-defparam "$TOP.$g"); done
  [[ $BENCH == lane ]] && DEFP+=(-defparam "$TOP.EC=$EC")
  xmelab -64bit -nocopyright -relax -timescale 1ns/1ps -access +r "${COVC[@]}" -libname unisims_ver -libname xpm -libname secureip \
       work.$TOP work.glbl "${DEFP[@]}" -snapshot tb_snap -logfile elaborate.log > /dev/null 2>&1; ERC=$?
  grep -E '\*(E|F),' elaborate.log | head -20
  [[ $ERC -eq 0 && -f elaborate.log ]] && ! grep -qE '\*(E|F),' elaborate.log || { echo "elaboration FAILED ($CFGDIR/elaborate.log)"; exit 4; }
  touch .done
fi

exec 9>&-   # release the build lock
# ---- run
rm -rf "$RUNDIR"; mkdir -p "$RUNDIR"; cd "$RUNDIR" || exit 2
[[ $TEST == perf ]] && PLUS+=(+perf)
DO=""; [[ $WAVES -eq 1 ]] && DO+="database -open waves -shm -into waves.shm -default; probe -create $TOP -depth all -all -database waves; "
DO+="run; exit"
XMC=(); [[ $COV -eq 1 ]] && XMC=(-covtest "${BENCH}_${TEST}_s${SEED}" -covoverwrite)
echo "run: core=$CE_CORE bench=$BENCH test=$TEST seed=$SEED L=$LINE EC=$EC W=$WAYS H=$HASH out=$RUNDIR"
t0=$(date +%s)
xmsim -64bit -nocopyright -cdslib "$CFGDIR/cds.lib" -hdlvar "$CFGDIR/hdl.var" -svseed "$SEED" "${XMC[@]}" tb_snap -input "@$DO" \
     +test="$TEST" +seed="$SEED" +payload="$HEX" "${PLUS[@]}" -logfile simulate.log > /dev/null 2>&1
t1=$(date +%s)
# allowed DUT-side messages: kvs_dma's reset-with-outstanding check fires by design when a test pulls the reset mid-traffic
ALLOW='NOMATCH^'; [[ $TEST == reset ]] && ALLOW='reset with AXI transactions outstanding'
# T4P.6 enlarges PKT_FIFO_DEPTH to 1024 on purpose: dm_control's own MetaFifoDepthRange init assertion (META >= PKT) fires by construction
[[ $BENCH == dm ]] && ALLOW='MetaFifoDepthRange'
# xmsim prints a $error as '*E,ERRSEV (file,line)', the scope, then the message: join the three lines before filtering
UNEXP=$(grep -E -A2 '\*(E|F),' simulate.log | awk '/\*(E|F),/ {if (l) print l; l=$0; next} /^--$/ {next} {l=l" "$0} END {if (l) print l}' | grep -vE "$ALLOW" | wc -l)
VERDICT=$(grep -E '^(TEST PASSED|TEST FAILED)' simulate.log | tail -1)
grep -E 'T4|T5|T7|D2[0-9]|stats:|arb:|coverage:|NOTE|NEG|payload|COH|PERF|ARB|CROOM|STALEGO' simulate.log | head -40
[[ $UNEXP -gt 0 ]] && { echo "$UNEXP unexpected Xcelium error/fatal lines:"; grep -E -A1 '\*(E|F),' simulate.log | head -12; }
grep -E 'TBERR' simulate.log | head -8
echo "[$BENCH/$TEST seed $SEED L=$LINE EC=$EC] ${VERDICT:-NO VERDICT (crashed/killed)}  ($((t1-t0)) s wall)  [$RUNDIR/simulate.log]"
[[ "$VERDICT" == TEST\ PASSED* && $UNEXP -eq 0 ]]
