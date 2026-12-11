#!/usr/bin/env bash
# run_mutation_regression.sh: mutation run of uarch_cache_v3.md section 17 (one mutation per build, random regression, each must FAIL). (patterns match the repo RTL of phase B; re-check after RTL edits)
# The mutations are sed edits of scratch copies of the RTL files (never the repo). A mutation whose pattern does not match is reported "NOT APPLIED", not "detected".
# Expected detector per mutation (spec 17):
#   M1 coverage rule removed (a covered waiter also sets wait = 1)  -> a_flag_owner SVA / watchdog hang (a shared flag gives one release for two waiters)
#   M2 same-cycle release removed                                   -> watchdog hang, or cache_order_checker (a later release taken by the wrong waiter)
#   M3 CAM val term removed                                         -> TB monitor O-CAM (tb_cache_subsystem_ooo.svh; the RTL has no a_wait_live; the order checker cannot see it: only adds waits)
# Usage: run_mutation_regression.sh [-o outroot] [-S "seeds"] [-L line]   Report: <outroot>/mutation.log, one line per mutation: DETECTED (by what) / SURVIVED / NOT APPLIED
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; RTL="$HERE/.."
OUT=${CACHE_TB_OUT:-/tmp/cache_tb}/mutation; SEEDS="1 2 3"; LINE=64
while getopts "o:S:L:" o; do case $o in o) OUT=$OPTARG;; S) SEEDS=$OPTARG;; L) LINE=$OPTARG;; *) sed -n 2,14p "$0"; exit 2;; esac; done
grep -q 'CACHE_OOO_EN' "$RTL/cache_ss_pkg.sv" || { echo "PENDING: the RTL has no CACHE_OOO_EN (v3 not present): nothing to mutate"; exit 3; }
mkdir -p "$OUT"; : > "$OUT/mutation.log"
# name @ file @ sed expression (PLACEHOLDER) | expected detector
MUTS=(    # name @ file @ sed -E expression @ expected detector   (patterns written against the real source lines)
 "M1_coverage_rule_removed@cache_route.sv@s/(assign w(RM|WM|RW|WR) += need_(RM|WM|RW|WR)) && !(rh|wh)_tail_f(RM|WM|RW|WR);/\\1;/@a_flag_owner or watchdog"
 "M2_same_cycle_release_removed@cache_queues.sv@s/ \\|\\| \\(flag_set\\[[0-3]\\] && (rh|wh)_tail_idx == (rh|wh)_head_idx\\)//@watchdog or order checker"
 "M3_cam_val_removed@cache_route.sv@s/\\((rh|wh)_(swm|idm)_q(\\[s3_way\\])? & (rh|wh)_val\\)/(\\1_\\2_q\\3)/@O-CAM monitor"
)
for m in "${MUTS[@]}"; do
  IFS='@' read -r name file expr exp <<< "$m"
  d="$OUT/$name"; mkdir -p "$d"; src="$RTL/$file"
  [[ -f $src ]] || { echo "$name: $file missing -> NOT APPLIED" | tee -a "$OUT/mutation.log"; continue; }
  sed -E "$expr" "$src" > "$d/$file" || { echo "$name: bad sed expression -> NOT APPLIED" | tee -a "$OUT/mutation.log"; continue; }
  if cmp -s "$src" "$d/$file"; then echo "$name: pattern did not match $file -> NOT APPLIED (adapt the sed expression)" | tee -a "$OUT/mutation.log"; continue; fi
  detected=0; why=""
  for sd in $SEEDS; do
    CACHE_TB_SUBST="$file=$d/$file" "$HERE/run_tb_cache_subsystem.sh" -O 1 -B -L "$LINE" -s "$sd" -t all -o "$d/run" -p +fencecov_req=0 > "$d/s$sd.log" 2>&1
    if ! grep -q 'TEST PASSED' "$d/s$sd.log"; then detected=1; why=$(grep -h -E 'TBERR|a_flag_owner|a_wait_live|TIMEOUT|ORDERCHK' "$d/s$sd.log" | head -1 | cut -c1-120); break; fi
  done
  [[ $detected -eq 1 ]] && echo "$name: DETECTED seed $sd ($why); expected: $exp" | tee -a "$OUT/mutation.log" || echo "$name: SURVIVED all seeds ($SEEDS); expected: $exp" | tee -a "$OUT/mutation.log"
done
