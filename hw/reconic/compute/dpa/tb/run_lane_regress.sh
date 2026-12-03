#!/usr/bin/env bash
# run_lane_regress.sh: regression of the lane / wrapper / dm benches. Usage: run_lane_regress.sh [-o outroot] [-S "seeds"] [-L "64 128 256"] [-e "1 0"] [-k] [-x xcelium|questa]
# -x sim    simulator: xcelium (default, run_lane_tb_xcm.sh) or questa (run_lane_tb.sh)
# -k also runs the expected-FAIL checks (EC=1; reported as XFAIL ok / XPASS, they never change the exit status):
#    cacheroom +force_cache_room (gate defeated -> must hang, watchdog)
# Prints one line per run (see run_lane_tb.sh / run_lane_tb_xcm.sh); exit 0 only if everything passed.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEEDS="1 2 3"; LINES="64"; ECS="1"; OUT=${DPA_TB_OUT:-/tmp/dpa_lane_tb}; EXTRA=()
KNOWN=0; SIM=xcelium
while getopts "o:S:L:e:kx:" o; do case $o in o) OUT=$OPTARG;; S) SEEDS=$OPTARG;; L) LINES=$OPTARG;; e) ECS=$OPTARG;; k) KNOWN=1;; x) SIM=$OPTARG;; esac; done
export DPA_TB_OUT=$OUT
case $SIM in xcelium) RUN=run_lane_tb_xcm.sh;; questa) RUN=run_lane_tb.sh;; *) echo "bad -x $SIM"; exit 2;; esac
rc=0
LANE_TESTS="reset basic txsizes modes stale badring bp_stall inflight collide loop_rand ack cacheline warm boot loop_ce cacheroom arbrace stalego coh_m00 coh_m01 coh_m11 coh_alias coh_cont coh"
for L in $LINES; do for E in $ECS; do
  first=1
  for t in $LANE_TESTS; do
    ss=1; case $t in loop_rand|collide|stale|loop_ce|cacheline|bp_stall|cacheroom|arbrace|coh_alias|coh_cont|coh) ss=$SEEDS;; esac
    for s in $ss; do
      "$HERE/$RUN" -b lane -t $t -s $s -L $L -e $E $([[ $first -eq 0 ]] && echo "-n") 2>&1 | grep -E '^\[lane' ; [[ ${PIPESTATUS[0]} -eq 0 ]] || rc=1
      first=0
    done
  done
  if [[ $E -eq 1 && $L -eq 64 ]]; then
    "$HERE/$RUN" -b wrapper -t t7 -s 99 -L $L -e $E > /dev/null 2>&1; "$HERE/$RUN" -b dm -t dm6 -s 99 -L $L -e $E > /dev/null 2>&1
    for s in $SEEDS; do "$HERE/$RUN" -n -b wrapper -t t7 -s $s -L $L -e $E 2>&1 | grep -E '^\[wrapper'; [[ ${PIPESTATUS[0]} -eq 0 ]] || rc=1; done
    "$HERE/$RUN" -n -b wrapper -t t7_wrap -s 1 -L $L -e $E 2>&1 | grep -E '^\[wrapper'; [[ ${PIPESTATUS[0]} -eq 0 ]] || rc=1
    for t in dm6 dm19; do for s in $SEEDS; do "$HERE/$RUN" -n -b dm -t $t -s $s -L $L -e $E 2>&1 | grep -E '^\[dm'; [[ ${PIPESTATUS[0]} -eq 0 ]] || rc=1; done; done
  fi
done; done
# expected-FAIL checks: $1 = label, $2 = text that must appear in the simulate.log, rest = run_lane_tb.sh arguments
xfail() {
  local lab=$1 pat=$2; shift 2
  local out log; out=$("$HERE/$RUN" "$@" 2>&1); log=$(echo "$out" | grep -E '^\[lane' | sed -E 's/.*\[(\/[^]]*simulate.log)\]$/\1/')
  if echo "$out" | grep -q 'TEST FAILED' && [[ -n $log ]] && grep -q "$pat" "$log"; then echo "[XFAIL ok] $lab: failed as expected ($pat)"
  else echo "[XPASS/unexpected] $lab: did not fail the expected way"; echo "$out" | grep -E '^\[lane'; fi
}
if [[ $KNOWN -eq 1 ]]; then
  for L in $LINES; do
    xfail "cacheroom +force_cache_room L=$L" "watchdog: test cacheroom" -b lane -t cacheroom -s 1 -L $L -e 1 -p +force_cache_room
  done
fi
exit $rc
