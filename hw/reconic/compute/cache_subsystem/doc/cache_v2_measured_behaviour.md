# Lane cache v2: measured behaviour

Measured behaviour of the lane cache v2 (`uarch_cache_v2.md`, `uarch_cache_ways.md`) in the DPA lane, from the profiling runs in
`sim/dpa_profiling/` (bench, probes and metric definitions: `sim/dpa_profiling/README.md`). Findings are read from the counters
of the runs; where a mechanism is inferred and not traced in a waveform, it says so.

## 1. Source run

- Run: `sim/dpa_profiling/20261204_1628` (`profile.csv`, plots `ce_cycles_dark.svg` (mode 3), `ce_cycles_m0_dark.svg`, `ce_cycles_m1_dark.svg`).
- Cache config (`cache_cfg.txt`): `CACHE_SIZE=65536`, `CACHE_WAYS=4`, `CACHE_N_ROB=16`, `CACHE_N_MSHR=16`, `CACHE_INDEX_HASH=1`.
- Profile 2: loopback payload (`sw/dpa/payloads/descriptors_test`), saturated RX, L=128, EC=1, HBM model read latency 40 cycles,
  modes 0 / 1 / 3, sizes 64 / 128 / 256 / 1024 / 1500 B. Cycles are 4 ns (axis and CE core clocks both 250 MHz).

## 2. A hit waits behind an older miss (in-order completion)

`cache_exec` completes requests in ROB order (`cache_exec.sv:3`; by design, `uarch_cache_v2.md` Decisions: "responses to clients
in request order (a hit may wait behind an older miss)"). Measured consequence: the latency of a CE store that **hits** depends
on the misses of other clients (packet reader, PW) queued ahead of it, not on the store itself.

The CE's one DRAM store per packet (`tx_map[]`, `st_dram_n = 1`) is a hit in every run (`cfchk_D_wr_hit` 0.98-1.0) and never
waits at the cache input (`cewait_aw_*` = 0), yet its latency (`st_dram_lat`, AW handshake -> B at the core) follows the fills in
flight (`cfdepth_fills`):

| Runs | Packet reader reads in the lane cache | `cfdepth_fills` | `st_dram_lat` (cycles) |
|---|---|---|---|
| mode 0, all sizes | miss (the packet is only in HBM) | 0.26-3.1 | 62-68 |
| mode 1, 64 / 128 B | hit (the whole packet is header, written through the cache) | 0.05-0.31 | 37-40 |
| mode 1, 256 / 1024 / 1500 B | payload misses | 0.29-3.1 | 63-68 |
| mode 3, 64 / 128 / 256 B | hit | 0.05-0.10 | 37-38 |
| mode 3, 1500 B | capacity misses, dirty write-backs | 3.5 | 66 |
| mode 3, 1024 B | capacity misses, dirty write-backs | 2.7 | 129 |

So ~37 cycles is the CE store round trip with a quiet cache (CDC, crossbar, cache_mux, wrapper, cache pipeline), and +~28
cycles is the extra time an older fill (HBM latency 40) holds the ROB head.

## 3. How the cache latency reaches the CE core

The cache latency becomes CE core stalls through two mechanisms outside the cache (CE-side, recorded here because they decide
what the cache latency costs):

1. **Same-ID ordering in the CE crossbar.** The VexRiscv D$ issues every write with AXI ID 0 and the CE crossbar has
   `UniqueIds = '0` (`compute_engine_vex.sv:76`): the PULP demux holds an AW for another master port while writes with the same ID
   are open (`axi_demux_simple.sv:177`). The loopback payload stores `tx_map[]` (DRAM, lane cache) right before `dpa_tx_post`
   (desc_mem) (`descriptors_test/main.c:44-45`), so the TX-ring stores wait for the DRAM store's B: in every run
   `st_txring_lat` ≈ `st_dram_lat` + 12 (e.g. mode 0: 77 vs 66; mode 3 64 B: 49 vs 37). The desc_mux is not the cause (CE AW
   wait `dmux_ce_aww` ≈ 4 cycles per packet in every mode).
2. **No load while a store is pending.** The D$ AXI bridge (`dBusToAxi4Shared`, `hw/riscv-cores/hw/cores/vex/GenVexRiscvU55.scala`,
   same rule as upstream) issues no read while any write waits for its B. Stores do not stall the pipeline
   (`DataCache.scala:998-1001`), but the next load does: this wait is the `rdhaz` class of the CE cycle profile.

Inferred from the counters (store latencies, `rdhaz`, firmware store order), not traced in a waveform.

## 4. Effect on the CE cycle budget (Profile 2, L=128, saturated)

CE core cycles per packet (`ccls_*`); `ret` 47, `dunc` (uncached ring reads, 2 RX + 1 TX at ~24 cycles) 72-76 and `other` 11
are the same in every run; no D$/I$ refill, flush, store or fence stalls.

| Size | mode 0 `rdhaz` | mode 1 `rdhaz` | mode 3 `rdhaz` |
|---|---|---|---|
| 64 B | 87 | 61 | 58 |
| 128 B | 87 | 58 | 58 |
| 256 B | 87 | 87 | 59 |
| 1024 B | 83 | 84 | 150 |
| 1500 B | 89 | 89 | 87 |

`rdhaz` follows `st_txring_lat` (section 3): the lane cache's in-order completion costs the CE ~28 cycles per packet (~13 % of
~217) whenever the packet reader's reads miss, which is always in mode 0 and for packets with payload outside the cache in mode 1.

## 5. Options (not evaluated)

1. Firmware: no DRAM store in the per-packet path (derive the RX slot from the TX descriptor's buffer address instead of
   `tx_map[]`); expected `rdhaz` near the quiet-cache value in every mode (prediction, to be measured).
2. Separate AXI IDs for D$ writes to DRAM and to desc_mem (e.g. ID = address MSB): removes 3.1, not 3.2; touches the CE ID scheme
   (LSB dropped toward the uncore, 5-bit dev-mem ID space full).
3. D$ bridge: let a read pass pending writes to another region (care with read-after-write on the desc rings).
4. Lane cache: complete hits out of order (per-ID ordering only); largest change, changes the v2 ordering decision.
