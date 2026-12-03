# kvs_dma block testbench: test plan (V1)

Spec: `../doc/spec.md` (F/P/I/A items), `../doc/uarch.md` §7, §10, §11, §14 (errata, authoritative).
The testbench was written from the spec, not from the RTL.

## Files

| File | Content |
|---|---|
| `kvs_dma_tb.sv` | Top: DUT, drivers, monitors, scoreboard, coverage, tests, watchdog, verdict |
| `kvs_dma_axi_slave.sv` | AXI4 slave with byte-addressed sparse reference memory, random ready/latency/gaps, error injection, AR/AW/W checks, outstanding counters; W may arrive before its AW handshake (queued, paired in order); optional `aw_waits_w` mode |
| `run_tb.sh` | Questa compile/elaborate/run; `-t test -s seed -g NAME=VAL -o dir -p +plusarg -w (waves) -c (coverage) -l (lint)` |

```
run_tb.sh -t all -s 1 -o <dir>                                  # full regression, default parameters
run_tb.sh -t multi -s 7 -o <dir>                                # one test, one seed
run_tb.sh -t all -s 3 -g MAX_OUTSTANDING_RD=4 -g MAX_OUTSTANDING_WR=32 -g MAX_BURST=16 -g RD_AR_CREDIT=1 -o <dir>
```

Verdict: the last testbench line is `TEST PASSED` or `TEST FAILED (<n> errors)`. `run_tb.sh` exits 0 only
when the verdict is PASSED and the log has no other Questa `** Error`/`** Fatal` (DUT assertions), except the
expected `unaligned SADDR` `$error`s of the `fields` test (A13).

## Testbench structure

- **Drivers** (valid held until the handshake, payload stable): read/write command drivers with random gaps;
  write-stream source (queued at command generation, so data is offered before the command is accepted);
  read-stream and both status sinks with random `tready` plus random long stalls (16..400 cycles), or forced low.
- **AXI slave** (`kvs_dma_axi_slave`): random `arready/awready/wready`, AR->first R and AW->B latency
  (configurable, up to 300 cycles), R-beat gaps, slave-side acceptance limit (1..64 bursts), SLVERR/DECERR per
  burst (on one random beat of a read burst), EXOKAY on non-error beats, `hold_r`/`hold_b`.
  W beats are accepted before their AW handshake (AXI4 A3.3.1) and paired with the AWs in order; check:
  a W burst never starts before AWVALID of its burst has been presented (same cycle allowed).
  `aw_waits_w` (plusarg `+aw_waits_w` for every test, or the `awwait` test): AWREADY for a burst only after
  the first W beat of that burst, a legal slave that deadlocks a master holding W until the AW handshake. Unwritten memory
  reads as a pattern of the address.
- **Scoreboard** (one monitor process, in a fixed order each cycle, so "before" checks are strict):
  - command handshakes are matched to the generated commands in order (F1);
  - AR/AW: exact expected burst sequence per command (address, len) from uarch §4/§14 R1;
  - R/B: mapped to commands by beat/burst counts; SLVERR/DECERR accumulated per command;
  - read stream: per beat data (bytes with `tkeep`), `tkeep`, `tlast` vs. the reference memory;
  - statuses: in order, expected `{OKAY,SLVERR,DECERR,INTERR,TAG}`, `tkeep=1`, `tlast=1`;
  - writes: `wstrb` and `wdata` per W beat; at the write status, the memory window
    [base-64, base+64*beats+64) is compared with (stream data | pre-write snapshot), i.e. canary bytes before
    SADDR, beyond BTT and in the next beat (F9).
- **Hazards**: random tests share a small address region; a read is generated only when no in-flight write
  window overlaps it, a write only when nothing in flight overlaps it. Reads issued after a write's status
  therefore must return the written data (read-after-write), and writes after a read's status may overwrite it.
- **Protocol assertions** (TB side, every cycle): I7 (valid held until ready, payload stable) on AR, AW, W,
  read stream and both statuses; no X on valid/ready outputs; F17 outputs low during and right after reset.

## Spec item -> test -> check

| Item | Test(s) | Check |
|---|---|---|
| F1 command once, tready | all | each command hs matched to the next generated command, word compared; every command produces exactly one status; `sts_stall` sees `tready` low only with the queues full |
| F2 field decode | `fields` | TYPE=0, DSA, DRR, bits [79:70] set: same data/status as a plain command; all 16 tags both directions |
| F3 burst split | all, `maxburst`, `multi` | slave: len+1 <= MAX_BURST, no 4 KB crossing, 64B aligned, size 6, INCR, id 0, cache 0011, prot 0, user 0; TB: exact burst address/len sequence, contiguous, covering ceil(BTT/64) beats |
| F4 read stream | all | per beat data/tkeep/tlast vs reference memory, command order, ceil(BTT/64) beats |
| F5 tlast not before last R | all, `latency` | each stream beat's global index < R beats received in earlier cycles; rlast->tlast measured |
| F6 read status | all, `errors`, `btt0`, `fields` | expected status word per command, in order; A9: status hs strictly after the command's last stream beat |
| F7 read errors | `errors` | data/tkeep/tlast still checked on error bursts; SLVERR/DECERR OR over beats; 100% and 0% error directed + 25% random |
| F8 write data | all | wstrb/wdata per W beat; memory window compare at the status |
| F9 wstrb / canaries | all, `single`, `maxburst` | last-beat wstrb = mask(BTT%64); canary bytes after BTT and in the following beat unchanged |
| F10 write status after all B | all, `maxburst`, `multi` | at the status hs, all B of the command already counted (strictly earlier cycle) |
| F11 / P1 read outstanding | `outstanding`, all | slave errors on AR with MAX_OUTSTANDING_RD already outstanding; slow slave (latency 200..300) must reach exactly the limit (1-beat and 2-burst commands; credit mode: min(limit, credits)) |
| F12 / P2 write outstanding | `outstanding`, all | same for AW/B |
| F13 rready / read FIFO | `rd_stall`, all random | every cycle: `rready` low => R beats - stream beats >= RD_FIFO_DEPTH - pending nulls; stream stalled 3000 cycles: exactly RD_FIFO_DEPTH R beats taken and `rready` seen low; nothing lost after release. Credit mode: `rready` never low |
| F14 independence | `indep` | write side stalled (B held, status tready 0, a write with no data) for 10000 cycles while 30 reads complete; mirror: stream+status stalled and R held while 30 writes complete |
| F15 write data only for accepted commands | all | each taken stream beat belongs to an already accepted command; data offered early by the source |
| F16 status stream | `sts_stall`, all random | status tready forced low 2000 cycles: command intake stops, no status lost, tkeep/tlast = 1, I7 stability |
| F17 reset | `reset`, every test start | outputs (valids, cmd/stream treadys, rready, bready) low from the 2nd reset cycle (§14 R8) until 1 cycle after release; reset with read data and both statuses held in the DUT (AXI idle, A16), 2-cycle reset, then 300 idle cycles: no stale beat/status/AR/AW; traffic after |
| F18 BTT=0 | `btt0`, random 2-20% | no AR/AW/beat, status 0x10\|tag in order, first after reset, back to back, interleaved |
| F19 length mismatch | `mismatch` | early tlast (k<N): beats k..N wstrb 0, memory unchanged there, INTERR, next command's data from the next beat; missing tlast: N beats written, extras dropped through tlast, INTERR; random 30% mix |
| F20 TYPE/DSA/DRR/EOF/unaligned | `fields` | EOF=0 read: no tlast; EOF=0 write without tlast: no INTERR (D-U4); EOF=0 with early tlast: INTERR; unaligned SADDR: data from SADDR&~63, INTERR, DUT `$error` expected |
| A10 EXOKAY | `errors`, random | EXOKAY beats/B give OKAY status |
| A16 | all | TB resets only with the AXI side idle; an unexpected DUT A16 `$error` fails the run |
| P3 rready high | `perf` | ideal slave, 63 x 1 KB reads: `rready` never low |
| P4 read stream rate | `perf` | 1008 beats back to back: >= 0.98 beat/cycle (reported exactly) |
| P5 W rate | `perf` | 1008 W beats: >= 0.98 beat/cycle |
| P6 command rate | `perf` | 200 single-beat commands per direction: command, AR, AW >= 0.98/cycle |
| P9 latency | `latency` | cmd hs -> AR/AW <= 4 (uarch 3), rlast hs -> tlast <= 4 (uarch 2); reported vs uarch, plus tlast->status and B->status |
| I1 port list | compile | DUT connected by name to the prefilter_bd_wrapper list |
| I6 constants | all | slave checks size/burst/id/cache/prot/user on every AR/AW |
| I7 | all | TB stability assertions on all DUT output channels |
| AXI4 A3.3.1 (W not held for AWREADY) | `awwait`, `+aw_waits_w` | slave accepts AW only after the burst's first W beat; a DMA that waits for the AW handshake hangs and `wait_idle` ends the run with `timeout: not idle ... (hang)` |
| W never before AWVALID | all | slave check on every W burst start |
| I8 parameters | non-default run | `-g MAX_OUTSTANDING_RD=4 -g MAX_OUTSTANDING_WR=32 -g MAX_BURST=16 -g RD_AR_CREDIT=1` |

P9 is measured from the command handshake to the first cycle of the AR/AW presentation (valid rising),
as uarch §10 defines it. `latency`, `perf` and `outstanding` always use a slave that accepts AW without
waiting for W (ideal-slave measurements), also under `+aw_waits_w`.

P3-P6 thresholds are enforced when both MAX_OUTSTANDING_* >= 16 (default `+perf_enforce`); with smaller
limits the rates are reported only, since a small outstanding count cannot cover the round trip.

Not covered here: I7 "valid does not depend combinationally on ready" (structural; review/lint item),
P7/P8 (synthesis, system sweeps: V3/V5), V2 (DataMover differential test).

## Tests

| Test | Kind | Content |
|---|---|---|
| `latency` | directed | P9 on an idle DUT, BTT 64/1024/4096 |
| `smoke` | directed | 10 writes, read back |
| `fields` | directed | F2/F20/A13, tags, EOF=0, unaligned, top of the 34-bit space |
| `btt0` | directed + random | F18 |
| `single` | directed + random | every BTT 1..64 both directions back to back, read-back, then random 1..64 B |
| `maxburst` | directed | BTT in {L-1, L, L+1, 2L, 2L+64, 64, 4095, 4096, 4097} (L = 64*MAX_BURST) x beat offsets {0, 1, MAX_BURST-1, 62, 63, 64-MAX_BURST/2}, ideal and random slave |
| `kvs` | random | 1 KB aligned, BTT 8..1024 step 8, 64 KB region, latency up to 300 |
| `multi` | random | BTT 1..12288 incl. near-MAX_BURST multiples, 4 KB-boundary placement, 2% nulls |
| `mismatch` | directed + random | F19 |
| `errors` | directed + random | F7/A10 |
| `rd_stall` | directed + random | F13 |
| `sts_stall` | directed + random | F16 |
| `indep` | directed | F14 |
| `outstanding` | directed | F11/F12/P1/P2 |
| `perf` | directed | P3-P6 |
| `reset` | directed + random | F17 |
| `awwait` | directed + random | slave in `aw_waits_w` mode: 8 directed writes, then kvs and multi (with 10% length mismatches) traffic |
| `all` | | every test above in sequence, with a reset before each |

Random settings per test come from the seed: ready 100/70/30%, latency ranges, R gaps, slave limits 1..4 or 64,
sink stalls, command and stream gaps. `+n=<n>` sets the commands per direction (default 300).

## Coverage (functional, printed at the end)

- `cg_cmd`: direction x BTT class (0, 1-63, 64, 65-127, 128-1023, 1024, 1025-4095, 4096, >4096), BTT%64 (0, 1, mid, 63), bursts per command (0, 1, 2, >2), 4 KB crossing, unaligned, EOF, write mode.
- `cg_burst`: direction x len (1, mid, MAX_BURST), first burst.
- `cg_resp`: direction x OKAY/EXOKAY/SLVERR/DECERR.
- `cg_cycle`: rready low, stream stall, command backpressure both directions, s2mm wait, outstanding 0/some/max both directions, status stalls.
