# DPA lane profiling

Profiles the DPA lane (`dpa_lane`: VexRiscv CE + packet writer + lane cache + packet reader + desc_mem + HBM model) with read-only
testbench probes. No RTL and no firmware are changed; the payloads are built with their own Makefiles.

* Profile 2: loopback payload `sw/dpa/payloads/descriptors_test` (CE polls the RX ring, posts TX, re-arms RX; never touches packet data).
* Profile 3: coherence payload `sw/dpa/payloads/coherence_test`, `FLUSH_MODE` 1 (whole D$ flush) and 2 (single-line flushes), EC=0/1:
  (a) why the CE refetches stack lines with FLUSH_MODE=2, (b) where EC=1 loses cycles against EC=0.

## Run

```
sim/dpa_profiling/run_profile.sh -o /path/out -j 6              # full matrix, P2 + P3
sim/dpa_profiling/run_profile.sh -P 2 -s "64 256" -L "64" -S "1 2" -o out   # a subset, two seeds
sim/dpa_profiling/run_profile.sh -o out -k 'p3_f2'              # re-run matching jobs into an existing dir
sim/dpa_profiling/run_profile.sh -o out -n                      # only parse + plot an existing dir
```

Options: `-P 2|3|all`, `-s` sizes, `-L` cache line sizes (64/128/256), `-m` packet modes (3 = 11 header+payload through the cache, 1 = 01,
0 = 00), `-e` ENABLE_CACHE list, `-S` seeds, `-o` out dir, `-j` parallel jobs, `-x auto|questa|xcelium`, `-u` unloaded-latency runs,
`-X` P2 extras (modes 00/01 at 64/1024 B, HBM default latency, HBM latency 10, TX back-pressure points), `-l` HBM latency (40),
`-3s` P3 sizes, `-k REGEX`, `-p` no plots. `-h` prints the usage.
`-C vex|vex2` selects the compute engine core (default `vex`; `vex2` = VexiiRiscv dat2_rb_la, `compute_engine_vex2`, Xcelium only:
the runner reads `CE_CORE`, config and run dirs get the suffix `_vex2`). First vex2 run: `20261214_vex2_dat2_rb_la` (same Profile 2 matrix as `20261211_v3_sameclk`). Profile 3 with `-C vex2` runs FLUSH_MODE 2 only
(Zicbom, no whole-D$ invalidate); vex / vex2 Profile 3 on the same RTL: `20261214_vex_p3`, `20261214_vex2_p3` (`-P 3 -L 128`).
Failed jobs: `grep -L 'verdict=TEST PASSED' $OUT/logs/*.meta`, then re-run only those with `-k '^(name1|name2)$'` (the regex is matched against the job name without the seed suffix;
`jobs.txt` always keeps the full list; the first re-run job of each configuration recompiles it, so a testbench edit is picked up). The plot step lists failed / incomplete jobs in `summary.txt`.

Simulator: `-x auto` uses `hw/reconic/compute/dpa/tb/run_lane_tb_xcm.sh` (Xcelium) when it exists, else `run_lane_tb.sh` (Questa).
`-x questa|xcelium` forces one. Both take the same CLI. The probes compile on both (checked on both with the same stimulus).
The firmware is built once before any parallel job (`$OUT/build`, passed as `DPA_TB_BUILD`). The first job of each (L, EC) configuration
compiles it (phase A, configs in parallel), all other jobs reuse the compiled library (`-n`, phase B). The compiled library is stale
after a testbench edit: use a fresh output directory (or delete `$OUT/sim/cfg_*`).
Library isolation (Xcelium): `xmelab` UPDATES the `.pak` of `unisims_ver` and `xpm` in the library it elaborates against. With the shared, world-writable
`/work/amotta/sim_libs/xcelium`, parallel elaborations (ours or other users') corrupt each other (`*E,DLCSMD: Dependent checksum module unisims_ver.MMCME4_ADV ... doesn't match`,
`*F,INTERR`). `run_lane_tb_xcm.sh` therefore copies those two libraries (about 340 MB, 0.3 s) into `$OUT/sim/cfg_*/simlib/` and builds a per-config `cds.lib`
(`UNDEFINE` + `DEFINE` of both, everything else included from the shared `cds.lib`); the shared library is never written (read-only open only). `XCM_SHARED_LIBS=1` restores the old behavior.
Read-only copies do not work (`xmelab` ends with `*F,INTERR`): the copy must be writable and private to one configuration.

Output (`$OUT`): `jobs.txt`, `logs/<job>.log` (console), `logs/<job>.simulate.log` (raw simulator log), `logs/<job>.meta`,
`sim/<run dirs>`, `profile.csv` (one row per run, every PROF value as a column + derived columns), `summary.txt` and the plots
(`*_dark.svg`: dark-surface SVG only).

Plots (every title states the profile, the firmware, the load, the packet mode and what EC / FM / L mean):
All y axes use fixed limits (`YLIM` in `plot_profile.py`), the same in every mode and run folder, so figures compare directly; an axis is widened
(with a WARNING on stdout) only if a run's data goes beyond its limit.
`throughput_gbps_m<mode>`, `throughput_mpps_m<mode>` (one pair per packet mode 0 / 1 / 3 of the Profile 2 matrix: whole design and each
subcomponent vs packet size: sustained = solid, ceiling = dashed, one marker per L), `cache_m<mode>` (lane cache per packet mode: lookups per
packet by outcome, ROB depth and fills / write-backs in flight, fills and victims per packet), `latency_e2e` (avg and p99, ns and cycles, unloaded and saturated), `latency_stages_ns` / `_cycles` (stacked per-stage average,
end-to-end p99 marked), `ce_cycles` (CE cycles per packet by cause), `p3_cycles`, `p3_refills` (Profile 3). Latency, stage and CE-cycle plots are mode 3.
Plots use runs that produced PROF data; a run whose verdict is not `TEST PASSED` is still plotted where it has data (marked `*` in the Profile 3 labels) and listed in `summary.txt`
(section "Run status": FAILED = data but failed checks, NO DATA = crashed / not run, skipped by the plots). One fixed color per component in all plots
(dataviz default palette: whole design blue, CE orange, packet writer aqua, lane cache yellow, HBM magenta, packet reader green, TX violet,
rx_router red).

## Test configuration

Profile 2 saturated point (`+win=0`): the TB sends back to back (1 beat/cycle = 128 Gb/s offered per lane) 1024 packets; the RX ring
fills (256 entries plus the packet writer FIFOs) and the window is CE posts 256..640 (384 packets), so the RX side is blocked (`rx_blk_fifo` ~ 0.9-1,
`rx_idle` = 0) during the whole window: steady state, ring backlog. RX, CE and TX counts of the window agree. With the old 128/128 rings the lane
moved in waves of 128 packets and the window had to span whole waves; since the ring split (RX 256, TX 128, the CE posts to the next free TX
slot) the flow is smooth: moving or stretching the window changes the rate by < 0.1% (a start at post 128 reads ~0.5% low: warm-up). TX ready is always 1 (except the TX back-pressure runs).
Unloaded point (`+win=1`): one packet in flight (latency without queueing). HBM model: fixed read latency 40 axis cycles (`+hbm_lat`), ready 100 %,
`+hbm_default` = the model's own random latency (rd 2 + 0..12, ready 60 %).
Profile 3: 200 packets, window = posts 40..140, coherence payload, L=64, mode 11, HBM latency 40. EC=0 runs use `+nocheck`
(with the cache bypassed the CE's narrow stores are not complete when the packet reader fetches the packet: TX data mismatch at small
sizes in the saturated run, see the report).
Profile 3 data check (EC=1): every TX packet is compared with `coh_xform(rx packet)`. The `seq` field (bytes 8/9) is the payload's count of handled packets, and the payload starts its ring scan
at whatever slot is VALID first when it boots (not always slot 0): the first TX packet (slot 0) can carry seq 115 instead of 0, and the rest follow in ring order. The perf bench therefore sets the
expected seq of each packet at its CE TX post (`pf_seq_fix`, `tb_dpa_lane_perf.svh:195`): seq = number of CE TX posts before this one, packet k = slot k%128, lap k/128. Every other byte is still compared exactly.

## Metrics (all in the steady-state window; "per pkt" = divided by the CE TX posts of the window; cycles are 4 ns)

| Line / CSV prefix | Meaning |
|---|---|
| `win_`, `rate_` | window length, TX packets/bytes, `tx_pps`, `tx_gbps` (TX bytes of the window), `ce_pps` (CE posts/s) |
| `ccls_` | CE core cycles per packet, one class per core cycle, priority order: `ret` instruction retires; `flush` D$ flush instruction stall; `rdhaz` a load/refill/poll waits in the dbus bridge for the B of older stores (VexRiscv `dBusToAxi4Shared_hazard`: no read while a write is pending); `dref` D$ refill in flight; `dunc` uncached (desc ring) read in flight; `iref` I$ refill in flight; `store` store command back-pressure; `fence` fence in execute stuck; `other` (branches, mul/div, flusher walk halting memory ops) |
| `unc_` | uncached desc reads per packet and latency (AR valid -> R last at the core): RX ring / TX ring |
| `st_` | stores per packet and latency AW handshake -> B at the core: TX ring, RX ring, DRAM (`pending[]` bitmap, stack), `tagpost` = the VALID tag store of the TX post |
| `ifetch_` | I$ refills per packet and latency |
| `cf_` | lane cache v2 (`cache_filter`, pipelined, one lookup per cycle) busy = fraction of window cycles with a lookup in S2 (`s2_v_q`: a request accepted two cycles earlier), split by owner (I$, D$, PW+PR; `s2_q.id`) and read/write (`s2_q.is_wr`); `inval_cyc` = `invalid_valid`, `flush_cyc` = `tag_ram_state` FLUSHING / FLUSH_DRAIN |
| `cfchk_` | lookups per packet by owner and read/write, from the S2 decision: hit (`s2_hit`) / miss clean (no dirty victim) / miss dirty (`s2_vdirty` = a write-back follows). Includes misses without a fill (full-line write skip), see `cffill_` |
| `cfocc_` | v2 meaning (key names kept): `r1..r8` = fraction of window cycles with ROB depth `rob_cnt` in 0, 1-3, 4-7, 8-15, 16-31, 32-47, 48-63, 64; `w1..w8` = fills in flight `fills_out` in 0, 1-3, 4-7, 8-11, 12-15, 16-23, 24-31, 32 |
| `cfdepth_` | average ROB depth `rob` (of 64), fills in flight `fills` and write-backs in flight `wb` (misses in flight, of 32 each); `rob_ne`, `fill_ne`, `wb_ne` = fraction of cycles with the count above 0 |
| `cffill_` | per packet: `fill` lookups that issue a line fill (`s2_fill`), `nofill` misses without a fill (full-line write: the line is not fetched), `victim` dirty victims (= write-backs, `s2_vdirty`) |
| `cfv3_` | only with `-define PF_HAS_OOO` (lane cache v3 RTL): `phit` pending-hit lookups per packet (counted as hits in `cfchk_`, hit = `s2_hit \|\| s2_phit`), `fills_adm` / `wb_adm` average admission counters (same meaning as v2 `cfdepth_fills` / `wb`). Not yet in the report: `cnt_hit_*` counters (need the v3 RTL path of cache_sched_ooo), `ar_lag`, v3 `mq_cnt` / `rh_cnt` / `wh_cnt` |
| `cfsets` (log line only, not in the CSV) | sets of the lane cache with at least one lookup in the window (`touched` of `nsets`, by owner i/d/pw), distinct tags per touched set (`tags_avg/max`: >1 = several addresses competing for one line), `sets90` = fewest sets holding 90% of the lookups. `ways`/`ways_used_avg/max` = associativity and distinct ways looked up per touched set. Per-set table (lookups by owner, misses, lookups per way, tags) in the run directory: `cfsets_<cfg>.txt`; `python3 cache_buckets.py <result dir>` summarises all of them (set and way balance, working set vs capacity, overfull sets) |
| `cewait_` | cycles per packet a CE request waits at the cache input (`axim_ce_to_cache` valid && !ready; the 2-deep AR/AW queue of the filter is full), by why: `_inv` flush or invalidation in progress, `_pw` / `_ce` the filter accepts a PW/PR / CE request this cycle (the CE waits its turn), `_idle` the filter accepts nothing (ROB / fill / write-back credits exhausted, same-set hazard, write burst not ready) |
| `hbm_` | hbm_mux master side: AR/AW/W/R/B beats and stall cycles per window cycle (1.0 = one beat every cycle) |
| `dmux_` | desc_mux slave ports (CE, host, PW, PR): grants per packet and wait cycles per packet (`valid && !ready`), desc_mem busy |
| `prhist`, `pr_*` | packet_reader in-flight histogram (0..32), average, max |
| `dmctl_` | dm_control: `alloc_*` stage 1 (descriptor allocation; `alloc_poll` = waiting for a FREE entry), `s3_*` stage 2/3 command + stream (`s3_idle`), `cmpl_*` completion; fractions of window cycles |
| `rxtx_` | RX input beats / blocked (`rx_blk_fifo`: packet FIFO full, `rx_blk_md`: metadata not ready) / idle; TX beats / stalls |
| `lat_e2e` | ns, lane first beat accepted -> first TX beat (min/avg/p99/max); `lat_off` from the first beat presented by the TB |
| `lat_rx2pw`, `lat_pw2ce`, `lat_ce`, `lat_post2pr`, `lat_pr2tx` | stage split: accept -> PW writes VALID; VALID -> CE reads it (ring poll lap); CE sees VALID -> TX post; TX post -> PR fetches the VALID TX entry; PR fetch -> first TX beat |
| `dcwhy_` | Profile 3 D$ refills per packet by class (stack / globals / packet) and reason (cold, evicted, flushed, store_absent), flush ops, spurious walks |
| derived (CSV) | `util_<comp>` busy fraction (pw = max of alloc/stream/completion busy; cache = the busiest cache resource = max(lookup rate `cf_busy`, ROB depth / 64, fills in flight / 32, write-backs in flight / 32) (`util_cache_lookup/_rob/_fill/_wb` keep the four); a pipelined cache accepts one request per cycle, so the lookup rate is its throughput limit and the three occupancies are its latency-hiding limits (credits); `cf_hit_rate`, `cf_lookups_pp`; hbm = max beat rate of AR/AW/W/R; pr = fraction of cycles with a packet in flight; tx = TX beat rate; ce = 1 by construction), `ceil_*_<comp>` = sustained rate / util (busy-limited ceiling), `max_downstream_*` |

Ceilings are estimates (rate / busy fraction): a component at 0.99 busy is the limiter; one at 0.3 has about 3x headroom if nothing else changed.
The CE has no idle time in the saturated runs (ceiling = its rate); `rx_router` is not instantiated in the lane bench (it lives in
`dpa_wrapper`), so it has no probe and no curve.

## Probe locations (`hw/reconic/compute/dpa/tb/`)

* `tb_dpa_lane_prof.svh` (included at the end of the probe section of `tb_dpa_lane_perf.svh`):
  D$ shadow model `:18-66` (refill reason), flusher accounting / trace `:67-155`, CE core cycle classes `:156-248`
  (`class of this core cycle` `:232`), store latency `:221`, lane cache v2 probes `gen_pa_cf` `:311-343` (`PF_CF` = `LCF` define `:15`, owner decode `pa_owner` (ID map block at the top of `tb_dpa_lane_perf.svh`, all widths from `dpa_pkg::CacheIdWidth` / `ce_IdWidthToUncore`: cache id = {cache_mux select: 0 CE, 1 PW/PR; CE uncore id}, CE_VEX CE id = 2*core + {0 I$, 1 D$}, e.g. 2'b00 I$ / 2'b01 D$ / 2'b10 PW/PR for one core),
  `pf_holder` `:313`), hbm_mux, packet_reader and dm_control histograms, desc_mux per port, per-packet latency stages, report task `prof_report` `:432`
  (`cf`/`cfchk`/`cfocc`/`cfdepth`/`cffill`/`cewait` lines `:468-481`).
* `tb_dpa_lane.sv:52`: `` `LCF `` = `...cache_subsystem_instance.cache_filter_instance` (all lane cache probes go through it).
* `tb_dpa_lane_perf.svh`: window control (CE TX post counter `:191`), expected-seq patch `pf_seq_fix` `:195`, D$ refill hit/miss classifier (`gen_pf_filter` `:148`: first read lookup with the core 0 D$ id (`PF_DC_CAID` = `dpa_pkg::CacheIdWidth` bits, 2'b01 for CE_VEX one core) after
  the AR entered the cache: `s2_v_q && !s2_q.is_wr && s2_q.id == PF_DC_CAID`, miss = `!s2_hit`), `+loop +loopfw=`, `+wend=`, `+txbp=`, `PROF cfg:` line.
* Plusargs of the probes: `+dctrace[=] +dctrace_n=N` (D$ refill/flush event log), `+tagdbg[=lo,hi]` (D$ tag-array writes, flusher starts),
  `+flushtrace` (20 cycles around a spurious flusher walk), plus the older `+pfref +pfdbg`.
* RTL signals used (hw/reconic/compute/cache_subsystem/doc/uarch_cache_v2.md section 10): `cache_filter` `s2_v_q`, `s2_q.{is_wr,id}`, `s2_hit`, `s2_vdirty`, `s2_fill`, `rob_cnt`, `fills_out`, `wb_out`, `tag_ram_state`
  (FLUSHING = 2, FLUSH_DRAIN = 3), `invalid_valid`, `accept`, `s0_req.id` (the `cewait_` holder), and in `tb_dpa_lane.sv` the flat `tag_ram`; `dm_control` `alloc_state/s3_state/cmpl_state`, `packet_reader.inflight`, `VexRiscvU55` `dBus_cmd_*`,
  `dBusToAxi4Shared_pendingWrites_value`, `dataCache_1.stageB_flusher_*`, `dataCache_1.tagsWriteCmd_*`, core-side AXI buses of `vex_cd_wrapper`.

## Known limits

* Per-stage latency uses the order of the rings (the CE walks the ring in order, so the k-th VALID read belongs to slot (k-1) mod 128).
  In the saturated run one start-up packet can give an outlier in `min`/`max` of `lat_pw2ce`; avg and p99 are not affected.
* HBM model, not the HBM IP: latency is fixed (40) and ready is 100 %; real HBM refresh/bank effects are not modeled.
* Saturated offered load is 128 Gb/s per lane (512 b/cycle); the real 100 GbE port shared by all lanes is lower, and is never the limit here.
