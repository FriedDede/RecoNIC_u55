#!/usr/bin/env bash
# run_v3_sweep.sh: configuration sweep of tb_cache_subsystem (uarch_cache_v3.md section 17): W {1,2,4,8} x L {64,128,256} (F12), the ID_W=2 variant (I1),
# N_MSHR points {2, 4, 16, 32, 64} (O14..O16), OOO_EN 0 / 1 where the RTL has the option, several seeds. At most 4 jobs at a time (shared machine).
# Usage: run_v3_sweep.sh [-o outroot] [-S "seeds"] [-j jobs] [-t test] [-q quick] [-O "0 1"]
#   -q   quick matrix (W=4 L=64/128/256, W=1/2/8 L=64, IDW=2, N_MSHR 2/32/64), seed 1 only
#   -O   OOO_EN values to run ("0 1", "1", default: the package default only; -O needs an RTL with CACHE_OOO_EN)
# SWEEP_EXTRA="-B -p +x": extra arguments appended to every run (e.g. -B to bind the order checker)
# Each job: own outroot <outroot>/<config>; the summary lines (TESTRES FAIL / SUMMARY / verdict) are collected in <outroot>/sweep.log.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT=${CACHE_TB_OUT:-/tmp/cache_tb}/sweep; SEEDS="1 2 3"; JOBS=4; TEST=all; QUICK=0; OOOS=""
while getopts "o:S:j:t:qO:" o; do case $o in o) OUT=$OPTARG;; S) SEEDS=$OPTARG;; j) JOBS=$OPTARG;; t) TEST=$OPTARG;; q) QUICK=1; SEEDS="1";; O) OOOS=$OPTARG;; *) sed -n 2,10p "$0"; exit 2;; esac; done
[[ $JOBS -gt 4 ]] && JOBS=4
mkdir -p "$OUT"; : > "$OUT/jobs.txt"
cfgs=()
if [[ $QUICK -eq 1 ]]; then
  for L in 64 128 256; do cfgs+=("W4_L$L:-W 4 -L $L"); done
  for W in 1 2 8; do cfgs+=("W${W}_L64:-W $W -L 64"); done
  cfgs+=("IDW2:-W 4 -L 64 -I 2"); for M in 2 32 64; do cfgs+=("M$M:-W 4 -L 64 -M $M"); done
else
  for W in 1 2 4 8; do for L in 64 128 256; do cfgs+=("W${W}_L$L:-W $W -L $L"); done; done
  for L in 64 128 256; do cfgs+=("IDW2_L$L:-W 4 -L $L -I 2"); done
  for M in 2 4 16 32 64; do for L in 64 256; do cfgs+=("M${M}_L$L:-W 4 -L $L -M $M"); done; done
fi
for oo in ${OOOS:-""}; do
  for c in "${cfgs[@]}"; do
    name=${c%%:*}; args=${c#*:}; ot=""; [[ -n $oo ]] && { ot="_O$oo"; args+=" -O $oo"; }
    for sd in $SEEDS; do echo "$name$ot|s$sd|$args -s $sd -t $TEST|$OUT/$name$ot" >> "$OUT/jobs.txt"; done
  done
done
# jobs of one config share a build dir: its seeds run one after the other; different configs run in parallel (at most JOBS)
cut -d'|' -f4 "$OUT/jobs.txt" | sort -u | xargs -P "$JOBS" -I{} bash -c '
  root="{}"; awk -F"|" -v r="$root" "\$4 == r" "'"$OUT"'/jobs.txt" | while IFS="|" read -r name sd args r; do
    res=$(bash "'"$HERE"'/run_tb_cache_subsystem.sh" $args '"$SWEEP_EXTRA"' -o "$r" 2>&1); rc=$?
    echo "== $name $sd rc=$rc"; echo "$res" | grep -E "TESTRES .*FAIL|^SUMMARY|^\[cache_tb|^TBERR|FENCECOV.*NOT" | head -12
  done' > "$OUT/sweep.log" 2>&1
echo "sweep done: $OUT/sweep.log"; grep -c 'TEST PASSED' "$OUT/sweep.log" | sed 's/^/jobs passed: /'; grep -E 'TEST FAILED|NO VERDICT|rc=[1-9]' "$OUT/sweep.log" | head
