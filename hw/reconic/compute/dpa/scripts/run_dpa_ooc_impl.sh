#!/usr/bin/env bash
# run_dpa_ooc_impl.sh: out-of-context synthesis + place & route of dpa_wrapper (all dpa_pkg::N_LANES lanes, CE + cache +
# packet writer/reader) on the U55C part (xcu55c-fsvh2892-2L-e, Vivado 2024.2), to read timing on an implemented design.
#
# usage: run_dpa_ooc_impl.sh [options]
#   -o dir     run directory (default ${DPA_IMPL_OUT:-/tmp/dpa_ooc_impl}/<date_time>); must be outside the repo or ignored by git
#   -W ways    lane cache associativity (CACHE_WAYS_DEFAULT define), default 4 (= cache_ss_pkg default)
#   -H 0|1     lane cache index hash (CACHE_INDEX_HASH_DEFAULT define), default 1
#   -L bytes   cache line (scratch copy of cache_ss_pkg with CACHE_BLOCK_SIZE = bytes), default: the package value
#   -f MHz     CE core/cluster clock (xlnx_clk_gen_cluster outputs), default 250
#   -r region  pblock for the whole design: SLR0 (default; HBM side), SLR1, SLR2, or none
#   -p dir     place_design directive (default Default); -R dir: route_design directive (default Default)
#   -j n       Vivado threads (default 8)
#   -s         synthesis only (no place & route)
#   -b         run in the background (nohup); otherwise in the foreground
# Output (run dir): vivado.log, synth.dcp, route.dcp, rpt/ (timing_synth/place/route, paths_route, top_paths.txt,
#   util_route, util_hier_route, clkint_route, design_analysis_route, congestion_route, methodology_route, route_status).
#   The last log lines are "SYNTH_STATUS: ... WNS=" and "IMPL_STATUS: ... WNS= TNS~= failing_endpoints= WHS=".
# Heavy: about 1-2 h and ~20-30 GB RAM for one lane (shared machine: check with the others before launching).
# Notes:
#   - OOC: the dpa_wrapper ports are not placed (no I/O buffers, no input/output delays): port paths are not timed;
#     every internal register-to-register path, including the CE MMCM clocks, is. HD.CLK_SRC puts the two clock ports on
#     a BUFGCE in the middle of the chosen SLR.
#   - Sources are the working tree (uncommitted edits included); the VexRiscv RTL is build/au55c/compute_engine/vexriscv/VexRiscvU55.v.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../../../../.." && pwd)"
OUT=""; WAYS=4; HASH=1; LINE=""; MHZ=250; REGION=SLR0; PLACE=Default; ROUTE=Default; JOBS=8; STOP=impl; BG=0
while getopts "o:W:H:L:f:r:p:R:j:sbh" o; do case $o in
  o) OUT=$OPTARG;; W) WAYS=$OPTARG;; H) HASH=$OPTARG;; L) LINE=$OPTARG;; f) MHZ=$OPTARG;; r) REGION=$OPTARG;;
  p) PLACE=$OPTARG;; R) ROUTE=$OPTARG;; j) JOBS=$OPTARG;; s) STOP=synth;; b) BG=1;; *) sed -n 2,27p "$0"; exit 2;; esac; done
case $WAYS in 1|2|4|8) ;; *) echo "-W must be 1, 2, 4 or 8"; exit 2;; esac
case $REGION in SLR0|SLR1|SLR2|none) ;; *) echo "-r must be SLR0, SLR1, SLR2 or none"; exit 2;; esac
VIVADO=${VIVADO:-$(command -v vivado || echo /work/tools/Xilinx/Vivado/2024.2/bin/vivado)}
[[ -x $VIVADO ]] || { echo "vivado not found (set VIVADO=)"; exit 2; }
VEX_RTL=$ROOT/build/au55c/compute_engine/vexriscv/VexRiscvU55.v
[[ -f $VEX_RTL ]] || { echo "VexRiscv RTL not found: $VEX_RTL"; exit 2; }
[[ -n $OUT ]] || OUT=${DPA_IMPL_OUT:-/tmp/dpa_ooc_impl}/$(date +%Y%m%d_%H%M)_w${WAYS}h${HASH}${LINE:+_L$LINE}
case "$(cd "$(dirname "$OUT")" 2>/dev/null && pwd)/" in "$ROOT"/*) echo "WARNING: run dir inside the repo ($OUT)";; esac
mkdir -p "$OUT" && OUT=$(cd "$OUT" && pwd) || exit 2
echo "run dir: $OUT"

# ---- bootrom (the CE boot ROM image is compiled into the lane) and the CE + lane file list for Vivado
make -C "$ROOT/sw/dpa/bootrom/vex" BUILD_DIR="$OUT/bootrom" all > "$OUT/bootrom.log" 2>&1 || { echo "bootrom build failed ($OUT/bootrom.log)"; exit 3; }
python3 -I "$ROOT/hw/reconic/compute/gen_ce_filelist.py" -tool vivado -core vex -bootrom "$OUT/bootrom/bootrom.sv" \
  -vex-rtl "$VEX_RTL" -o "$OUT/fl" > "$OUT/fl.log" 2>&1 || { echo "gen_ce_filelist failed ($OUT/fl.log)"; exit 3; }
if [[ -n $LINE ]]; then   # line size: scratch copy of the cache package (the repo file is not touched)
  mkdir -p "$OUT/pk"
  sed -E "s/(CACHE_BLOCK_SIZE *= *)[0-9]+/\1$LINE/" "$ROOT/hw/reconic/compute/cache_subsystem/cache_ss_pkg.sv" > "$OUT/pk/cache_ss_pkg.sv"
  sed -i "s#^.*/cache_subsystem/cache_ss_pkg.sv\$#$OUT/pk/cache_ss_pkg.sv#" "$OUT/fl/dpa.f"
  grep -q "$OUT/pk/cache_ss_pkg.sv" "$OUT/fl/dpa.f" || { echo "cache_ss_pkg.sv not in $OUT/fl/dpa.f"; exit 3; }
fi
{ echo "date=$(date -Is)"; echo "git=$(git -C "$ROOT" rev-parse --short HEAD) dirty_files=$(git -C "$ROOT" status --porcelain | wc -l)"
  echo "ways=$WAYS hash=$HASH line=${LINE:-pkg} ce_mhz=$MHZ region=$REGION place=$PLACE route=$ROUTE stop=$STOP"; } > "$OUT/run.cfg"

ARGS=(root="$ROOT" out="$OUT" fl="$OUT/fl" ways="$WAYS" hash="$HASH" ce_mhz="$MHZ" region="$REGION" stop="$STOP"
      place="$PLACE" route="$ROUTE" jobs="$JOBS")
CMD=("$VIVADO" -mode batch -nojournal -log "$OUT/vivado.log" -source "$HERE/dpa_ooc_impl.tcl" -tclargs "${ARGS[@]}")
cd "$OUT" || exit 2
if [[ $BG -eq 1 ]]; then
  nohup "${CMD[@]}" > "$OUT/vivado.out" 2>&1 &
  echo "started in background, pid $! (stop with: kill $!)"; echo "progress: grep -E '^STEP|_STATUS' $OUT/vivado.log"
else
  "${CMD[@]}" > "$OUT/vivado.out" 2>&1; rc=$?
  grep -hE "SYNTH_STATUS|IMPL_STATUS" "$OUT/vivado.log"; echo "reports: $OUT/rpt"; exit $rc
fi
