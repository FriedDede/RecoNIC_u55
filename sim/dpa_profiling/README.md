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

Simulator: `-x auto` uses `hw/reconic/compute/dpa/tb/run_lane_tb_xcm.sh` (Xcelium) when it exists, else `run_lane_tb.sh` (Questa).
`-x questa|xcelium` forces one. Both take the same CLI. The probes compile on both (checked on both with the same stimulus).
The firmware is built once before any parallel job (`$OUT/build`, passed as `DPA_TB_BUILD`). The first job of each (L, EC) configuration
compiles it (phase A, configs in parallel), all other jobs reuse the compiled library (`-n`, phase B). The compiled library is stale
after a testbench edit: use a fresh output directory (or delete `$OUT/sim/cfg_*`).

Output (`$OUT`): `jobs.txt`, `logs/<job>.log` (console), `logs/<job>.simulate.log` (raw simulator log), `logs/<job>.meta`,
`sim/<run dirs>`, `profile.csv` (one row per run, every PROF value as a column + derived columns), `summary.txt` and the plots
(`*.png`, `*.svg`; `*_dark.*` are the dark-surface variants).

Plots: `throughput_gbps`, `throughput_mpps` (whole design and each subcomponent vs packet size: sustained = solid, ceiling = dashed, one marker
per L), `latency_e2e` (avg and p99, ns and cycles, unloaded and saturated), `latency_stages_ns` / `_cycles` (stacked per-stage average,
end-to-end p99 marked), `ce_cycles` (CE cycles per packet by cause), `p3_cycles`, `p3_refills`. One fixed color per component in all plots
(dataviz default palette: whole design blue, CE orange, packet writer aqua, lane cache yellow, HBM magenta, packet reader green, TX violet,
rx_router red).

## Test configuration

Profile 2 saturated point (`+win=0`): the TB sends back to back (1 beat/cycle = 128 Gb/s offered per lane) 850 packets; the RX ring
fills (128 entries plus the packet writer FIFOs) and the window is posts 150..450 of the CE, so the RX side is blocked (`rx_blk_fifo` ~ 1,
`rx_idle` = 0) during the whole window: steady state, ring backlog. TX ready is always 1 (except the TX back-pressure runs).
Unloaded point (`+win=1`): one packet in flight (latency without queueing). HBM model: fixed read latency 40 axis cycles (`+hbm_lat`), ready 100 %,
`+hbm_default` = the model's own random latency (rd 2 + 0..12, ready 60 %).
Profile 3: 200 packets, window = posts 40..140, coherence payload, L=64, mode 11, HBM latency 40. EC=0 runs use `+nocheck`
(with the cache bypassed the CE's narrow stores are not complete when the packet reader fetches the packet: TX data mismatch at small
sizes in the saturated run, see the report).

## Metrics (all in the steady-state window; "per pkt" = divided by the CE TX posts of the window; cycles are 4 ns)

| Line / CSV prefix | Meaning |
|---|---|
| `win_`, `rate_` | window length, TX packets/bytes, `tx_pps`, `tx_gbps` (TX bytes of the window), `ce_pps` (CE posts/s) |
| `ccls_` | CE core cycles per packet, one class per core cycle, priority order: `ret` instruction retires; `flush` D$ flush instruction stall; `rdhaz` a load/refill/poll waits in the dbus bridge for the B of older stores (VexRiscv `dBusToAxi4Shared_hazard`: no read while a write is pending); `dref` D$ refill in flight; `dunc` uncached (desc ring) read in flight; `iref` I$ refill in flight; `store` store command back-pressure; `fence` fence in execute stuck; `other` (branches, mul/div, flusher walk halting memory ops) |
| `unc_` | uncached desc reads per packet and latency (AR valid -> R last at the core): RX ring / TX ring |
| `st_` | stores per packet and latency AW handshake -> B at the core: TX ring, RX ring, DRAM (`pending[]` bitmap, stack), `tagpost` = the VALID tag store of the TX post |
| `ifetch_` | I$ refills per packet and latency |
| `cf_` | lane cache (`cache_filter`) busy = fraction of cycles with a request in either FSM (accept -> R last / B), split by owner (I$, D$, PW+PR) and read/write; `inval_cyc`, `flush_cyc` |
| `cfchk_` | cache decisions per packet (CHECK_TAG) by owner and read/write: hit / miss clean / miss dirty (= eviction) |
| `cfocc_` | state occupancy of the read / write FSM (fraction of window cycles) |
| `cewait_` | cycles a CE request waits at the cache input (`axim_ce_to_cache`) per packet, by what holds the filter (idle, PW/PR, CE, invalidation) |
| `hbm_` | hbm_mux master side: AR/AW/W/R/B beats and stall cycles per window cycle (1.0 = one beat every cycle) |
| `dmux_` | desc_mux slave ports (CE, host, PW, PR): grants per packet and wait cycles per packet (`valid && !ready`), desc_mem busy |
| `prhist`, `pr_*` | packet_reader in-flight histogram (0..32), average, max |
| `dmctl_` | dm_control: `alloc_*` stage 1 (descriptor allocation; `alloc_poll` = waiting for a FREE entry), `s3_*` stage 2/3 command + stream (`s3_idle`), `cmpl_*` completion; fractions of window cycles |
| `rxtx_` | RX input beats / blocked (`rx_blk_fifo`: packet FIFO full, `rx_blk_md`: metadata not ready) / idle; TX beats / stalls |
| `lat_e2e` | ns, lane first beat accepted -> first TX beat (min/avg/p99/max); `lat_off` from the first beat presented by the TB |
| `lat_rx2pw`, `lat_pw2ce`, `lat_ce`, `lat_post2pr`, `lat_pr2tx` | stage split: accept -> PW writes VALID; VALID -> CE reads it (ring poll lap); CE sees VALID -> TX post; TX post -> PR fetches the VALID TX entry; PR fetch -> first TX beat |
| `dcwhy_` | Profile 3 D$ refills per packet by class (stack / globals / packet) and reason (cold, evicted, flushed, store_absent), flush ops, spurious walks |
| derived (CSV) | `util_<comp>` busy fraction (pw = max of alloc/stream/completion busy; cache = cf busy; hbm = max beat rate of AR/AW/W/R; pr = fraction of cycles with a packet in flight; tx = TX beat rate; ce = 1 by construction), `ceil_*_<comp>` = sustained rate / util (busy-limited ceiling), `max_downstream_*` |

Ceilings are estimates (rate / busy fraction): a component at 0.99 busy is the limiter; one at 0.3 has about 3x headroom if nothing else changed.
The CE has no idle time in the saturated runs (ceiling = its rate); `rx_router` is not instantiated in the lane bench (it lives in
`dpa_wrapper`), so it has no probe and no curve.

## Probe locations (`hw/reconic/compute/dpa/tb/`)

* `tb_dpa_lane_prof.svh` (new, included at the end of the probe section of `tb_dpa_lane_perf.svh`:215):
  D$ shadow model `:18-66` (refill reason), flusher accounting / trace `:67-155`, CE core cycle classes `:156-248`
  (`class of this core cycle` `:231`), store latency `:221`, cache_filter probes `:297` (`PF_CF` define `:14`), hbm_mux `:321`, packet_reader
  and dm_control histograms `:329-330`, desc_mux per port `:340`, per-packet latency stages `:348-395`, report task `:405`.
* `tb_dpa_lane_perf.svh`: window control (CE TX post counter), `+loop +loopfw=`, `+wend=`, `+txbp=` (lines ~263-297), `PROF cfg:` line.
* Plusargs of the probes: `+dctrace[=] +dctrace_n=N` (D$ refill/flush event log), `+tagdbg[=lo,hi]` (D$ tag-array writes, flusher starts),
  `+flushtrace` (20 cycles around a spurious flusher walk), plus the older `+pfref +pfdbg`.
* RTL signals used: `cache_filter` `r_state/w_state/r_latched_id/w_latched_id/read_is_hit/write_is_hit/tag_rdata/tag_ram_state` (TAG_WAIT = 8 is
  state 8), `dm_control` `alloc_state/s3_state/cmpl_state`, `packet_reader.inflight`, `VexRiscvU55` `dBus_cmd_*`,
  `dBusToAxi4Shared_pendingWrites_value`, `dataCache_1.stageB_flusher_*`, `dataCache_1.tagsWriteCmd_*`, core-side AXI buses of `vex_cd_wrapper`.

## Known limits

* Per-stage latency uses the order of the rings (the CE walks the ring in order, so the k-th VALID read belongs to slot (k-1) mod 128).
  In the saturated run one start-up packet can give an outlier in `min`/`max` of `lat_pw2ce`; avg and p99 are not affected.
* HBM model, not the HBM IP: latency is fixed (40) and ready is 100 %; real HBM refresh/bank effects are not modeled.
* Saturated offered load is 128 Gb/s per lane (512 b/cycle); the real 100 GbE port shared by all lanes is lower, and is never the limit here.
