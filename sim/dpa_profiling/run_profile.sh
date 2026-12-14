#!/usr/bin/env bash
# run_profile.sh: DPA lane profiling matrix (Profile 2 = loopback payload, Profile 3 = coherence payload / CE + lane cache).
# Runs the `perf` test of tb_dpa_lane (hw/reconic/compute/dpa/tb) with the probes of tb_dpa_lane_prof.svh, one directory per run,
# then calls plot_profile.py (CSV + plots + summary). No RTL / firmware is changed; the payloads are built with their own Makefiles.
#
# Usage: run_profile.sh [options]
#   -P 2|3|all     profile(s) to run (default all)
#   -s "64 128 .." packet sizes, Profile 2   (default "64 128 256 1024")
#   -L "64 128"    cache line sizes          (default "64 128"; Profile 3 always uses the first one only unless -3L is given)
#   -m "0 1 3"     packet modes for the main P2 matrix (default all three; one throughput + cache figure per mode): 3 = header+payload through the cache (11), 1 = header only (01), 0 = memory only (00)
#   -e "1"         ENABLE_CACHE values for P2 (default "1")
#   -S "1"         seeds (default "1"); every job is run for every seed
#   -o DIR         output directory (default ./prof_out)
#   -j N           parallel jobs (default 4)
#   -C vex|vex2    compute engine core (default vex; vex2 = VexiiRiscv dat2_rb_la, compute_engine_vex2, Xcelium runner only)
#   -x auto|questa|xcelium  simulator (default auto: hw/.../tb/run_lane_tb_xcm.sh (Xcelium) when it exists, else run_lane_tb.sh (Questa))
#   -u 0|1         also run the unloaded-latency point (+win=1, one packet in flight) for every P2 config (default 1)
#   -X 0|1         P2 extras (default 1): modes 00/01 at 64 and 1024 B (L=64), HBM model default latency, one TX back-pressure point
#   -l N           HBM model fixed read latency in cycles (default 40)
#   -3s "64 512 1500"  Profile 3 packet sizes (default)
#   -n             do not simulate, only (re)run the parse/plot step on DIR
#   -p             skip the plot step
#   -k REGEX       only run the jobs whose name matches REGEX (re-run a subset into an existing DIR; jobs.txt keeps the full list)
# Output: DIR/{jobs.txt, build/, sim/<run dirs>, logs/<job>.log + <job>.simulate.log + <job>.meta, profile.csv, *.png, *.svg, summary.txt}
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
TB=$ROOT/hw/reconic/compute/dpa/tb
PROF=all; SIZES="64 128 256 1024"; CL_SIZES="64 128"; MODES="0 1 3"; ECS="1"; SEEDS="1"; OUT=./prof_out; JOBS=4; SIM=auto; UNL=1; EXTRA=1; LAT=40
P3SIZES="64 512 1500"; ONLYPLOT=0; NOPLOT=0; KEY=""; CORE=vex
while [[ $# -gt 0 ]]; do case $1 in
  -P) PROF=$2; shift 2;; -s) SIZES=$2; shift 2;; -L) CL_SIZES=$2; shift 2;; -m) MODES=$2; shift 2;; -e) ECS=$2; shift 2;;
  -S) SEEDS=$2; shift 2;; -o) OUT=$2; shift 2;; -j) JOBS=$2; shift 2;; -x) SIM=$2; shift 2;; -u) UNL=$2; shift 2;; -X) EXTRA=$2; shift 2;;
  -l) LAT=$2; shift 2;; -C) CORE=$2; shift 2;; -3s) P3SIZES=$2; shift 2;; -n) ONLYPLOT=1; shift;; -p) NOPLOT=1; shift;; -k) KEY=$2; shift 2;;
  -h|--help) sed -n 2,30p "$0"; exit 0;; *) echo "unknown option $1"; sed -n 2,30p "$0"; exit 2;; esac; done
mkdir -p "$OUT"; OUT=$(cd "$OUT" && pwd)

if [[ $SIM == auto ]]; then [[ -x $TB/run_lane_tb_xcm.sh ]] && SIM=xcelium || SIM=questa; fi
case $SIM in xcelium) RUNNER=$TB/run_lane_tb_xcm.sh;; questa) RUNNER=$TB/run_lane_tb.sh;; *) echo "bad -x"; exit 2;; esac
[[ -x $RUNNER ]] || { echo "runner $RUNNER not found"; exit 2; }
case $CORE in vex) CSFX="";; vex2) CSFX=_vex2; [[ $SIM == xcelium ]] || { echo "-C vex2 needs the Xcelium runner (-x xcelium)"; exit 2; };; *) echo "bad -C $CORE"; exit 2;; esac
export CE_CORE=$CORE   # read by the runner (run_lane_tb_xcm.sh)
# Profile 3 flush modes: VexiiRiscv has no whole-D$ invalidate (sw/dpa/platform/dpa_dcache.h), FLUSH_MODE=1 is VexRiscv only
P3FMS="1 2"; [[ $CORE == vex2 ]] && P3FMS="2"

if [[ $ONLYPLOT -eq 0 ]]; then
  mkdir -p "$OUT/logs" "$OUT/sim" "$OUT/build"
  BUILD=$OUT/build
  # cache configuration of this run (plot_profile.py reads CACHE_N_ROB/CACHE_N_MSHR from it): package values; the runner's
  # -W/-H defaults (4/1) equal the package defaults
  PKG=$ROOT/hw/reconic/compute/cache_subsystem/cache_ss_pkg.sv
  { echo "CACHE_SIZE=$(( $(sed -n 's/.*localparam int unsigned CACHE_SIZE *= *\([0-9 *]*\);.*/\1/p' "$PKG") ))"
    for k in CACHE_N_ROB CACHE_N_MSHR; do echo "$k=$(sed -n "s/.*localparam int unsigned $k *= *\([0-9]*\);.*/\1/p" "$PKG")"; done
    echo "CACHE_WAYS=$(sed -n 's/^`define CACHE_WAYS_DEFAULT *\([0-9]*\).*/\1/p' "$PKG")"
    echo "CACHE_INDEX_HASH=$(sed -n 's/^`define CACHE_INDEX_HASH_DEFAULT *\([0-9]*\).*/\1/p' "$PKG")"; } > "$OUT/cache_cfg.txt"
  echo "simulator: $SIM ($RUNNER)  out: $OUT  jobs: $JOBS"
  # ---- firmware, once, before any parallel job (the runner would build it on first use: race)
  mk() { [[ -f $2 ]] || make -C "$ROOT/sw/dpa/$1" BUILD_DIR="$3" ${4:-} all > "$3.log" 2>&1 || { echo "build failed: $3.log"; exit 3; }; }
  mk bootrom/vex "$BUILD/bootrom/bootrom.sv" "$BUILD/bootrom"
  mk payloads/descriptors_test "$BUILD/fw/dpa_loopback.hex" "$BUILD/fw"
  # Profile 3 runs at the first line size only: the coherence payload's cache-alias helper must know it (CACHE_L)
  CL0=${CL_SIZES%% *}
  CSZ=$(sed -n 's/^CACHE_SIZE=//p' "$OUT/cache_cfg.txt"); CSL=$(python3 -I -c "print(int(__import__('sys').argv[1]).bit_length()-1)" "$CSZ")   # log2(cache_ss_pkg::CACHE_SIZE) for the alias helper
  mk payloads/coherence_test "$BUILD/fw_coh/dpa_coh.hex" "$BUILD/fw_coh" "CORE=$CORE CACHE_L=$CL0 CACHE_SIZE_LOG2=$CSL"
  for fm in $P3FMS 0; do
    mk payloads/coherence_test "$BUILD/fw_coh_f$fm/dpa_coh.hex" "$BUILD/fw_coh_f$fm" "CORE=$CORE FLUSH_MODE=$fm CACHE_L=$CL0 CACHE_SIZE_LOG2=$CSL"
  done
  LOOPHEX=$BUILD/fw/dpa_loopback.hex

  # ---- job list: name|L|EC|FM|plusargs     (FM empty = payload default; +loop jobs use the loopback payload)
  JL=$OUT/jobs.txt; : > "$JL"
  # P2 sizing. Window = CE posts 256 -> 640 (384 packets), RX saturated through the window end (npkts 1024).
  # With the 128/128 rings the lane moved in waves of 128 packets and the window had to span whole waves. Since the ring split
  # (RX 256, TX 128; the CE posts to the next free TX slot) there are no waves: shifting the window (posts 200..584, 320..704,
  # 384..768, 256..1024) changes the rate by < 0.1% (2026-12-04, L=128, 256 B, modes 0 and 3); a start at 128 is ~0.5% low (warm-up).
  p2() { # name L EC mode size win extra...
    local n=$1 l=$2 e=$3 m=$4 sz=$5 w=$6 lat=${P2LAT:-$LAT}; shift 6
    local skip=256 wend=640 npk=1024
    [[ $w -ne 0 ]] && { skip=20; wend=60; npk=60; }
    echo "$n|$l|$e||+loop +loopfw=$LOOPHEX +sz=$sz +mode=$m +win=$w +hbm_lat=$lat +npkts=$npk +skip=$skip +wend=$wend $*" >> "$JL"
  }
  if [[ $PROF == 2 || $PROF == all ]]; then
    for l in $CL_SIZES; do for e in $ECS; do for m in $MODES; do for sz in $SIZES; do
      p2 "p2_L${l}_ec${e}_m${m}_sz${sz}_sat" $l $e $m $sz 0
      [[ $UNL -eq 1 ]] && p2 "p2_L${l}_ec${e}_m${m}_sz${sz}_unl" $l $e $m $sz 1
    done; done; done; done
    if [[ $EXTRA -eq 1 ]]; then
      l0=${CL_SIZES%% *}
      for m in 0 1; do for sz in 64 1024; do
        [[ " $MODES " == *" $m "* && " $SIZES " == *" $sz "* && " $ECS " == *" 1 "* ]] && continue   # already in the main matrix
        p2 "p2_L${l0}_ec1_m${m}_sz${sz}_sat" $l0 1 $m $sz 0
        [[ $UNL -eq 1 ]] && p2 "p2_L${l0}_ec1_m${m}_sz${sz}_unl" $l0 1 $m $sz 1
      done; done
      p2 "p2_L${l0}_ec1_m3_sz256_sat_hbmdef" $l0 1 3 256 0 +hbm_default
      p2 "p2_L${l0}_ec1_m3_sz256_sat_txbp50" $l0 1 3 256 0 +txbp=50
      p2 "p2_L${l0}_ec1_m3_sz1024_sat_txbp1" $l0 1 3 1024 0 +txbp=1
      for sz in 256 1024; do P2LAT=10 p2 "p2_L${l0}_ec1_m3_sz${sz}_sat_lat10" $l0 1 3 $sz 0; done
    fi
  fi
  if [[ $PROF == 3 || $PROF == all ]]; then
    l0=${CL_SIZES%% *}
    for fm in $P3FMS; do for e in 0 1; do for sz in $P3SIZES; do
      # coherence payload: the CE reads and rewrites the packet; window 100 packets after 40 warm-up
      # EC=0: +nocheck (the TX data check fails by design at small sizes: the CE's narrow stores are not complete when the PR reads, see README)
      nc=""; [[ $e -eq 0 ]] && nc="+nocheck"
      echo "p3_f${fm}_ec${e}_sz${sz}|$l0|$e|$fm|+sz=$sz +mode=3 +win=0 +hbm_lat=$LAT +npkts=200 +skip=40 +wend=140 $nc" >> "$JL"
    done; done; done
    # trace runs for the D$ analysis (Profile 3a): refill reasons + flusher events
    echo "p3_f2_ec1_sz1024_dctrace|$l0|1|2|+sz=1024 +mode=3 +win=0 +hbm_lat=$LAT +npkts=100 +skip=40 +wend=60 +dctrace +dctrace_n=150 +flushtrace" >> "$JL"
    echo "p3_f2_ec1_sz512_dctrace|$l0|1|2|+sz=512 +mode=3 +win=0 +hbm_lat=$LAT +npkts=100 +skip=40 +wend=60 +dctrace +dctrace_n=150 +flushtrace" >> "$JL"
    echo "p3_f2_ec1_sz1024_tags|$l0|1|2|+sz=1024 +mode=3 +win=0 +hbm_lat=$LAT +npkts=60 +skip=44 +wend=48 +tagdbg=0,ff" >> "$JL"
  fi

  # ---- one job: runs the simulator script, copies the raw log, writes the meta file
  run_job() { # line seed nflag
    IFS='|' read -r name l e fm pa <<< "$1"; local seed=$2 nflag=$3
    local jn="${name}_s${seed}"
    local fmo=(); [[ -n $fm ]] && fmo=(-F "$fm")
    local pl=(); for a in $pa; do pl+=(-p "$a"); done
    RUNTAG="_${name}" DPA_TB_BUILD="$BUILD" "$RUNNER" -b lane -t perf -s "$seed" -L "$l" -e "$e" "${fmo[@]}" $nflag -o "$OUT/sim" "${pl[@]}" > "$OUT/logs/$jn.log" 2>&1
    local rd; rd=$(ls -d "$OUT"/sim/lane_perf_s${seed}_L${l}_ec${e}${CSFX}${fm:+_f$fm}_${name} 2>/dev/null | head -1)
    [[ -n $rd && -f $rd/simulate.log ]] && cp "$rd/simulate.log" "$OUT/logs/$jn.simulate.log"
    printf 'name=%s\nseed=%s\nL=%s\nec=%s\nfm=%s\nsim=%s\ncore=%s\nverdict=%s\n' "$name" "$seed" "$l" "$e" "$fm" "$SIM" "$CORE" \
      "$(grep -aE 'TEST (PASSED|FAILED)' "$OUT/logs/$jn.log" | tail -1 | sed 's/.*\] //;s/ (.*//')" > "$OUT/logs/$jn.meta"
    echo "done $jn: $(tail -1 "$OUT/logs/$jn.log" | cut -c1-120)"
  }
  export -f run_job; export OUT BUILD RUNNER SIM CORE CSFX

  # phase A: the first job of every (L, EC) configuration compiles it (no -n); different configs have different directories: parallel
  : > "$OUT/phaseA.txt"; : > "$OUT/phaseB.txt"; declare -A seen
  for seed in $SEEDS; do
    while IFS= read -r line; do
      IFS='|' read -r name l e fm pa <<< "$line"
      [[ -n $KEY && ! $name =~ $KEY ]] && continue
      key="L${l}_ec${e}"
      if [[ -z ${seen[$key]:-} ]]; then seen[$key]=1; echo "$line|$seed|" >> "$OUT/phaseA.txt"; else echo "$line|$seed|-n" >> "$OUT/phaseB.txt"; fi
    done < "$JL"
  done
  runline() { IFS='|' read -r name l e fm pa seed nf <<< "$1"; run_job "$name|$l|$e|$fm|$pa" "$seed" "$nf"; }
  export -f runline
  echo "phase A (compile + first run of each config): $(wc -l < "$OUT/phaseA.txt") jobs"
  tr '\n' '\0' < "$OUT/phaseA.txt" | xargs -0 -P "$JOBS" -I{} bash -c 'runline "$1"' _ {}
  echo "phase B: $(wc -l < "$OUT/phaseB.txt") jobs"
  tr '\n' '\0' < "$OUT/phaseB.txt" | xargs -0 -P "$JOBS" -I{} bash -c 'runline "$1"' _ {}
  echo "failed jobs: $(grep -L 'verdict=TEST PASSED' "$OUT"/logs/*.meta 2>/dev/null | wc -l)  (grep verdict= $OUT/logs/*.meta)"
fi

[[ $NOPLOT -eq 1 ]] || python3 "$HERE/plot_profile.py" "$OUT"
