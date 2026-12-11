#!/usr/bin/env bash
# run_tb_cache_subsystem.sh: build + run tb_cache_subsystem (unit bench of cache_axi_wrapper, Xcelium 23.03).
# Usage: run_tb_cache_subsystem.sh [-t test|all] [-s seed] [-L 64|128|256] [-W 1|2|4|8] [-o outroot] [-w] [-c] [-n] [-D define]... [-p +plusarg]...
#   -t test   t1..t11 n1..n19 h1 h2 as1..as12 o1..o17 (o6c o7a..o7d) or all (default all)       -s seed   (+seed and -svseed), default 1
#   -L bytes  cache line size (wrapper CACHE_BLOCK_SIZE, xmelab -defparam), default 64
#   -W ways   associativity (wrapper CACHE_WAYS, xmelab -defparam tb_cache_subsystem.WAYS), default 4
#   -o dir    output root (default $CACHE_TB_OUT or /tmp/cache_tb); library in <outroot>/build, run in <outroot>/runs/<test>_s<seed>_L<L>
#   -w        SHM waves   -c  coverage (-coverage all)   -n  reuse the build of this outroot
#   -H 0|1    set index hash (cache_ss_pkg CACHE_INDEX_HASH, compile define CACHE_INDEX_HASH_DEFAULT; default 1)
#   -O 0|1    OOO_EN of the lane cache v3 (compile define CACHE_OOO_EN_DEFAULT; needs an RTL with CACHE_OOO_EN in cache_ss_pkg). Default: the package default.
#             With a v2 RTL (no CACHE_OOO_EN) the bench builds with OOO_EN = 0 and the OOO-only tests are reported SKIPPED (never passed).
#   -M n      N_MSHR (CACHE_N_MSHR): define CACHE_N_MSHR_DEFAULT if the package has the ifdef, else a patched copy of the package (in <outroot>)
#   -B        bind cache_order_checker to the scheduler probes (OOO_EN=1 only; tb_cache_order_bind.svh)
#   -I 2|4    AXI id width of the wrapper ports (xmelab -defparam tb_cache_subsystem.IDW), default 4; 2 = the CE_VEX case (I1)
#   -D name   extra compile define (-D NO_PROBES: no hierarchical probes; -D CACHE_ORDER_CHK_BIND: bind cache_order_checker, PENDING the v3 RTL signals)
#   NOTE: -O / -M / -D change the compiled RTL: use a separate -o per combination.
#   -p arg    extra xmsim plusarg (+tmo=<cycles> +nops=<n> +rounds=<n> +gtmo=<cycles>)
# CACHE_TB_SUBST="name.sv=/path/alt.sv name2.sv=- ..." compiles alternative RTL files (mutants, golden copies) in place of the repo ones; "=-" drops a file (use a separate -o).
# Exit status 0 only if "TEST PASSED" and no tool-level *E/*F lines.
set -u
export PYTHONDONTWRITEBYTECODE=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST=all; SEED=1; LINE=64; WAYS=4; IDW=4; OOO=""; MSHR=""; BIND=0; OUTROOT=${CACHE_TB_OUT:-/tmp/cache_tb}; WAVES=0; COV=0; REUSE=0; DEFS=(); PLUS=()
while getopts "t:s:L:W:o:wcnD:p:H:O:M:I:B" o; do case $o in
  t) TEST=$OPTARG;; s) SEED=$OPTARG;; L) LINE=$OPTARG;; W) WAYS=$OPTARG;; O) OOO=$OPTARG;; M) MSHR=$OPTARG;; I) IDW=$OPTARG;; B) BIND=1;; o) OUTROOT=$OPTARG;; w) WAVES=1;; c) COV=1;; n) REUSE=1;; H) DEFS+=("-define" "CACHE_INDEX_HASH_DEFAULT=$OPTARG");; D) DEFS+=("-define" "$OPTARG");; p) PLUS+=("$OPTARG");;
  *) sed -n 2,12p "$0"; exit 2;; esac; done
export CDS_XCELIUM=${CDS_XCELIUM:-/work/eda/cadence/2023-24/RHELx86/XCELIUM_23.03.007}
export PATH="$CDS_XCELIUM/tools/bin:$PATH"
export CDS_LIC_FILE=${CDS_LIC_FILE:-2008@LMW-2D.POLIMI.IT}
SIMLIB=${XCM_SIMLIB:-/work/amotta/sim_libs/xcelium}
VIVADO_DIR=$(dirname "$(dirname "$(readlink -f "$(command -v vivado)")")")
IDT=""; [[ $IDW -ne 4 ]] && IDT="_I$IDW"; TAG=L${LINE}_W${WAYS}${IDT}
BUILD=$OUTROOT/build; SNAP=tb_$TAG; RUNDIR=$OUTROOT/runs/${TEST}_s${SEED}_${TAG}${RUNTAG:-}
# the package of the build (a CACHE_TB_SUBST replacement of cache_ss_pkg.sv counts): v3 options and TB_HAS_OOO depend on its content
PKGSRC=$HERE/../cache_ss_pkg.sv
for kv in ${CACHE_TB_SUBST:-}; do [[ ${kv%%=*} == cache_ss_pkg.sv ]] && PKGSRC=${kv#*=}; done
HAS_OOO=0; EFF_OOO=0
if grep -q 'CACHE_OOO_EN' "$PKGSRC"; then
  HAS_OOO=1; EFF_OOO=$(sed -nE 's/^`define +CACHE_OOO_EN_DEFAULT +([01]).*/\1/p' "$PKGSRC" | head -1); EFF_OOO=${EFF_OOO:-1}
  [[ -n $OOO ]] && EFF_OOO=$OOO
  # the OOO probe paths (gen_ooo.*) exist only when OOO_EN is effectively 1: with 0 the bench is built as for v2 (TB OOO_EN = 0, OOO-only tests SKIPPED)
  [[ $EFF_OOO -eq 1 ]] && DEFS+=("-define" "TB_HAS_OOO")
fi
[[ $BIND -eq 1 ]] && { [[ $EFF_OOO -eq 1 ]] || { echo "-B needs OOO_EN=1"; exit 2; }; DEFS+=("-define" "CACHE_ORDER_CHK_BIND"); }
if [[ -n $OOO ]]; then
  [[ $HAS_OOO -eq 1 ]] || { echo "-O $OOO: the RTL package $PKGSRC has no CACHE_OOO_EN (v2 RTL): nothing to select"; exit 2; }
  DEFS+=("-define" "CACHE_OOO_EN_DEFAULT=$OOO")
fi
if [[ -n $MSHR ]]; then
  if grep -q 'CACHE_N_MSHR_DEFAULT' "$PKGSRC"; then DEFS+=("-define" "CACHE_N_MSHR_DEFAULT=$MSHR")
  else
    mkdir -p "$OUTROOT/pkg_M$MSHR"; sed -E "s/(CACHE_N_MSHR[[:space:]]*=[[:space:]]*)[0-9]+/\\1$MSHR/" "$PKGSRC" > "$OUTROOT/pkg_M$MSHR/cache_ss_pkg.sv"
    grep -qE "CACHE_N_MSHR *= *$MSHR" "$OUTROOT/pkg_M$MSHR/cache_ss_pkg.sv" || { echo "-M: cannot patch CACHE_N_MSHR in $PKGSRC"; exit 2; }
    CACHE_TB_SUBST="${CACHE_TB_SUBST:-} cache_ss_pkg.sv=$OUTROOT/pkg_M$MSHR/cache_ss_pkg.sv"
  fi
fi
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
      nm=${kv%%=*}; alt=${kv#*=}
      if [[ $alt == - ]]; then sed -i "\#/$nm\$#d" fl/rtl.f; continue; fi      # name.sv=- : file of the new RTL that the golden RTL does not have: dropped from the list
      sed -i "s#[^ ]*/$nm\$#$alt#" fl/rtl.f
      [[ $nm == cache_axi_wrapper.sv ]] && WRAP_ALT=$alt
    done
    rm -f .compiled .done_*
    xmvlog -64bit -nocopyright -sv -work work -vtimescale 1ns/1ps -define SIM -define XCELIUM "${DEFS[@]}" -define CACHE_ORDER_CHK_TB_PKG -incdir "$HERE/.." -F fl/inc.f -F fl/rtl.f \
       "${WRAP_ALT:-$HERE/../cache_axi_wrapper.sv}" "$HERE/tb_cache_pkg.sv" "$HERE/cache_order_checker.sv" "$HERE/tb_cache_hbm_model.sv" -incdir "$HERE" "$HERE/tb_cache_subsystem.sv" "$VIVADO_DIR/data/verilog/src/glbl.v" -logfile compile.log > /dev/null 2>&1
    grep -E '\*(E|F),' compile.log | head -20
    if grep -qE '\*(E|F),' compile.log || [[ ! -s compile.log ]]; then echo "compile FAILED ($BUILD/compile.log)"; exit 4; fi
    touch .compiled
  fi
  COVC=(-coverage functional); [[ $COV -eq 1 ]] && COVC=(-coverage all)
  # xmelab UPDATES the .pak of unisims_ver / xpm at every elaboration: on the shared (world-writable) library, parallel elaborations corrupt each other
  # (*E,DLCSMD / *F,INTERR). Elaborate and simulate against a private per-snapshot copy of those two libraries (0.3 s, ~340 MB); XCM_SHARED_LIBS=1 uses the shared ones.
  CDSL=$BUILD/cds.lib
  if [[ ${XCM_SHARED_LIBS:-0} -ne 1 ]]; then
    CDSL=$BUILD/cds_${TAG}.lib
    sig() { find "$SIMLIB/unisims_ver" "$SIMLIB/xpm" -type f -printf '%p %T@ %s\n' | sort | md5sum; }
    for try in 1 2 3 4 5; do
      s0=$(sig); rm -rf "$BUILD/simlib_${TAG}"; mkdir -p "$BUILD/simlib_${TAG}"; cp -a "$SIMLIB/unisims_ver" "$SIMLIB/xpm" "$BUILD/simlib_${TAG}/"
      [[ $(sig) == "$s0" ]] && break; echo "simlib changed while copying (try $try)"; sleep 2
    done
    printf 'INCLUDE %s/cds.lib\nUNDEFINE unisims_ver\nUNDEFINE xpm\nDEFINE unisims_ver %s/simlib_%s/unisims_ver\nDEFINE xpm %s/simlib_%s/xpm\nDEFINE work %s/xcelium_lib/work\n' \
           "$SIMLIB" "$BUILD" "$TAG" "$BUILD" "$TAG" "$BUILD" > "$CDSL"
  fi
  xmelab -64bit -cdslib "$CDSL" -hdlvar "$BUILD/hdl.var" -nocopyright -relax -timescale 1ns/1ps -access +r "${COVC[@]}" -libname unisims_ver -libname xpm -libname secureip \
       work.tb_cache_subsystem work.glbl -defparam "tb_cache_subsystem.L=$LINE" -defparam "tb_cache_subsystem.WAYS=$WAYS" -defparam "tb_cache_subsystem.IDW=$IDW" -snapshot "$SNAP" -logfile elaborate_${TAG}.log > /dev/null 2>&1; ERC=$?
  grep -E '\*(E|F),' elaborate_${TAG}.log | head -20
  [[ $ERC -eq 0 ]] && ! grep -qE '\*(E|F),' elaborate_${TAG}.log || { echo "elaboration FAILED ($BUILD/elaborate_${TAG}.log)"; exit 4; }
  touch .done_$SNAP
fi
exec 9>&-
rm -rf "$RUNDIR"; mkdir -p "$RUNDIR"; cd "$RUNDIR" || exit 2
DO=""; [[ $WAVES -eq 1 ]] && DO+="database -open waves -shm -into waves.shm -default; probe -create tb_cache_subsystem -depth all -all -database waves; "
DO+="run; exit"
XMC=(); [[ $COV -eq 1 ]] && XMC=(-covtest "${TEST}_s${SEED}_L${LINE}_W${WAYS}" -covoverwrite)
echo "run: test=$TEST seed=$SEED L=$LINE W=$WAYS IDW=$IDW out=$RUNDIR"
t0=$(date +%s)
SIMCDS=$BUILD/cds_${TAG}.lib; [[ -f $SIMCDS ]] || SIMCDS=$BUILD/cds.lib
xmsim -64bit -nocopyright -cdslib "$SIMCDS" -hdlvar "$BUILD/hdl.var" -svseed "$SEED" "${XMC[@]}" "$SNAP" -input "@$DO" \
     +test="$TEST" +seed="$SEED" "${PLUS[@]}" -logfile simulate.log > /dev/null 2>&1
t1=$(date +%s)
ALLOW='NOMATCH^'; [[ $TEST == n18 ]] && ALLOW='a_no_rresp_err|a_no_bresp_err'   # the cache flags HBM error responses in simulation (they are ignored otherwise)
UNEXP=$(grep -E -A2 '\*(E|F),' simulate.log | awk '/\*(E|F),/ {if (l) print l; l=$0; next} /^--$/ {next} {l=l" "$0} END {if (l) print l}' | wc -l)
VERDICT=$(grep -E '^(TEST PASSED|TEST FAILED|TEST SKIPPED)' simulate.log | tail -1)
grep -E '^TESTRES|^SUMMARY|^COVERAGE|^FENCECOV' simulate.log | head -80
[[ $UNEXP -gt 0 ]] && { echo "$UNEXP tool-level error/fatal lines:"; grep -E -A2 '\*(E|F),' simulate.log | head -12; }
grep -E '^TBERR' simulate.log | head -8
echo "[cache_tb $TEST seed $SEED L=$LINE W=$WAYS IDW=$IDW] ${VERDICT:-NO VERDICT (crashed/killed)}  ($((t1-t0)) s wall)  [$RUNDIR/simulate.log]"
[[ ( "$VERDICT" == TEST\ PASSED* || "$VERDICT" == TEST\ SKIPPED* ) && $UNEXP -eq 0 ]]
