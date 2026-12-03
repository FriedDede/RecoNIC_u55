# kvs_dma: RTL replacement for the AXI DataMover (prefilter_bd_wrapper)

Status: spec, approved items marked CONFIRMED (user), defaults marked ASSUMED (lead, accepted from spec-analyst; the user reviews them before RTL).

## Motivation

Each DM port uses an `axi_datamover` (`memory_interface/prefilter.tcl`) that keeps at most ~3 reads (`C_MM2S_ADDR_PIPE_DEPTH=3`) and 4 writes outstanding. With HBM latency (SmartConnect 250->450 MHz, RAMA, HBM) this limits read throughput. `kvs_dma` is a drop-in RTL replacement with a parametric number of outstanding reads and writes.

## Context (existing design, ground truth)

- Instance: `kvs_subsystem_mt.sv:986-1060` (`prefilter_bd_wrapper i_pf`, one per DM, `axis_aclk` 250 MHz, `rstn`).
- Port list: `prefilter_bd_wrapper.v:75-135` (generated in `build/kvs_onic_cache/.../prefilter_bd/hdl/`).
- Command: `engine_pkg.sv:234` `build_dm_cmd`: `{RSVD[73:70]=0, TAG[69:66]=0, SADDR[31+W:32] (W = MEM_ADDR_WIDTH: 34 on U55C, 36 on U280; shown for 34: [65:32]), DRR[31]=0, EOF[30]=1, DSA[29:24]=0, TYPE[23]=1, BTT[22:0]}`, zero-extended to 80 bits. Address is 1 KB aligned, BTT 8..1024.
- Engine use of the DM (`kvs_engine.sv`):
  - read retire on read-stream `tlast` handshake (`:1171-1174`); one `tlast` per command, command order; `tready` only high while the read FSM expects data.
  - read-stream `tkeep` forwarded to the response payload (`:1156,1498`); the DataMover masks the last beat to BTT%64.
  - S2MM status `tvalid` = "write landed" (`:1361,1387`), one single-cycle status per command, command order, after BRESP. Same-key read-after-write ordering depends on it.
  - status `tdata[7]` OKAY and `[7:4]` captured for debug (`:1729-1752`); MM2S status is debug only. Status `tready` tied 1 (`kvs_subsystem_mt.sv:469-472`).
  - write stream: exactly ceil(BTT/64) beats, last-beat `tkeep` masked, `tlast` on last beat (`:1209-1263`).
  - engine in-flight caps: 16 reads + 16 writes per DM (`engine_pkg.sv:22-23,41`), read retire >= 3 cycles per read.
- AXI path: DM port -> SmartConnect (1 SI/1 MI) -> RAMA -> HBM SAXI; port declares ID 4 bit, 64 outstanding R/W, burst 64, 1 thread (`hbm_multichannel.tcl:361-391`).

## Settled decisions

| ID | Decision | By |
|---|---|---|
| A1 | General BTT: split into INCR bursts of <= MAX_BURST beats and at 4 KB boundaries. Addresses 64B-aligned (no DRE). | CONFIRMED |
| A2 | Hybrid read: AR issued when arready and tracking has room (not gated on FIFO room). R data into a read-data FIFO of parametric depth (default 64 beats = 4 KB); rready low only when that FIFO is full. | CONFIRMED |
| A3 | Compile-time select, same port list as prefilter_bd_wrapper; files in `memory_interface/dma/`; added to build and kvs_mt_tb compile list (hand edit of exported `compile.do`). | CONFIRMED |
| A4 | Docs in `memory_interface/dma/doc/`. | CONFIRMED |
| A5 | Separate MAX_OUTSTANDING_RD / MAX_OUTSTANDING_WR, default 16. | CONFIRMED |
| A6 | Single fixed AXI ID (0) per direction, in-order responses, no reorder buffer. | CONFIRMED |
| A7 | Select: `kvs_pkg` localparam `USE_RTL_DMA`, overridable with `` `KVS_USE_RTL_DMA `` (valued, like `KVS_NUM_DMS`); default 0 until verified, **1 since 2026-11-24 (CONFIRMED by the user after verification)**. `prefilter_bd` stays in the build. | ASSUMED, then CONFIRMED |
| A8 | Connect `M00_AXI_1_arid/awid` in `kvs_subsystem_mt` for both instances (today undriven -> X in sim). | ASSUMED |
| A9 | Read status produced when the command's `tlast` beat leaves the read stream (never ahead of data). | ASSUMED |
| A10 | AXI SLVERR/DECERR: reported in status, DMA keeps running (no halt). EXOKAY = OKAY. | ASSUMED |
| A11 | BTT=0: no AXI transaction, no stream beat, status INTERR (0x10\|tag), keep running. | ASSUMED |
| A12 | wstrb from BTT (not tkeep). Write length mismatch: early tlast -> remaining beats written with wstrb=0; missing tlast -> extra beats dropped through tlast; INTERR; keep running. | ASSUMED |
| A13 | TYPE=0 treated as INCR; DSA/DRR ignored; EOF=0 -> no tlast on that command; unaligned SADDR -> low 6 bits forced 0, INTERR, sim `$error`. | ASSUMED |
| A14 | MAX_BURST default 64 beats (as the DataMover, = DM port max). | ASSUMED |
| A15 | No numeric throughput target: no regression vs DataMover at any size/mode, report the gain. Engine stays unchanged (its 16-deep caps limit the gain; raising them is a separate task). | ASSUMED |
| A16 | Reset: global, with the AXI side idle; sim `$error` if reset falls with transactions outstanding. | ASSUMED |
| A17 | No new vendor libraries (common_cells not in repo): own RTL + XPM; block TB uses `axi_sim_mem`-style model written in the TB. | ASSUMED |

## Functional

| ID | Requirement | Acceptance |
|---|---|---|
| F1 | Command accepted only on `tvalid && tready`, executed exactly once. `tready` low only while that direction's command queue is full. | Block TB scoreboard with random gaps/backpressure. |
| F2 | Decode BTT[22:0], TYPE[23], DSA[29:24], EOF[30], DRR[31], SADDR[31+W:32], TAG[35+W:32+W] (W = MEM_ADDR_WIDTH; U55C [65:32], [69:66]); ignore the bits above TAG. | Directed field test. |
| F3 | Split into INCR bursts, len+1 <= MAX_BURST, no 4 KB crossing, contiguous, address order, covering [SADDR, SADDR+ceil(BTT/64)*64). | Assertions on every AR/AW; random BTT 1..12 KB incl. 4 KB crossings. |
| F4 | Read stream: ceil(BTT/64) beats per command, command order, memory data; tkeep all ones except last beat = (1<<(BTT%64))-1 (all ones if 0); tlast on the command's last beat when EOF=1. | Scoreboard vs reference memory. |
| F5 | The command's last stream beat never leaves before its last R beat is received. | Assertion. |
| F6 | Read status: one 8-bit word per command, command order: [3:0] TAG, [4] INTERR, [5] DECERR, [6] SLVERR, [7] OKAY (=1 iff no error). Timing per A9. | Directed tests incl. error injection. |
| F7 | Read with AXI errors still delivers exactly ceil(BTT/64) beats with correct tlast. | Error-injection test. |
| F8 | Write: takes ceil(BTT/64) beats from the write stream in command order, written to the F3 bursts, wlast on each burst's last beat. | Reference memory compare. |
| F9 | wstrb all ones except the command's last beat, masked to BTT%64 bytes; bytes beyond BTT never written. | Canary bytes after BTT end. |
| F10 | Write status: one word per command, command order, same format, issued only after the B of every burst of that command. | Assertion + multi-burst test. |
| F11 | Read burst outstanding from AR handshake to rlast handshake; <= MAX_OUTSTANDING_RD; AR issued whenever pending and below limit (A2). | Assertion; slow slave test reaches the limit. |
| F12 | Write burst outstanding from AW handshake to B handshake; <= MAX_OUTSTANDING_WR. | Same, writes. |
| F13 | rready low only while the read-data FIFO is full. | Assertion; long m_axis stall, no loss. |
| F14 | Reads and writes independent: a stalled write (no data, no B, status not taken) never blocks reads, and vice versa. | Directed test. |
| F15 | Write data accepted only for an accepted command (`s_axis_dm_s2mm_tready=0` with no command). | Directed test. |
| F16 | Status outputs: AXI-Stream compliant, held until tready, tkeep=1, tlast=1; never dropped. | Random status tready. |
| F17 | Reset: valids and command treadys low during reset; all queues empty after. | Reset test. |
| F18 | BTT=0 per A11. | Directed. |
| F19 | Write length mismatch per A12. | Directed. |
| F20 | TYPE/DSA/DRR/EOF/unaligned per A13. | Directed. |

## Performance

| ID | Requirement | Acceptance |
|---|---|---|
| P1 | MAX_OUTSTANDING_RD parameter, default 16. | F11 test at 16 and 4/32. |
| P2 | MAX_OUTSTANDING_WR parameter, default 16. | F12 test at 16 and 4/32. |
| P3 | R: one beat accepted per cycle while the read FIFO is not full. | Ideal slave: rready stays high. |
| P4 | Read stream: one beat per cycle when data is available and tready=1, no bubbles at burst/command boundaries. | Back-to-back 16-beat commands: 1000 beats in <= 1000 + fill latency cycles. |
| P5 | Write: one W beat per cycle when data, wready and credits are available, no bubble between bursts/commands. | >= 0.98 beat/cycle over 1000 beats, ideal slave. |
| P6 | Command acceptance 1 per cycle per direction; AR/AW issue up to 1 burst per cycle. | 1-beat commands back to back. |
| P7 | Timing closure at 250 MHz on xcu55c-fsvh2892-2L-e. | OOC synthesis (and place/route if approved), WNS >= 0 at 4.0 ns. |
| P8 | In system: saturation throughput >= DataMover at every size in read/write/mixed (A15). | `sweep_sizes.sh` both builds, `compare_sweeps.py`. |
| P9 | Added latency <= 4 cycles: command -> first AR/AW, last R -> tlast out (tready=1). | Block TB measurement. |

## Interface

| ID | Requirement |
|---|---|
| I1 | Exactly the `prefilter_bd_wrapper` port list (names, widths, directions), including `M00_AXI_1_*`, `axi_clk`, `axi_resetn`. Extra outputs `M00_AXI_1_arid/awid` (4 bit) allowed only if the wrapper has them (it does, `prefilter_bd_wrapper.v:78,88`). |
| I2 | One clock `axi_clk` (250 MHz), synchronous active-low `axi_resetn`, no CDC. |
| I3 | Commands `s_axis_dm_{mm2s,s2mm}_cmd`: 80-bit tdata, tvalid/tready. |
| I4 | Streams `m_axis_dm_mm2s`, `s_axis_dm_s2mm`: 512b tdata, 64b tkeep, tlast, tvalid/tready. |
| I5 | Status `m_axis_dm_{mm2s,s2mm}_status`: 8b tdata, 1b tkeep, tlast, tvalid/tready. |
| I6 | AXI4 master: `kvs_pkg::MEM_ADDR_WIDTH` addr (34 b U55C, 36 b U280), 512b data, len 8b, size 3'b110, burst INCR, id 0, user 0, cache 4'b0011, prot 0; no rid/bid inputs. |
| I7 | valid never combinationally depends on ready; payload stable while valid && !ready. |
| I8 | Parameters: MAX_OUTSTANDING_RD (16), MAX_OUTSTANDING_WR (16), RD_FIFO_DEPTH beats (64), MAX_BURST beats (64), command queue depths; elaboration checks (MAX_BURST <= 64, outstanding <= 64 per C4, power of two where needed). |
| I9 | Selection per A7. |

## Constraints

| ID | Requirement |
|---|---|
| C1 | No change to kvs_engine, replication_subsystem_mt or command/status semantics. In kvs_subsystem_mt: instance select + ID wiring (A8). |
| C2 | Files in `memory_interface/dma/`, docs in `dma/doc/`. |
| C3 | Build: add `memory_interface/dma` to `kvs_subsystem/build.tcl:3` sub_dir list. Sim: add files to `kvs_mt_tb/questa/compile.do` user block (packages first). |
| C4 | MAX_OUTSTANDING_* <= 64 (DM port declaration). |
| C5 | Single ID, in order (A6). |
| C6 | No DRE (A1). |
| C7 | Vivado 2024.2 synthesizable, systemverilog skill rules (except I1 port names), XPM memories. |
| C8 | Resources: report per instance vs DataMover (`vivado_tools/utilization.sh`), no hard cap. |
| C9 | With USE_RTL_DMA=0 build and sim are unchanged (apart from A8 ID wiring). |

## Verification

| ID | Deliverable | Covers |
|---|---|---|
| V1 | Block TB (`dma/tb/`): AXI slave model with reference memory, random ready/latency (0..300), R gaps, error injection; random stream/status backpressure; random BTT incl. 4 KB crossings; assertions I7, F5, F10, F11-F13; single PASS/FAIL line; watchdog. | F1-F20, P1-P6, P9 |
| V2 | Differential test vs the DataMover sim model (`axi_datamover_v5_1_35`): same commands/data/latency, compare streams, status, memory. | F4, F6, F9, F10 vs DataMover |
| V3 | Lint, `synth_design -rtl`, OOC synthesis at 4.0 ns. | C7, C8, P7 |
| V4 | kvs_mt_tb regression with USE_RTL_DMA=1: read/write/mixed, several seeds, sizes <= 64 B and 1024 B; evaluator + DBG CHECK pass, no engine $error. Same with 0. | I1, I9, C1, C9 |
| V5 | Saturation sweeps both builds, compare. | P8 |
| V6 | KVS_NUM_DMS 1 and 4 in V4. | I1 |

## Known issues found (not fixed in this task)

- `kvs_engine.sv:978-979,1062-1063`: the command is recorded on `tvalid && tready && !s3_fifo_full`; a handshake while the s3 FIFO is full would issue the command twice. Latent (ring depth = FIFO depth). A DMA that accepts commands faster does not change this, but it is an AXI-Stream rule violation in the engine.
- `M00_AXI_1_aruser/awuser` (4 bit) connect to `user_t` with UserWidth=0 in `kvs_subsystem_mt` (width mismatch, harmless).
