#!/usr/bin/env bash
# run_tb_cache_subsystem.sh: build + run tb_cache_subsystem (unit bench of cache_axi_wrapper, Xcelium 23.03).
# Usage: run_tb_cache_subsystem.sh [-t test|all] [-s seed] [-L 64|128|256] [-W 1|2|4|8] [-o outroot] [-w] [-c] [-n] [-D define]... [-p +plusarg]...
#   -t test   t1..t11 n1..n18 or all (default all)       -s seed   (+seed and -svseed), default 1
#   -L bytes  cache line size (wrapper CACHE_BLOCK_SIZE, xmelab -defparam), default 64
#   -W ways   associativity (wrapper CACHE_WAYS, xmelab -defparam tb_cache_subsystem.WAYS), default 4
#   -o dir    output root (default $CACHE_TB_OUT or /tmp/cache_tb); library in <outroot>/build, run in <outroot>/runs/<test>_s<seed>_L<L>
#   -w        SHM waves   -c  coverage (-coverage all)   -n  reuse the build of this outroot
#   -H 0|1    set index hash (cache_ss_pkg CACHE_INDEX_HASH, compile define CACHE_INDEX_HASH_DEFAULT; default 1)
#   -D name   extra compile define (-D NO_PROBES: no hierarchical probes of the cache internals)
#   -p arg    extra xmsim plusarg (+tmo=<cycles> +nops=<n> +rounds=<n> +gtmo=<cycles>)
# CACHE_TB_SUBST="name.sv=/path/alt.sv ..." compiles alternative RTL files (mutants) in place of the repo ones (use a separate -o).
# Exit status 0 only if "TEST PASSED" and no tool-level *E/*F lines.
set -u
export PYTHONDONTWRITEBYTECODE=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST=all; SEED=1; LINE=64; WAYS=4; OUTROOT=${CACHE_TB_OUT:-/tmp/cache_tb}; WAVES=0; COV=0; REUSE=0; DEFS=(); PLUS=()
while getopts "t:s:L:W:o:wcnD:p:H:" o; do case $o in
  t) TEST=$OPTARG;; s) SEED=$OPTARG;; L) LINE=$OPTARG;; W) WAYS=$OPTARG;; o) OUTROOT=$OPTARG;; w) WAVES=1;; c) COV=1;; n) REUSE=1;; H) DEFS+=("-define" "CACHE_INDEX_HASH_DEFAULT=$OPTARG");; D) DEFS+=("-define" "$OPTARG");; p) PLUS+=("$OPTARG");;
  *) sed -n 2,12p "$0"; exit 2;; esac; done
export CDS_XCELIUM=${CDS_XCELIUM:-/work/eda/cadence/2023-24/RHELx86/XCELIUM_23.03.007}
export PATH="$CDS_XCELIUM/tools/bin:$PATH"
export CDS_LIC_FILE=${CDS_LIC_FILE:-2008@LMW-2D.POLIMI.IT}
SIMLIB=${XCM_SIMLIB:-/work/amotta/sim_libs/xcelium}
VIVADO_DIR=$(dirname "$(dirname "$(readlink -f "$(command -v vivado)")")")
BUILD=$OUTROOT/build; SNAP=tb_L${LINE}_W$WAYS; RUNDIR=$OUTROOT/runs/${TEST}_s${SEED}_L${LINE}_W${WAYS}${RUNTAG:-}
mkdir -p "$BUILD" "$OUTROOT/runs"
exec 9>"$OUTROOT/build.lock"; flock 9
if [[ $REUSE -eq 0 || ! -f $BUILD/.done_$SNAP ]]; then
  cd "$BUILD" || exit 2
  mkdir -p xcelium_lib/work
  printf 'INCLUDE %s/cds.lib\nDEFINE work %s/xcelium_lib/work\n' "$SIMLIB" "$BUILD" > cds.lib
  echo 'DEFINE WORK work' > hdl.var
  python3 -I "$HERE/gen_cache_tb_filelist.py" fl > fl.log 2>&1 || { echo "file list failed"; cat fl.log; exit 3; }
  if [[ $REUSE -eq 0 || ! -f $BUILD/.compiled ]]; then
    # mutation / what-if: CACHE_TB_SUBST="name.sv=/path/alt.sv ..." replaces files of the RTL list (by base name)
    for kv in ${CACHE_TB_SUBST:-}; do
      nm=${kv%%=*}; alt=${kv#*=}; sed -i "s#[^ ]*/$nm\$#$alt#" fl/rtl.f
      [[ $nm == cache_axi_wrapper.sv ]] && WRAP_ALT=$alt
    done
    rm -f .compiled .done_*
    xmvlog -64bit -nocopyright -sv -work work -vtimescale 1ns/1ps -define SIM -define XCELIUM "${DEFS[@]}" -F fl/inc.f -F fl/rtl.f \
       "${WRAP_ALT:-$HERE/../cache_axi_wrapper.sv}" "$HERE/tb_cache_pkg.sv" "$HERE/tb_cache_hbm_model.sv" -incdir "$HERE" "$HERE/tb_cache_subsystem.sv" "$VIVADO_DIR/data/verilog/src/glbl.v" -logfile compile.log > /dev/null 2>&1
    grep -E '\*(E|F),' compile.log | head -20
    if grep -qE '\*(E|F),' compile.log || [[ ! -s compile.log ]]; then echo "compile FAILED ($BUILD/compile.log)"; exit 4; fi
    touch .compiled
  fi
  COVC=(-coverage functional); [[ $COV -eq 1 ]] && COVC=(-coverage all)
  # xmelab UPDATES the .pak of unisims_ver / xpm at every elaboration: on the shared (world-writable) library, parallel elaborations corrupt each other
  # (*E,DLCSMD / *F,INTERR). Elaborate and simulate against a private per-snapshot copy of those two libraries (0.3 s, ~340 MB); XCM_SHARED_LIBS=1 uses the shared ones.
  CDSL=$BUILD/cds.lib
  if [[ ${XCM_SHARED_LIBS:-0} -ne 1 ]]; then
    CDSL=$BUILD/cds_L${LINE}_W$WAYS.lib
    sig() { find "$SIMLIB/unisims_ver" "$SIMLIB/xpm" -type f -printf '%p %T@ %s\n' | sort | md5sum; }
    for try in 1 2 3 4 5; do
      s0=$(sig); rm -rf "$BUILD/simlib_L${LINE}_W$WAYS"; mkdir -p "$BUILD/simlib_L${LINE}_W$WAYS"; cp -a "$SIMLIB/unisims_ver" "$SIMLIB/xpm" "$BUILD/simlib_L${LINE}_W$WAYS/"
      [[ $(sig) == "$s0" ]] && break; echo "simlib changed while copying (try $try)"; sleep 2
    done
    printf 'INCLUDE %s/cds.lib\nUNDEFINE unisims_ver\nUNDEFINE xpm\nDEFINE unisims_ver %s/simlib_L%s_W%s/unisims_ver\nDEFINE xpm %s/simlib_L%s_W%s/xpm\nDEFINE work %s/xcelium_lib/work\n' \
           "$SIMLIB" "$BUILD" "$LINE" "$WAYS" "$BUILD" "$LINE" "$WAYS" "$BUILD" > "$CDSL"
  fi
  xmelab -64bit -cdslib "$CDSL" -hdlvar "$BUILD/hdl.var" -nocopyright -relax -timescale 1ns/1ps -access +r "${COVC[@]}" -libname unisims_ver -libname xpm -libname secureip \
       work.tb_cache_subsystem work.glbl -defparam "tb_cache_subsystem.L=$LINE" -defparam "tb_cache_subsystem.WAYS=$WAYS" -snapshot "$SNAP" -logfile elaborate_L${LINE}_W$WAYS.log > /dev/null 2>&1; ERC=$?
  grep -E '\*(E|F),' elaborate_L${LINE}_W$WAYS.log | head -20
  [[ $ERC -eq 0 ]] && ! grep -qE '\*(E|F),' elaborate_L${LINE}_W$WAYS.log || { echo "elaboration FAILED ($BUILD/elaborate_L${LINE}_W$WAYS.log)"; exit 4; }
  touch .done_$SNAP
fi
exec 9>&-
rm -rf "$RUNDIR"; mkdir -p "$RUNDIR"; cd "$RUNDIR" || exit 2
DO=""; [[ $WAVES -eq 1 ]] && DO+="database -open waves -shm -into waves.shm -default; probe -create tb_cache_subsystem -depth all -all -database waves; "
DO+="run; exit"
XMC=(); [[ $COV -eq 1 ]] && XMC=(-covtest "${TEST}_s${SEED}_L${LINE}_W${WAYS}" -covoverwrite)
echo "run: test=$TEST seed=$SEED L=$LINE W=$WAYS out=$RUNDIR"
t0=$(date +%s)
SIMCDS=$BUILD/cds_L${LINE}_W$WAYS.lib; [[ -f $SIMCDS ]] || SIMCDS=$BUILD/cds.lib
xmsim -64bit -nocopyright -cdslib "$SIMCDS" -hdlvar "$BUILD/hdl.var" -svseed "$SEED" "${XMC[@]}" "$SNAP" -input "@$DO" \
     +test="$TEST" +seed="$SEED" "${PLUS[@]}" -logfile simulate.log > /dev/null 2>&1
t1=$(date +%s)
ALLOW='NOMATCH^'; [[ $TEST == n18 ]] && ALLOW='a_no_rresp_err|a_no_bresp_err'   # the cache flags HBM error responses in simulation (they are ignored otherwise)
UNEXP=$(grep -E -A2 '\*(E|F),' simulate.log | awk '/\*(E|F),/ {if (l) print l; l=$0; next} /^--$/ {next} {l=l" "$0} END {if (l) print l}' | wc -l)
VERDICT=$(grep -E '^(TEST PASSED|TEST FAILED)' simulate.log | tail -1)
grep -E '^TESTRES|^SUMMARY|^COVERAGE' simulate.log | head -50
[[ $UNEXP -gt 0 ]] && { echo "$UNEXP tool-level error/fatal lines:"; grep -E -A2 '\*(E|F),' simulate.log | head -12; }
grep -E '^TBERR' simulate.log | head -8
echo "[cache_tb $TEST seed $SEED L=$LINE W=$WAYS] ${VERDICT:-NO VERDICT (crashed/killed)}  ($((t1-t0)) s wall)  [$RUNDIR/simulate.log]"
[[ "$VERDICT" == TEST\ PASSED* && $UNEXP -eq 0 ]]
