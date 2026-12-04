# Microarchitecture: packet reader, packet writer changes, kvs_dma_axi glue

Status: DRAFT 4 (user decisions applied: BUSY dropped on TX, alignment = cache line, parametric line size with default 64 B, bad RX entry skipped), from `spec.md` rev 4. Covers F7, F7b, F8, F13, I1, I2, I3, I8, I9, I10, D8, D9, D10, D14, D15, D18, D19 and the `metadata_ready` export of F2. Cache line size `CACHE_LINE_BYTES = cache_ss_pkg::CACHE_BLOCK_SIZE` (default becomes 64 B, to be swept later): nothing in this document is hard-coded to 64 or 128; `L` below means `CACHE_LINE_BYTES`.
Out of scope here: input/output routers, lane/wrapper interconnect, bootrom (other agent).
Labels (RULES §3): SPEC = from spec.md, ASSUMED = my choice (collected in §9), CONFIRMED = none yet.
Line numbers refer to the working tree of 2026-12-03 (`dm_control.sv`, `dma_packet_writer.sv` are modified-but-uncommitted there). Existing behaviour not listed as changed stays.

Clock: everything is `axis_aclk` (250 MHz). Resets: see §6.

---------------------------------------------------------------------------------------------------

## 1. Overview

| Block | File | Change |
|---|---|---|
| `packet_reader` (PR) | `packet_writer/packet_reader.sv` (new) | §2: walks the TX ring, one MM2S command per packet, streams it out (F8) |
| `dm_control` | `packet_writer/dm_control.sv` | §3: RING_BASE, VALID len, address checks, back-off, metadata FIFO 256, mode-01 payload invalidation, tag layout (F7, F7b, D14, D15, D18, D19) |
| `dma_packet_writer` | `packet_writer/dma_packet_writer.sv` | §4: two `kvs_dma` instead of `dpa_iconn`, AXI-L ports removed, MM2S exported, ACK sunk (I1, D8, D9, I9, I10, F13) |
| `kvs_dma_axi` | `packet_writer/kvs_dma_axi.sv` (new) | §5: `kvs_dma` + AXI_BUS conversion (I3, I8) |
| `kvs_pkg` | `dma/kvs_pkg.sv` (new) | §5.4: `MEM_ADDR_WIDTH = 32` (I2, D10) |

---------------------------------------------------------------------------------------------------

## 2. (A) packet_reader

Rev 2 of this section (CONFIRMED by the user: multiple descriptors / MM2S commands in flight, up to `MAX_INFLIGHT` = 32). The single-in-flight FSM of rev 1 is replaced by three cooperating pipelines: **fetch** (descriptor reads + command issue), **complete** (in-order status handling and descriptor write-back), and the TX pass-through.

### 2.1 Facts the design relies on (checked in the RTL)

`kvs_dma` (cache instance):
- Command word (PG022): BTT = `d[22:0]`, EOF = `d[30]`, SADDR = `d[32 +: W]`, TAG = `d[32+W +: 4]`, W = `kvs_pkg::MEM_ADDR_WIDTH` (`kvs_dma_pkg.sv:129,139`).
- MM2S `tkeep` is already trimmed on the command's last beat (`kvs_dma_rd.sv:286`, `kvs_dma_pkg.sv:156-162`), so the PR does no trimming. `tlast` is on the last beat of each command (`beat_ent.tlast = eoc && th.eof`), also when R errors occur (errors only affect the status, uarch.md §5.5).
- One AXI ID, in-order: data and status words return in command order (A6). Status `tvalid` comes 1 cycle after the handshake of the command's last data beat (A9).
- Capacity relevant for 32 commands: command queue `RD_CMD_Q_DEPTH` (power of two, `kvs_dma.sv:202`) must be >= 32; the AR tracking FIFO depth is `2**clog2(MAX_OUTSTANDING_RD)` and counts **AXI bursts** (`kvs_dma_rd.sv:48-49`), not commands; the status queue reserves one slot per accepted command and accepts commands only while `reserved + occupied < STS_DEPTH` (`kvs_dma_sts_q.sv:48,57`). The PR takes every status immediately, so `STS_DEPTH = 64` leaves margin for 32 commands. The read data FIFO is `RD_FIFO_DEPTH` = 64 beats; when full `rready` drops and TX back-pressure propagates to the cache (legal, no deadlock).
- No DRE: SADDR[5:0] != 0 gives INTERR; BTT = 0 gives no transaction and INTERR. Both are excluded by the PR checks.
- The splitter window is aligned to `MAX_BURST` beats (`kvs_dma_pkg.sv:142`). `MAX_BURST = 1` is legal (`kvs_dma.sv:196`, `kvs_dma_splitter.sv:134`: power of two 1..64; `decode_cmd` cap = 1 - (saddr[11:6] & 0) = 1, `kvs_dma_pkg.sv:142`).

Cache (`cache_filter.sv`):
- A new AR is accepted only when `r_state == IDLE` (`:406`, `:382`); the read FSM goes `IDLE -> CHECK_TAG -> (hit) ACCESS_CACHE -> WAIT_CACHE -> IDLE` and leaves WAIT_CACHE on the burst's `rlast` (`:439-441`); on a miss it also runs `FETCH_PAGE/WAIT_MEM` (and `EVICT_OLD_PAGE` if dirty) first. **Reads through the cache serialize: one burst at a time**, so more MM2S commands in flight overlap descriptor/command/status latency but not cache fills (see §2.7). Read and write FSMs are symmetric (`:406`, `:530`: each accepts only if the other is IDLE), so when both go idle both can start; a read stalled by TX back-pressure holds the cache (the F11 note, stall not deadlock).

Descriptor path:
- `desc_mux` is `axi_mux_intf` with `MAX_W_TRANS = 1` (`dpa_lane.sv:243`). In `axi_mux.sv` `MaxWTrans` only sizes the write-select FIFO (`:46,319`); there is **no read-outstanding parameter**: ARs pass through the AR spill register and R is routed back by ID prefix. `desc_mem` is `rtl_bram` behind `axi_to_mem_intf` (`BUF_DEPTH 1`, 1-cycle BRAM latency, `cache_bram.sv:36-61`), a generic burst-capable converter. So INCR read bursts of 8-byte beats are supported by construction; this has not been simulated here (T3.20 / T4 prove it; `FETCH_BURST = 1` is the fallback).
- W must follow its AW without waiting for B (`MAX_W_TRANS = 1`). Writes to different entries can be pipelined: AW then W (next cycle), then the next AW; B responses (single ID 0, in order) are collected with `b_ready = 1`.

### 2.2 Ports (unchanged from rev 1)

| Port | Dir | Width | Notes |
|---|---|---|---|
| `clk`, `rstn` | in | 1 | `axis_aclk`; `cache_pu_rstn[0]` (I9, lead-confirmed) |
| `axim_pr_to_desc` | `AXI_BUS.Master` | 32 / 64 / id 3 / user 1 | AR bursts of 1..`FETCH_BURST` beats; AW/W single beat |
| `m_axis_mm2s_cmd_tvalid/tdata/tready` | out/out/in | 1 / 80 / 1 | PG022 command |
| `s_axis_mm2s_sts_tvalid/tdata/tready` | in/in/out | 1 / 8 / 1 | `tready = 1` always |
| `s_axis_mm2s_tvalid/tdata/tkeep/tlast/tready` | in/in/in/in/out | 1 / 512 / 64 / 1 / 1 | MM2S data |
| `m_axis_tx_tvalid/tdata/tkeep/tlast/tready` | out/out/out/out/in | 1 / 512 / 64 / 1 / 1 | packet out |
| `m_axis_tx_tuser_size` | out | 16 | length of the packet currently at the head of the TX stream (§2.6) |
| `dbg_pkt_cnt`, `dbg_inv_cnt`, `dbg_err_cnt` | out | 3 x 32 | packets completed OK, bad/skip entries, MM2S-error or desc-B-error packets |

Parameters: `RING_BASE = 'hC00` (F6/F8), `NUM_DESC = desc_pkg::NUM_TX_DESC` = 128 (this section's `NUM_DESCRIPTORS` = `NUM_DESC`; the RX ring of dm_control has its own `NUM_DESC` = 256), `POLL_BACKOFF = 64` (F8), **`MAX_INFLIGHT = 32`** (CONFIRMED; power of two, 1..`NUM_DESCRIPTORS`/2, so a slot is `idx[$clog2(MAX_INFLIGHT)-1:0]`), **`FETCH_BURST = 8`** (ASSUMED; power of two 1..16), **`CACHE_LINE_BYTES = cache_ss_pkg::CACHE_BLOCK_SIZE`** (CONFIRMED, D18: buffer alignment unit; power of two >= 64). `HEAD_WIDTH = 7`. `ASSERT_INIT` as in rev 1 plus `MAX_INFLIGHT`/`FETCH_BURST`/`CACHE_LINE_BYTES` checks. Descriptor address `desc_addr(i) = RING_BASE | (i << 3)`. Constants: `ar_size = aw_size = 3`, `burst = INCR`, `id = 0`, `aw_len = 0`, `w_strb = 8'hFF`, `w_last = 1`, rest 0. AR: `ar_len = n-1` from `ar_len_q`. `desc_t` layout: `{addr[63:32], len[31:16], tag[15:0]}` (`desc_pkg.sv:11-15`).

### 2.3 Structure and pointers

One module, four blocks that share the slot table:

```
           fetch FSM ──AR burst──► desc_mux                      TX pass-through
   R beats ─► alloc slot ─► cmd reg ─► kvs_dma cmd               mm2s data ─► m_axis_tx
              │  (skip entries: no cmd)                           tuser_size = slot[ord_q[ord_tx]].len
              └► ord_q (non-skip order) ──► status handler ◄─ mm2s status
   slot table  ◄─ done/err ─────────────┘
   write-back (AW/W pipelined) ◄─ oldest entry at cmp_ptr, in ring order ─► desc_mux
```

Pointers (all reset to 0). Ring pointers are `HEAD_WIDTH+1` bits (wrap-safe difference), ring index = low 7 bits:

| Pointer | Meaning |
|---|---|
| `fch_ptr` | next ring entry to read. Entries `cmp_ptr .. fch_ptr-1` are the in-flight entries |
| `cmp_ptr` | oldest entry not yet written back (completion head) |
| `inflight = fch_ptr - cmp_ptr` | <= `MAX_INFLIGHT` always |
| `ord_wr`, `ord_tx`, `ord_sts` | pointers (`$clog2(MAX_INFLIGHT)+1` bits) into `ord_q`, the FIFO of **non-skip** slot numbers in command order: written at command issue, `ord_tx` = packet currently/next streaming on TX, `ord_sts` = next command to get a status |

Slot table (`MAX_INFLIGHT` entries, index = ring idx low bits; slot reuse is safe because `inflight <= MAX_INFLIGHT`):

| Item | Width x depth | Impl | Reset |
|---|---|---|---|
| `s_addr` | 32 x 32 | LUTRAM (1 write, async read at `cmp_ptr` slot) | none |
| `s_len` | 16 x 32 | LUTRAM, 2 async read ports (`cmp_ptr` slot, `ord_q[ord_tx]`) | none |
| `s_skip`, `s_done`, `s_err` | 1 x 32 each | flip-flops | 0 |
| `ord_q` | `$clog2(MAX_INFLIGHT)` x 32 | LUTRAM | none |

Other registers: `fstate_q` (5 states), `ar_addr_q[31:0]`, `ar_len_q[3:0]`, `stop_q`, `bk_cnt_q[5:0]`, command register `cmd_v_q`, `cmd_d_q[79:0]`, write-back phase `wb_w_q`, outstanding-B counter `b_out_q[5:0]` (debug/assertion), counters.

### 2.4 Fetch / issue pipeline

States: `F_PREP`, `F_AR`, `F_R`, `F_BACKOFF` (reset state `F_PREP`).

| State | Outputs | Transitions |
|---|---|---|
| `F_PREP` | none | `free = MAX_INFLIGHT - inflight`. If `free >= 1`: `n = min(free, FETCH_BURST, NUM_DESCRIPTORS - fch_idx)` (never crosses the ring end, so never the 1 KB ring or a 4 KB boundary); `ar_len_q <= n-1`, `ar_addr_q <= desc_addr(fch_idx)`; -> `F_AR`. Else stay (waiting for completions; **no polling traffic while the window is full**). The values are registered so AR stays stable while `valid && !ready` |
| `F_AR` | `ar_valid = 1`, `ar_addr = ar_addr_q`, `ar_len = ar_len_q` | `ar_valid && ar_ready` -> `F_R`, `stop_q <= 0` |
| `F_R` | `r_ready = stop_q \|\| !cmd_v_q \|\| cmd_tready` (a beat that is discarded needs no command register) | on `r_valid && r_ready`, beat = entry `fch_idx` (below). On `r_last`: -> `F_BACKOFF` (`bk_cnt_q <= POLL_BACKOFF-1`) if `stop_q` or the beat itself stopped, else -> `F_PREP` |
| `F_BACKOFF` | none | `bk_cnt_q == 0` -> `F_PREP`, else `bk_cnt_q--`; 64 cycles |

Beat handling in `F_R` (one entry per cycle, in ring order):
- If `stop_q` is set: discard the beat (burst drain after a not-VALID entry; no state change).
- Else if `r_resp != OKAY` or `tag != VALID`: `stop_q <= 1` (this and every later beat of the burst are discarded and re-read after the back-off). **A not-VALID entry at the fetch pointer stops prefetch** and the re-poll happens after `POLL_BACKOFF` (F8).
- Else (VALID): allocate slot `s = fch_idx[..]`: `s_addr[s], s_len[s] <= r_data[63:16]`, `bad = (len == 0) \|\| (addr[$clog2(L)-1:0] != 0) \|\| !addr[31]` (D18, F8; TX entries need no len multiple, only a non-zero len; `L = CACHE_LINE_BYTES`); `s_skip[s] <= bad`, `s_done[s] <= bad`, `s_err[s] <= 0`; `fch_ptr++`.
  - good entry: load the command register: `cmd_v_q <= 1`, `cmd_d_q <= build_cmd(addr, len)` (§2.5), `ord_q[ord_wr] <= s`, `ord_wr++`.
  - bad entry: no command, `dbg_inv_cnt++`; the slot is already `done` and flagged skip, so it is written back INVALID in ring order (it takes a slot; also INVALID entries are never retried).
- The command register is cleared on `cmd_tvalid && cmd_tready` (unless reloaded the same cycle). `cmd_tvalid = cmd_v_q` is held until accepted. The beat rate is 1 entry/cycle while `cmd_tready` is high; `RD_CMD_Q_DEPTH >= MAX_INFLIGHT` means `cmd_tready` is not the limiter (`inflight` bounds the commands in the DMA).
- `inflight` rises at `fch_ptr++` and falls at the write-back W handshake; a burst never exceeds the `free` seen at `F_PREP` (`cmp_ptr` only advances in between), so `inflight <= MAX_INFLIGHT`.

### 2.5 MM2S command construction (unchanged)

```
cmd = '0 (80 b); cmd[22:0] = {7'b0, len}; cmd[23] = 1; cmd[30] = 1 (EOF);
cmd[32 +: 32] = addr (CACHE_LINE_BYTES aligned, hence 64 B aligned; bit 31 set); cmd[64 +: 4] = 4'd0 (TAG)
```
Same layout as `dm_control.build_dm_cmd` after §3.6. TAG is 0 for every command (order, not tag, matches status to command); sts[3:0] != 0 is a sim `$error`.

### 2.6 TX pass-through and tuser_size

- `m_axis_tx_*` is the combinational pass-through of the MM2S stream (`tvalid/tdata/tkeep/tlast` forward, `s_axis_mm2s_tready = m_axis_tx_tready`), no register in the PR (ASSUMED).
- `m_axis_tx_tuser_size = s_len[ord_q[ord_tx]]`: the length of the oldest command whose packet has not yet finished. `ord_tx` advances on the `tlast` handshake, so the value is stable for all beats of a packet (valid on the first beat) and switches to the next command the cycle after `tlast`. A command's `ord_q` entry exists before its data can arrive (written at the command-register load, data is >= 4 cycles later), so no packet starts without a length. Skip entries never appear in `ord_q`, so they cannot confuse the pairing.
- Data beats while `ord_tx == ord_wr` are a sim `$error` (A4).

### 2.7 Complete pipeline: status and write-back

Status handler (no FSM): `s_axis_mm2s_sts_tready = 1`. On `sts_tvalid`: `slot = ord_q[ord_sts]`; `s_done[slot] <= 1`; `s_err[slot] <= !sts_tdata[7]`; `ord_sts++`; `dbg_pkt_cnt++` if OKAY else `dbg_err_cnt++`. A status with `ord_sts == ord_tx` (no finished packet yet) or `ord_sts == ord_wr` is a sim `$error` (status never precedes `tlast`, A9). Since data and status are in command order (single ID), pairing by `ord_q` order is exact.

Write-back (in ring order, pipelined, 2-state sub-FSM `wb_w_q`):
- `ready_wb = (inflight != 0) && s_done[cmp_slot]` (registered flags; once true it stays true until the W handshake, so `aw_valid` is stable).
- `wb_w_q = 0`: `aw_valid = ready_wb`, `aw_addr = desc_addr(cmp_idx)`; on AW hs -> `wb_w_q <= 1`.
- `wb_w_q = 1`: `w_valid = 1` (the cycle right after the AW handshake, never waiting for B, `MAX_W_TRANS = 1`), `w_data = {s_addr[cmp_slot], s_len[cmp_slot], tag}` with `tag = (s_skip \|\| s_err) ? INVALID : FREE` (addr/len unchanged, F8); on W hs: `wb_w_q <= 0`, `cmp_ptr++`, `b_out_q++`.
- `b_ready = 1` always; on B hs `b_out_q--`; `b_resp != OKAY` increments `dbg_err_cnt` (no retry).
- The next entry's AW may issue right after the previous W: 2 cycles per entry sustained, B responses are not waited for. An entry behind a still-running packet waits (`s_done` low): write-backs stay in ring order, so firmware sees FREE entries strictly in order.

**BUSY marking is dropped on TX** (CONFIRMED, user): the entry stays VALID until its final FREE/INVALID write. The reader owns every entry between `cmp_ptr` and `fch_ptr`; firmware only touches an entry after it is FREE/INVALID. This halves descriptor-write traffic (1 instead of 2 AW/W/B per packet). It deviates from the F8 text ("marks it BUSY"), which the spec update must follow. `BUSY` stays in `desc_pkg` for the PW. There is no BUSY variant in the RTL.


### 2.8 Throughput and latency (estimates; nothing simulated)

Model constants (ASSUMED, to be measured in T3.12 / T4P): `L_dr = L_dw = 8` (desc port round trip). The cache wrapper puts an `axi_burst_splitter` in front of the cache (`cache_axi_wrapper.sv:109-150`), so **every beat is its own cache transaction** whatever the DMA burst length: a hit costs 7 cycles per beat (accept 1, CHECK_TAG 1, ACCESS_CACHE 1, BRAM+mux ~3, beat 1); a miss adds `L_fill = 100` (HBM) per line of `L` bytes. Old design = rev 1 (one descriptor in flight, BUSY + final write).

| Quantity | Value |
|---|---|
| Fetch rate | one burst of up to 8 entries = `L_dr + 8 + 2` cycles, i.e. ~2 cycles/entry; refill is overlapped with streaming |
| Write-back rate | 2 cycles/entry |
| Poll (ring empty) | `F_PREP 1 + F_AR >= 1 + L_dr + 1 + 64` = ~75 cycles; first packet starts <= one poll period after firmware's VALID write |
| First-packet latency (idle, VALID posted) | <= poll period + `1 (cmd reg) + 3 (cmd to AR) + cache` + beats, i.e. ~`L_dr + 5 + cache + N` after the descriptor read returns (the BUSY write is gone) |
| In-flight limit | 32 descriptors/commands; `kvs_dma` command queue 32, status queue 64 |

Steady-state cycles per packet, cache read serialization (the cache accepts one burst at a time) being the bottleneck:

| Packet | Old (1 in flight, rev 1) | New (32 in flight) | Why |
|---|---|---|---|
| 64 B, cache hit (1 beat) | `L_dr + 2 L_dw + L_hit + 11` = 8+16+7+11 = **42** (5.9 Mpps) | **~8** (limited by the 7-cycle cache burst; ~30 Mpps) | desc + command + status latency overlapped, 1 desc write per packet |
| 64 B, miss (1 line fill) | 8+16+107+11 = **142** (1.8 Mpps) | **~108** (2.3 Mpps) | fills serialize; only the ~35 fixed cycles are hidden |
| 1500 B, hit (24 beats = 24 cache transactions) | 35 + 24x7 = **~203** (1.2 Mpps) | **~170** (1.5 Mpps) | 7 cycles of cache per 64 B beat (about 9 B/cycle); the cache, not the descriptors, is the limit |
| 1500 B, miss (24 lines at L = 64) | ~2600 | ~2570 | cache fills dominate, no gain (at L = 128: 12 fills, ~1300) |

Honest limit: reads through the cache serialize (`cache_filter.sv:406`) and each beat is one cache transaction (burst splitter), so large packets are bound by ~7 cycles per beat on a hit and ~107 per line on a miss, independent of `MAX_BURST`. The pipeline removes the descriptor/command/status serialization (a factor ~5 for small cache-resident packets) but does nothing for misses and little for large packets. Mode-01 packets have a cached header and an HBM payload, so their payload lines miss unless previously read.

### 2.9 Reset

`rstn` (= `cache_pu_rstn[0]`, I9) synchronous low: `fstate_q <= F_PREP`, all pointers 0, `stop_q`, `cmd_v_q`, `wb_w_q`, `b_out_q`, `s_skip/s_done/s_err`, counters 0; valids and readys decode from registered state (0 after the first reset edge). Slot tables are not reset. `cache_pu_rstn` is released after `desc_mem_reset_n` (`dpa_lane.sv:276-286`), so the first AR never reaches an un-reset `desc_mux`. Global reset only, with the AXI side idle (kvs_dma A16). **Precondition (CONFIRMED, user):** the host kernel driver clears the 4 KB `desc_mem` of every lane at driver load (software side), so after any reset both rings read INVALID and no stale VALID entry can replay; the PR's head restarts at 0 on the same assumption.

### 2.10 Firmware rules (F8)

- The CE fences its buffer write before marking a TX entry VALID, writing the descriptor fields in the order addr, len, tag: word +0 holds `{len[31:16], tag[15:0]}` and word +4 holds `addr`, so firmware stores `addr` (word +4), then `len` (16-bit store at +2), and the **tag (16-bit store at +0) last** (Q4).
- **The CE must not modify a VALID TX entry**: the PR owns it from VALID until FREE/INVALID is written. It re-arms an entry only after seeing FREE/INVALID. Entries become FREE in ring order. (Required because the BUSY write is dropped.) TX buffers: `addr % L == 0` and `addr[31] = 1`, `len != 0` (any length), else the entry is returned INVALID.
- **Reset precondition:** the host driver zeroes `desc_mem` of every lane at load (see §2.9).

### 2.11 Hazards

| Hazard | Resolution |
|---|---|
| Fetch pointer reaches an entry whose write-back is outstanding | impossible: `fch_ptr - cmp_ptr <= 32`, outstanding write-backs are behind `cmp_ptr`, the ring has 128 entries |
| Slot reuse while the old entry is still used | slot freed only at the W handshake (`cmp_ptr++`), reuse needs `inflight < 32` |
| Status paired with the wrong command | one AXI ID, in-order DMA; `ord_q` holds only non-skip commands in command order; status and `tlast` pointers are independent |
| tuser_size of the wrong packet | `ord_tx` advances only on `tlast` hs; value comes from the same `ord_q` as the command |
| Skip (bad) entry behind a running packet | marked done at allocation, but written back only when it reaches `cmp_ptr` (ring order) |
| Prefetched entries beyond a not-VALID one | burst beats after the stop are discarded and re-read after back-off; nothing allocated |
| desc-write ordering with the PW (`MAX_W_TRANS = 1`) | each AW is followed by its W immediately; B never waited before the next AW; no cross dependency between masters |
| TX back-pressure with 32 commands queued | data FIFO (64 beats) fills, `rready` low, the cache read waits in WAIT_CACHE (holds the cache: stalls CE/PW/invalidation, not deadlock, F11); statuses are always taken, commands are bounded by `inflight` |
| PR read before CE/PW write visible | firmware fence (§2.10); coherence with PW mode 01 via payload invalidation (§3.7) |
| Invalidation blocks the cache while a PR read is stalled | stall, not deadlock (F11) |
| MM2S error after the packet started | packet already out; entry INVALID; counter |

### 2.12 Assertions / test hooks (sim only)

- A1: valid-before-ready stability on AR, AW, W, cmd (`ar_len_q`/`ar_addr_q` stable while `valid && !ready`).
- A2: W follows AW without B; `b_out_q` never negative; AW count == W count at idle; no AW before the entry is `done`.
- A3: bad entries: no command, no TX beat for them; they appear in the write-back as INVALID in ring order.
- A4: one `tlast` per command; `popcount(tkeep)` over a packet == the `tuser_size` presented; no data when `ord_tx == ord_wr`.
- A5: after a not-VALID read, >= 64 cycles to the next AR at the same `fch_ptr`.
- A6: status only when a packet has completed (`ord_sts != ord_tx` at that time or same-cycle `tlast`), tag == 0.
- A7: `inflight <= MAX_INFLIGHT`; commands issued minus statuses received <= `MAX_INFLIGHT`.
- A8: write-back order == ring order (`aw_addr` strictly +8 modulo ring, no gaps).
- A9: no BUSY tag is ever written by the PR.

---------------------------------------------------------------------------------------------------

## 3. (B) dm_control changes

Each item gives the current line(s) and the change. Everything else unchanged.

### 3.1 `RING_BASE` parameter (F7)

- `dm_control.sv:6-13` parameter list: add `parameter int unsigned RING_BASE = 'h800`.
- `:107-109` `desc_byte_addr`: return `DESC_ADDR_WIDTH'(RING_BASE) | { zeros, idx, 3'b000 }` (OR is exact because of the alignment assert below). It is used for `ar_addr` (`:244`), `aw_addr` (`:349`, both owners), so the whole module follows.
- `ASSERT_INIT` next to `:93-95`: `RING_BASE % (NUM_DESCRIPTORS*DESC_BYTES) == 0` and `RING_BASE + NUM_DESCRIPTORS*DESC_BYTES <= 2**DESC_ADDR_WIDTH`.
- `dma_packet_writer` exposes `RING_BASE` (default 'h800) and passes it through; the lane passes `dpa_pkg::DESC_RX_RING_BASE`.

### 3.2 VALID len = packet size (D14, F7)

- `:666` `cmpl_desc = '{addr: ..., len: cmpl_fifo_dout.buf_len, tag: VALID}` -> `len: cmpl_fifo_dout.size[15:0]`. `size` is `cmpl_job_t.size` (`:426`), header + payload bytes, 22 bits; it is <= `buf_len` (16 bit) because of the fit check at `:285-286`, so the truncation is lossless; add a sim assertion `size[21:16] == 0` at push (`:505-511`).
- `cmpl_job_t.buf_len` (`:427`) and its assignment (`:508`) become unused: remove them (the `s2_data_t.buf_len` at `:197,266,322` can stay, unused).
- Packet size 0 cannot occur: `payload_size != 0` is already required at `:285` (len = 0 would be indistinguishable from an invalid entry for the PR).

### 3.3 Cache-line alignment and bit-31 check; bad entry skipped (D18, F7)

`L = CACHE_LINE_BYTES` (parameter, `cache_ss_pkg::CACHE_BLOCK_SIZE`, default 64 B after the change, power of two >= 64; add to the `ASSERT_INIT` at `:95`). A FREE RX entry is **good** iff `addr % L == 0`, `addr[31] == 1` and capacity `len % L == 0` (the buffer owns whole lines: no two buffers share a cache line, so the line-granular invalidation of §3.7 cannot hit a neighbour). `kvs_dma` has no DRE (unaligned SADDR gives INTERR, L >= 64 covers it); bit 31 selects the CE DRAM window.

New behaviour (change to the ALLOC FSM, `:201`, `:228-237`, `:262`, `:275-292`, `:294-315`): a bad FREE entry at head is **written INVALID, head advances, and the same packet is retried on the next entry**; the packet is not dropped because of a bad entry.
- New flop `alloc_bad_q` (reset 0). In `ALLOC_R_WAIT` (`:275-292`), tag FREE branch, priority order:
  1. `!addr_ok` (with `addr_ok = (addr & (L-1)) == 0 && addr[31] && (len & (L-1)) == 0`): `alloc_bad_q <= 1`, `rd_desc <= r_data`, -> `ALLOC_AW`.
  2. else `payload_size != 0 && alloc_pkt_size <= len`: -> `ALLOC_AW` as today (BUSY).
  3. else -> `ALLOC_DROP` as today: packet does not fit a **good** FREE entry (or has no payload): entry untouched (still FREE), head not advanced, drop job to Stage 2, ACK `OUT_OF_MEM`.
  Not-FREE entries: `ALLOC_BACKOFF` as in §3.4.
- `:262` `wb_desc.tag = alloc_bad_q ? INVALID : BUSY` (addr and len unchanged).
- `ALLOC_AW` (`:294-301`): `alloc_wr_req = alloc_bad_q \|\| !s2_fifo_full` (a bad entry pushes nothing into `s2_fifo`). `ALLOC_W` unchanged (W right after AW).
- `ALLOC_B` (`:308-315`): on `b_valid`: head advances as today (`:235`); if `alloc_bad_q`: **do not** pop `s0_fifo` and do not write `s2_fifo` (`s0_fifo_rd_en = s2_fifo_wr_en = 0`), clear `alloc_bad_q`, -> `ALLOC_AR` (retry the same packet at `head+1`); else as today.
- Termination: INVALID entries are not FREE, so a ring full of bad entries is consumed once (each costs AR + AW + W + B) and then the normal not-FREE back-off applies; the packet waits in `s0_fifo`/`pkt_fifo` until the host re-arms a good entry. No `OUT_OF_MEM` is generated for bad entries. Sim `$display` per bad entry; optional `dbg_bad_cnt` (ASSUMED, 16 b, not required).
- `s2_data_t.buf_len` etc. unchanged.


### 3.4 Ring-empty back-off (F7)

- Parameter `POLL_BACKOFF = 64` (new, next to RING_BASE).
- `alloc_state_e` (`:201`): add `ALLOC_BACKOFF` (7th value, still 3 bits). Register `alloc_bk_cnt` (6 bit; reset 0 in `:228-237`).
- `:288-290` (`else` branch, not FREE): `alloc_state_next = ALLOC_BACKOFF; alloc_bk_cnt_next = POLL_BACKOFF-1`.
- New case branch: `ALLOC_BACKOFF: if (alloc_bk_cnt == 0) alloc_state_next = ALLOC_AR; else alloc_bk_cnt <= alloc_bk_cnt - 1;` -> exactly 64 cycles between the R handshake and the next `ar_valid`.
- `ALLOC_AR` (`:270-273`) is unchanged: it already waits for `s0_data_valid`, so an idle lane (no metadata) never polls. The back-off therefore only paces re-reads while a packet is waiting for a FREE entry.
- The tag-FREE-but-doesn't-fit path (`ALLOC_DROP`) is not a poll and has no back-off.

### 3.5 Metadata FIFO 256 and `metadata_in_ready` export (D19, F2)

- Parameter `META_FIFO_DEPTH = 256` (new; `ASSERT_INIT(META_FIFO_DEPTH >= PKT_FIFO_DEPTH)`). Sizing note (ASSUMED): `s0_fifo` is popped when a descriptor is allocated (`ALLOC_B`), before the packet's data is streamed, so at lane level the number of metadata words held is bounded by the packets still sitting in the 128-beat `pkt_fifo`, i.e. <= `PKT_FIFO_DEPTH` (128, one-beat packets). 256 therefore never fills at lane level; it is kept because the spec asks for it (F2, D19: 2x margin, no extra logic), the hard rule being `META_FIFO_DEPTH >= PKT_FIFO_DEPTH`. `metadata_in_ready` falling is only reachable at dm_control level with an enlarged `PKT_FIFO_DEPTH` (test T4P.6). `:166-173` `s0_fifo`: `FIFO_WRITE_DEPTH(META_FIFO_DEPTH)` instead of `PKT_FIFO_DEPTH` (the ASSERT_INIT at `:93` pattern: power of two, 16..2M). Width 170 b x 256: BRAM, `FIFO_MEMORY_TYPE("auto")` stays; `FIFO_READ_LATENCY(1)`, FWFT unchanged.
- `:162`: `assign metadata_in_ready = !s0_fifo_full && !s0_wr_rst_busy;` (connect XPM `wr_rst_busy`, so ready is low during/after reset until the FIFO is usable). The port `metadata_in_ready` (`:25`) already exists. **Ready can fall without any pulse in flight**: `wr_rst_busy` is high after reset release (and at reset), independent of occupancy. This is safe because the router samples `metadata_in_ready` only together with the first beat of a packet and holds `tready` low until every lane's `cache_pu_rstn` is released (F2, I9); `cache_pu_rstn` releases after `axis_rstn` by ~3 cycles, which covers the XPM `wr_rst_busy` period (a few cycles); in addition `pkt_fifo` has its own reset busy, so `s_axis_tready` is low as well. The metadata pulse and the first beat are accepted in the same cycle only when both ready signals are high, so a falling ready never drops a word.
- Contract with the router (F2): the router asserts `metadata_in_valid` only in a cycle where `metadata_in_ready` is 1; xpm `full` is a registered flag that already includes the previous cycle's write, so a write on a cycle with `full == 0` is never lost, even at one metadata per cycle (one-beat packets). Sim `$error` if `metadata_in_valid && !metadata_in_ready`.
- The FIFO depth bounds the packets accepted before the ring is consulted. Data ordering is unchanged (packet FIFO 128 beats, in order); a full metadata FIFO or full ring blocks the router (HOL, accepted in F2).
- `dma_packet_writer` (§4) exports it: new output `metadata_in_ready`, driven from `dm_control_instance` (`dma_packet_writer.sv:191` currently `.metadata_in_ready ()`).

### 3.6 `build_dm_cmd` tag position (I2, D10)

- `:111-121`: `import kvs_pkg::MEM_ADDR_WIDTH` (at the file top with the other imports, `:3-4`). Argument `addr` becomes `[MEM_ADDR_WIDTH-1:0]`. Body (replaces the literal concat):
  `cmd = '0; cmd[22:0] = {1'b0, btt}; cmd[23] = 1'b1; cmd[30] = 1'b1; cmd[32 +: MEM_ADDR_WIDTH] = addr; cmd[32+MEM_ADDR_WIDTH +: 4] = 4'd0;` returned as `CMD_WIDTH` bits.
- With `MEM_ADDR_WIDTH = 32` the word is bit-identical to today's `{4'b0, 4'b0, addr, 1'b0, 1'b1, 6'b0, 1'b1, {1'b0, btt}}` (tag at [67:64]); and it matches `kvs_dma_pkg.decode_cmd` (`:129,139`). Add `ASSERT_INIT(CmdFits, 32 + MEM_ADDR_WIDTH + 4 <= CMD_WIDTH)`.
- Update the comment `:112-117` (no "dpa_iconn datamover 72-bit"; the "BTT < 64 KB" limit is gone for kvs_dma (23-bit BTT), `btt` here is 22 bit).
- `:493,495`: call sites pass `s3_op.addr` (32 b = `MEM_ADDR_WIDTH`).

### 3.7 Mode-01 payload invalidation (F7b, D15)

Current sequencing (checked):
- `:417-418` `needs_invalidate = mem_only && !cache_header`: only modes 00 and 10 (reserved, behaves as 00). Mode 01 has `mem_only = cache_header = 1`, so no invalidation; mode 11 has `mem_only = 0`.
- The job carries `invalidate` (`:430`, `:511`); Stage 3 `C_STS` (`:688-696`) waits for the mem and/or cache write status, then goes to `C_INVALIDATE` (`:698-701`) if `invalidate`, which holds `invalid_valid` until `invalid_done`, then `C_AW` (VALID write). Range outputs: `:668-669`, `start = addr`, `end = addr + size - 1` (inclusive).
- The cache (`cache_filter.sv:286-328`) takes one range, walks the lines `[start_page, end_page]` (page = cache block, one cycle per line), pulses `invalid_done`; AR/AW are blocked while `invalid_valid` and it waits for the read/write FSMs to idle. **One invalidation per packet suffices** for every mode, a second handshake is not needed: modes 00/10 invalidate the whole range, mode 01 the payload range only, mode 11 none.

Change (all in Stage 2/3, no new state):
- New comb signals next to `:417-418`, using the existing `hdr_line_end`, `cache_bytes`, `packet_size` (`:436-452`):
  ```
  mode01_payload = cache_header && !cache_full_packet && (cache_bytes < packet_size);
  needs_invalidate = (mem_only && !cache_header) || mode01_payload;     // drop => mem_only = 0, no invalidate
  inval_start32  = mode01_payload ? hdr_line_end : s3_op.addr;
  inval_end32    = s3_op.addr + {10'b0, packet_size} - 32'd1;
  ```
  Because `cache_bytes = hdr_line_end - addr` when `cache_bytes < packet_size` (`:449-452`), `addr + cache_bytes == hdr_line_end`, which is cache-line aligned: **the invalidated range starts at the first line that holds no written-through byte**, so no dirty header line is ever discarded.
- `size <= cache_bytes` (header-extended-to-line covers the whole packet, e.g. `size <= L` with `addr` line-aligned): `cache_bytes == packet_size`, `mode01_payload = 0`, no invalidation (every packet byte went through the cache). Equality case `size == hdr_ext_bytes` is also "no invalidation". With `addr % L == 0` (§3.3) `hdr_line_end = addr + ceil(hdr/L)*L`, so at L = 64 and `hdr = 42` the header line is one line and `cache_bytes = 64`; the rounding expression `(hdr_end + L-1) & ~(L-1)` (`:449`) is parametric, no 128 B constant anywhere.
- `cmpl_job_t` (`:423-431`): replace `size[21:0]` by `size16[15:0]` (for D14) and add `inval_start[31:0]`, `inval_end[31:0]`; keep `invalidate`. Push values at `:505-511`. `:668-669` become plain wires `invalid_address_start = cmpl_fifo_dout.inval_start; invalid_address_end = cmpl_fifo_dout.inval_end;` (removes the adder from the FIFO -> cache path; the adders move in front of the registered FIFO, the same depth as the existing `cache_bytes` logic at `:446-452`). FIFO width grows by about 60 b x 16 entries (LUTRAM).
- Ordering (F7b): invalidation happens in `C_INVALIDATE`, **after** `C_STS` has consumed both the mem and the cache write statuses (statuses come after the B response), so the HBM write has landed and a re-fill after the invalidation reads the new payload. The VALID descriptor write follows `invalid_done`, so the CE/PR never sees the packet before the stale lines are gone.
- Examples (`hdr = 42`, `addr = 0x8000_0000`): **L = 64 (default):** `size=300`: `hdr_line_end=0x8000_0040`, `cache_bytes=64 < 300`, invalidate `[0x8000_0040, 0x8000_012B]`; `size=65`: `[0x8000_0040, 0x8000_0040]` (one line); `size=64` or `50`: none. **L = 128:** `size=300`: `[0x8000_0080, 0x8000_012B]`; `size=129`: `[0x8000_0080, 0x8000_0080]`; `size=100` or `128`: none. Mode 00, same: `[addr, addr+size-1]`. Mode 11: none.
- `start <= end` always (`hdr_line_end <= addr+size-1` when `cache_bytes < size`), so the cache never takes its "malformed range" path (`cache_filter.sv:312-316`).
- ENABLE_CACHE = 0: lane ties `invalid_done = invalid_valid` (F11), `C_INVALIDATE` lasts one cycle; no change here.
- Cost: invalidation takes `#lines + ~3` cycles and blocks new cache AR/AW (including CE and PR) for that time; a PR read stalled by TX back-pressure delays it (F11 note).

### 3.8 Other (no behaviour change)

- `CACHE_LINE_BYTES` default (`:12`) 2048 -> `cache_ss_pkg::CACHE_BLOCK_SIZE` (I10). `cache_ss_pkg` must compile before `dm_control` (I11 ordering).
- The sim error on write status (`:726-735`) stays; with kvs_dma status format it is identical.

---------------------------------------------------------------------------------------------------

## 4. (B) dma_packet_writer changes

### 4.1 Port list (change set)

Current ports `:15-65`. New list:

| Port | Dir | Width | Change |
|---|---|---|---|
| `aclk`, `arst_n` | in | 1 | kept (axis domain: dm_control, debug counters) |
| `cache_arst_n` | in | 1 | **new**, `cache_pu_rstn` for both `kvs_dma_axi` (I9) |
| `s_axil_*` (16 ports, `:18-33`) | | | **removed** (unused, F-spec 3) |
| `axim_dm_to_mem` | `AXI_BUS.Master` | addr 32, data 512, id = hbm_mux slave id width (`CacheIdWidth` = 4) | kept; now driven by `kvs_dma_axi` "mem" |
| `axim_dm_to_cache` | `AXI_BUS.Master` | addr 32, data 512, id = `cache_ss_pkg::IdWidth` (3) | kept; `kvs_dma_axi` "cache" (S2MM + MM2S) |
| `axim_pw_to_desc` | `AXI_BUS.Master` | 32/64/3 | kept |
| `axis_in_*`, `metadata_in`, `metadata_in_valid` | | | kept |
| `metadata_in_ready` | out | 1 | **new**, from dm_control (D19, F2) |
| `axis_out_*`, `metadata_out`, `metadata_out_valid` | | | **removed** (ACK sunk inside, D9/F13). The lane must stop connecting them |
| `dbg_ack_cnt`, `dbg_oom_cnt` | out | 2 x 32 | **new** debug counters (D9); unconnected in the lane |
| `invalid_valid`, `invalid_address_start/end`, `invalid_done` | | | kept |
| `m_axis_mm2s_cmd_*` (in), `m_axis_mm2s_sts_*`, `m_axis_mm2s_*` | | | **new**, names from the PR's view: `s_axis_mm2s_cmd_tvalid/tdata[79:0]/tready` in/in/out, `m_axis_mm2s_sts_tvalid/tdata[7:0]/tready`, `m_axis_mm2s_tvalid/tdata[511:0]/tkeep[63:0]/tlast/tready` (cache `kvs_dma` MM2S, exported to the packet reader; I1, D8) |

Parameters: `AXI_CACHE_*` (`:8-11`, unused) kept to not break the instantiation; `CACHE_LINE_BYTES` default -> `cache_ss_pkg::CACHE_BLOCK_SIZE` (I10; the user changes that constant from 128 to 64 B, so the default is 64 B; passed to `dm_control` and the lane passes the same constant to the cache instance). New parameters: `CACHE_MAX_BURST = max(1, CACHE_LINE_BYTES/64)` (see §4.4); **`RING_BASE = 'h800`** (default, passed to `dm_control.RING_BASE`; the lane passes `dpa_pkg::DESC_RX_RING_BASE`); `PR_MAX_INFLIGHT = 32` (kept as a parameter; the lane passes the `dpa_pkg` constant; sets the cache DMA `RD_CMD_Q_DEPTH`, must equal the reader's `MAX_INFLIGHT`). The reader's own ring base is `RING_BASE = 'hC00` set by the lane (`dpa_pkg::DESC_TX_RING_BASE`) and its `CACHE_LINE_BYTES` is the same constant.

### 4.2 Content

- Delete `:97-122` (AR/R tie-offs of the two AXI_BUS): `kvs_dma_axi` drives them (idle: no MM2S command on "mem", so `ar_valid = 0` naturally).
- Delete `:124-172` (ACK FIFO, `axis_out_*`). Replace by: `dm_metadata_out_valid` increments `dbg_ack_cnt` (32 b, wraps) and, if `dm_metadata_out.opcode == OUT_OF_MEM`, also `dbg_oom_cnt`. No ready needed: `metadata_out_valid` is a one-cycle pulse. Reset with `arst_n`. ASSUMED counters and widths.
- `:176-230` dm_control instance: `.CACHE_LINE_BYTES` kept, `.metadata_in_ready (metadata_in_ready)`, `.RING_BASE (RING_BASE)`. `.s_axis_*_sts_*` now come from the two `kvs_dma_axi` S2MM status ports (same 8-bit format).
- Replace `:232-332` (two `dpa_iconn`) by:
  - `kvs_dma_axi #(.ID_W ...) u_dma_mem`: S2MM cmd/stream/status from dm_control mem path; MM2S ports tied off inside the instance port list: `s_axis_mm2s_cmd_tvalid = 0`, `s_axis_mm2s_cmd_tdata = '0`, `m_axis_mm2s_tready = 1`, `m_axis_mm2s_sts_tready = 1` (I8). Parameters for the unused read side: `MAX_OUTSTANDING_RD=1, RD_FIFO_DEPTH=2, RD_CMD_Q_DEPTH=2` (saves the 64 x 529 b read FIFO; legal per the `kvs_dma.sv:190-217` checks; ASSUMED).
  - `kvs_dma_axi u_dma_cache`: S2MM from dm_control cache path, MM2S ports connected to the new exported ports. Parameters `MAX_BURST = CACHE_MAX_BURST` (§4.4).
  - Both: `axi_clk = aclk`, `axi_resetn = cache_arst_n`, `MAX_OUTSTANDING_WR = 4` (ASSUMED). Cache DMA read side sized for the multi-command reader: `RD_CMD_Q_DEPTH = PR_MAX_INFLIGHT` (32, new `dma_packet_writer` parameter, must equal the reader's `MAX_INFLIGHT`, power of two), `MAX_OUTSTANDING_RD = 8` (AXI bursts; the cache serializes reads, so more does not help), `STS_DEPTH = 64` (>= 2 x 32, status queue reserves a slot per accepted command), `RD_FIFO_DEPTH = 64`.
- The stream FIFOs inside dm_control (`m_axis_*_t*`) still decouple the packet FIFO from the DMA, unchanged.

### 4.3 Reset domain (I9)

`arst_n` (axis) resets dm_control, the ACK counters; `cache_arst_n` resets both kvs_dma. Reason: both DMAs sit behind `cache_pu_rstn` blocks (cache_mux, cache, hbm_mux). `cache_pu_rstn` is released 2-3 cycles after `axis_rstn` (`dpa_lane.sv:276-286`); in the gap `kvs_dma` holds all `cmd/stream tready` low (kvs_dma F17), so dm_control stalls harmlessly if it issues a DM command in that window: `m_axis_*_cmd_tvalid` is held (registered `cmd_done` flags only set on a handshake, `dm_control.sv:534-540`), the stream FIFOs fill without loss, nothing is dropped. In practice this cannot even happen: the input router holds `tready` low until every lane's `cache_pu_rstn` is released (I9, F2), so no packet and no metadata reaches dm_control before the kvs_dma instances are out of reset; the stall path is only a safety net (T4P.19 checks it by forcing a late release). The `kvs_dma` local reset flop adds one more cycle (kvs_dma F17: `tready` low until 1 cycle after the first edge with `axi_resetn = 1`). In the other direction, an `arst_n` assertion alone (without `cache_arst_n`) is not supported (global reset only). The packet reader (`rstn = cache_pu_rstn[0]`) is in the same domain as the DMA it commands. A reset with transactions outstanding is a global event only (kvs_dma A16 sim check).

### 4.4 Burst size on the cache side (D8)

Cache-side `kvs_dma` `MAX_BURST = CACHE_MAX_BURST = max(1, CACHE_LINE_BYTES/64)` = **1 at the default 64 B line**, 2 at 128 B. `kvs_dma` accepts `MAX_BURST = 1` (power of two 1..64, `kvs_dma.sv:196`, `kvs_dma_splitter.sv:134`; `decode_cmd` cap = 1, `kvs_dma_pkg.sv:142`), so every AR has `arlen = 0`, and a burst never crosses a line (splitter window aligned to MAX_BURST beats). The cache itself does not need this: `cache_axi_wrapper` splits every burst into single-beat transactions before the cache (`cache_axi_wrapper.sv:109-150`, `axi_burst_splitter`, `MaxReadTxns = MaxWriteTxns = 2`), which closes the former open question about long bursts; the DMA setting is kept as the lead decided (it also keeps the AXI traffic per transaction equal to the cache's). The mem-side DMA keeps `MAX_BURST = 64`. Assert `CACHE_MAX_BURST` is a power of two in 1..64. T3 and the kvs_dma block TB must run `MAX_BURST = 1` (not yet exercised).

### 4.5 64 B cache block check (lane TB must-test)

Read of the cache RTL for `CACHE_BLOCK_SIZE = 64` (block = one 512-bit beat), `CACHE_SIZE = 32 KB` (`cache_ss_pkg.sv`):
- `cache_axi_wrapper`: `OFFSET_BITS = clog2(64) = 6`, `INDEX_BITS = clog2(32768) - 6 = 9` (`:45-46`); the elaboration check `CACHE_BLOCK_SIZE >= DATA_WIDTH/8` (`:168-169`) holds **with equality**: 64 B is the smallest legal block.
- `cache_filter`: `TAG_BITS = ADDR_WIDTH - 6 - 9 = 17`, `NUM_SETS = 512` (`:130-131`); the tag RAM is 512 entries (`:144`), the reset walk runs to `NUM_SETS-1` (`:291`); invalidation walks `{tag,index}` pages = lines, `PAGE_BITS = 26` (`:135`, `:306-308`), 1 cycle per line, so a 1500 B packet invalidation walks 24 lines (was 12 at 128 B). Each cache transaction is one beat (`arlen = 0`: `m_cache_arlen = r_latched_len`, `:670`), exactly one line, never crossing a block.
- `page_mover`: `PAGE_SIZE = 64` gives `TOTAL_BEATS = 1`, `BURST_LEN = 1`, `TOTAL_BURSTS = 1`, `FIFO_DEPTH = 2` (`:58-68`); the source comment says "A 64B page is a single beat" (`:61`) and the elaboration checks (`:289-299`) pass; `m_src_arlen/m_dst_awlen = 0` (`:153,156`). The port comments "Fixed to 255 (256 beats)" (`cache_subsystem.sv:65,103,141`) are stale. `cache_subsystem.sv:446` requires `PAGE_SIZE == 1 << OFFSET_BITS` (holds).
- `rtl_bram` (cache data): `CACHE_ADDR_WIDTH = OFFSET_BITS + INDEX_BITS = 15`, `NUM_WORDS = 1 << (15 - 6) = 512` words of 512 b (`cache_axi_wrapper.sv:434`, `cache_bram.sv:27-29`).
- No assumption found that breaks at 64 B on paper, but **this configuration has not been simulated by me** and `page_mover` at `BURST_LEN = 1` (FIFO depth 2) is the least-exercised path. Must-tests for the lane TB (T4P.21/T4P.22): `CACHE_BLOCK_SIZE = 64` with `ENABLE_CACHE = 1`: tag-RAM reset walk, hit/miss/dirty-evict/fetch of single-beat pages, back-to-back misses, invalidation of 1..24 lines (modes 00/01), concurrent CE + PW + PR traffic, `kvs_dma` `MAX_BURST = 1` on the cache DMA; then repeat the whole PW/PR suite at 128 B and 256 B (parametric sweep, no hard-coded line size).
- Consequences at 64 B: more line fills for large packets (24 per 1500 B), a header always one line (`hdr <= 64`), finer-grained dirty write-back.


## 5. (B) kvs_dma_axi glue

### 5.1 Role

`kvs_dma_axi` instantiates one `kvs_dma` and exposes it with an `AXI_BUS.Master m_axi` and AMD-named streams (I8). It forwards all `kvs_dma` parameters.

### 5.2 Ports

| Port | Dir | Width | Maps to `kvs_dma` |
|---|---|---|---|
| `axi_clk`, `axi_resetn` | in | 1 | same |
| `m_axi` | `AXI_BUS.Master` | addr = `MEM_ADDR_WIDTH` (32), data 512, id any width, user any | `M00_AXI_1_*` |
| `s_axis_mm2s_cmd_tvalid/tdata/tready` | in/in/out | 1/80/1 | `s_axis_dm_mm2s_cmd_*` |
| `m_axis_mm2s_tvalid/tdata/tkeep/tlast/tready` | out/out/out/out/in | 1/512/64/1/1 | `m_axis_dm_mm2s_*` |
| `m_axis_mm2s_sts_tvalid/tdata/tready` | out/out/in | 1/8/1 | `m_axis_dm_mm2s_status_*` (tkeep/tlast unused) |
| `s_axis_s2mm_cmd_tvalid/tdata/tready` | in/in/out | 1/80/1 | `s_axis_dm_s2mm_cmd_*` |
| `s_axis_s2mm_tvalid/tdata/tkeep/tlast/tready` | in/in/in/in/out | 1/512/64/1/1 | `s_axis_dm_s2mm_*` |
| `m_axis_s2mm_sts_tvalid/tdata/tready` | out/out/in | 1/8/1 | `m_axis_dm_s2mm_status_*` |

Parameters (pass-through, defaults as `kvs_dma`): `MAX_OUTSTANDING_RD/WR, RD_FIFO_DEPTH, MAX_BURST, RD_CMD_Q_DEPTH, WR_CMD_Q_DEPTH, STS_DEPTH, RD_AR_CREDIT`.

### 5.3 Conversion

| AXI_BUS signal | Source |
|---|---|
| `aw_id`, `ar_id` | `ID_W'(M00_AXI_1_awid/arid)`, `ID_W = $bits(m_axi.aw_id)`: zero-extend if >= 4, truncate if < 4. kvs_dma drives constant 0 (I3), so truncation to the 3-bit cache-mux slave port is safe. Sim assertion: `awid == 0 && arid == 0` (every cycle) |
| `aw/ar_addr, len, size, burst, cache, prot` | direct |
| `aw/ar_lock` (1 b), `qos`, `region` | `'0` |
| `aw_atop` | `'0` |
| `aw/ar/w_user` | `'0` (kvs_dma awuser/aruser are constant 0; the 4-bit value is not forwarded because the bus user width is 1) |
| `w_data/strb/last/valid`, `aw/ar_valid`, `b_ready`, `r_ready` | direct |
| `b_id`, `b_user`, `r_id`, `r_user` | ignored (single in-order ID, A6) |
| `r_data/resp/last/valid`, `b_resp/valid`, `*_ready` | direct |

Elaboration assertions: `$bits(m_axi.aw_addr) == kvs_pkg::MEM_ADDR_WIDTH`, `$bits(m_axi.aw_data/ar...) == 512`. No registers in the glue (pure wires; `kvs_dma` registers its AXI outputs).

### 5.4 Where `kvs_pkg` lives (I2, D10)

`hw/reconic/compute/dma/kvs_pkg.sv`:
```systemverilog
package kvs_pkg;
  localparam int unsigned MEM_ADDR_WIDTH = 32;  // lane-internal CE-view address
endpackage
```
No define-based variants (the original kvs_pkg had `__au280__` 36/34; here fixed). `kvs_dma_pkg.sv:9` reads it (its comment "34/36" becomes stale; no code change). Compile order (I11): `kvs_pkg.sv`, `kvs_dma_pkg.sv`, then the rest of `dma/`, `cache_ss_pkg` before `dm_control`. Note for testbench-dev: `dma/tb/run_tb.sh:58-59` expects `kvs_pkg.sv` and `metadata_pkg.sv` in `$RTL_DIR/../..` (= `hw/reconic/`); it needs repointing to `dma/kvs_pkg.sv` and `packet_writer/metadata_pkg.sv`, and the `-d __au280__` runs no longer apply (Q7).

---------------------------------------------------------------------------------------------------

## 6. Reset summary (I9)

| Block | Reset | Notes |
|---|---|---|
| `packet_reader`, both `kvs_dma_axi`, cache_mux, cache, hbm_mux | `cache_pu_rstn` | |
| `dm_control`, ACK counters | `axis_rstn` (`arst_n`) | released before the DMAs; safe, see §4.3 |
| `desc_mux`, `desc_mem` | `desc_mem_reset_n` = `axis_rstn` | released before the PR |

---------------------------------------------------------------------------------------------------

## 7. Test list for testbench-dev

Acceptance per spec item; all with Questa (`COMPILED_LIB_DIR=/work/amotta/sim_libs/questa2023_4`).

### T3 `tb_packet_reader` (DUT: `packet_reader` + `kvs_dma_axi` + AXI slave memory model with a cache-like read serialization option (one read burst at a time, parametric hit/miss latency) + behavioural desc memory with burst-capable AXI slave, parametric latency, `MAX_W_TRANS = 1` write-select behaviour; `dma/tb/kvs_dma_axi_slave.sv` can be reused)

Default config: `MAX_INFLIGHT = 32`, `FETCH_BURST = 8`, `CACHE_LINE_BYTES = 64`, cache DMA `RD_CMD_Q_DEPTH = 32`, `STS_DEPTH = 64`, `MAX_BURST = 1`. Also run with `CACHE_LINE_BYTES = 128` (`MAX_BURST = 2`).

| # | Scenario | Check |
|---|---|---|
| T3.1 | One VALID entry (addr 0x8000_0000, len 64), TX ready | 1 beat, `tkeep` all ones, `tlast`, `tuser_size = 64` on the first beat; bytes == memory; entry ends FREE with addr/len unchanged; **never BUSY** (A9); `cmp_ptr` = 1 (F8) |
| T3.2 | len = 1, 63, 65, 100, 128, 1500, 4096, 9000, 65535 | beat count = ceil(len/64); last `tkeep` = low `len%64` bits (all ones if multiple of 64); popcount sums to len (kvs_dma trims) |
| T3.3 | Not-VALID heads: INVALID, FREE, BUSY | re-read of the same entry with >= 64 cycles between ARs (<= 15 ARs in 1000 cycles); a later VALID is sent within one poll period (F8) |
| T3.4 | 100 consecutive VALID entries posted before start | 100 packets in ring order; `inflight` reaches exactly 32 and never 33 (A7); all entries FREE in ring order |
| T3.5 | Ring wrap: 300 entries over 128 slots, firmware re-arms FREE entries behind the reader | pointers wrap 127 -> 0; no skipped/duplicated packet; no entry read while its write-back is outstanding (hazard §2.11) |
| T3.6 | Bad entries interleaved with good ones (good, len 0, good, `addr+4` (always misaligned), good, addr with bit 31 = 0, good, `addr` = a multiple of 64 but not of `L` when `L > 64`) within one fetch burst and across bursts; also a **good** entry whose len is not a multiple of L (e.g. 1500) | no command/TX beat for the bad ones; they are written INVALID, the good ones FREE, **in ring order**; a bad entry behind a running 1500 B packet is written only after that packet's FREE; the len-1500 entry is sent normally (TX needs no len multiple); `dbg_inv_cnt` = number of bad entries (D18, F8) |
| T3.7 | Descriptor write protocol with a `MAX_W_TRANS = 1` model and a second master doing its own AW/W | W directly after AW without waiting for B; 32 write-backs pipelined (B delayed 40 cycles) do not deadlock; AW rate 1 per 2 cycles (A2) |
| T3.8 | TX back-pressure: ready random 20 % and a 3000-cycle stall with 32 packets queued | no loss; data stable while `valid && !ready`; read FIFO fills and `rready` drops; resumes; write-back only after each packet's status |
| T3.9 | MM2S errors: SLVERR on the 3rd beat of the 2nd of 5 queued packets; DECERR on the first of another run | every packet still has the right beat count and one `tlast`; only the affected entry is written INVALID, the others FREE; `dbg_err_cnt` counts it; status order intact (F8) |
| T3.10 | Status delayed 10 cycles / coinciding with the next packet's first beat | pairing by order stays correct; write-back never before its status |
| T3.11 | Every status word accepted | `sts_tready` always 1, none pending at the end |
| T3.12 | Throughput/latency: descriptor latency {2, 8, 30}, cache-like model hit (6+n) / miss (+100), packet sizes 64 and 1500, 200 packets each | cycles/packet vs §2.8 within +-20 %; also run with `MAX_INFLIGHT = 1` and `FETCH_BURST = 1` to reproduce the rev-1 numbers and report the speedup |
| T3.13 | Reset mid-idle, mid-burst, mid-packet (TB re-initializes the slave models) | outputs low in reset; pointers 0 after; no command without a VALID entry |
| T3.14 | Desc memory preset with VALID garbage | documents the reset precondition (§2.9): the reader would send it; the driver clears desc_mem, so the lane/system TB must clear it before releasing reset |
| T3.15 | Not-VALID in the middle of a burst: 5 VALID, then FREE, then 2 VALID (burst = 8) | exactly 5 packets; the remaining burst beats discarded; after the back-off the re-read starts at entry 5; when firmware makes entry 5 VALID, entries 5-7 are sent once each |
| T3.16 | `kvs_dma_axi` alone: ID, ties, S2MM + MM2S of 300 B through a 3-bit-ID AXI_BUS slave | ID == 0, truncation OK (I3, I8) |
| T3.17 | Fetch burst clamping | bursts never cross entry 127 -> 0; `n = min(free, 8, to ring end)`; with `free = 3` a 3-beat burst; no AR while `free == 0` (no polling traffic with a full window) |
| T3.18 | `tuser_size` per packet: 32 back-to-back packets with distinct lengths (incl. 1-beat packets) | `tuser_size` on every first beat equals its own length; stable through the packet |
| T3.19 | `FETCH_BURST = 1` and `FETCH_BURST = 16` | identical functional results |
| T3.20 | Burst read of the desc port through the real `axi_mux` (MAX_W_TRANS 1, spill) + `rtl_bram` | R beats in order, correct data (closes the "not yet simulated" note of §2.1) |
| T3.21 | Assertions A1-A9 enabled everywhere | no `$error` |

### T4P PW parts (lane-level tests of this document; the lane document's own tests are T4L.x) (full lane, dm_control + dma_packet_writer + cache + HBM model)

| # | Scenario | Check |
|---|---|---|
| T4P.1 | RX packet, ring entry FREE (len = capacity 2048) | VALID entry's `len` == packet size (header + payload), not 2048; addr unchanged (F7, D14) |
| T4P.2 | RING_BASE | RX ring entries read/written only at 0x400..0xBFF (rev: was 0x800..0xBFF); TX ring at 0xC00 untouched by PW (F6, F7) |
| T4P.3 | Bad FREE RX entries: `addr % L != 0`; `addr[31] = 0`; capacity `len % L != 0`; two consecutive bad entries followed by a good one | each bad entry is written INVALID (addr/len unchanged), head advances, **the packet lands in the first good entry** (not dropped, no `OUT_OF_MEM`, `dbg_oom_cnt` unchanged), data and VALID `len` correct; a ring of only bad entries: all become INVALID, then back-off polling (no AR flood), packet delivered after the host re-arms a good entry (D18, F7) |
| T4P.4 | Fit check: packet larger than the capacity of a **good** FREE entry; payload 0 (<= 42 B) | `OUT_OF_MEM` ACK (`dbg_oom_cnt` +1), entry stays FREE, head not advanced, no DMA command (F7) |
| T4P.5 | No FREE entry at head, packet waiting (ring all VALID) | desc AR count over 640 cycles <= 10 (back-off 64); host frees the entry -> packet lands within one back-off period; no AR traffic while no metadata waiting (F7) |
| T4P.6 | **dm_control-level** (TB-enlarged `PKT_FIFO_DEPTH = 1024`, ring all VALID, 1-beat packets driven honouring `metadata_in_ready`) | `ready` falls exactly when `s0_fifo` holds 256 words; none lost; after the ring is re-armed all packets appear in order with right sizes/indices (D19, F2). At lane level (128-beat packet FIFO) the test only checks that `metadata_in_ready` stays high until `s_axis_tready` falls; no `metadata_in_valid && !ready` ever |
| T4P.7 | `metadata_in_ready` low during reset and up to `wr_rst_busy` release (it may fall with no pulse in flight) | no write accepted in reset; no word lost when the router starts right after `cache_pu_rstn` release |
| T4P.8 | Mode 00, size 300 at 0x8000_0000 | one invalidation `[0x8000_0000, 0x8000_012B]` (F11) |
| T4P.9 | Mode 01, `addr=0x8000_0000, size=300, hdr=42` (also with `addr = 0x8000_0000 + k*L`) | exactly one invalidation `[addr + ceil(42/L)*L, addr+299]`, i.e. `[0x8000_0040, 0x8000_012B]` at L = 64 and `[0x8000_0080, 0x8000_012B]` at L = 128, issued after both write statuses and before the VALID write (F7b, D15) |
| T4P.10 | Mode 01, `size = L` and `size = 50` (header-extended line covers the packet) | zero invalidations |
| T4P.11 | Mode 01, `size = L + 1` | one invalidation of exactly one line `[addr+L, addr+L]` |
| T4P.12 | Mode 11 | zero invalidations; data in cache, CE read returns packet (F9) |
| T4P.13 | Stale payload: pass packet A (mode 01, 600 B) into buffer X; packet reader reads X (loads payload lines into cache clean); re-arm X; packet B (mode 01) into X; reader reads X | TX bytes == B, not A (F7b). Run it again with the invalidation disabled by a TB force to prove the test can fail |
| T4P.14 | Invalidation while PR stalled: TX held low during a PR read, mode-00 packet completes | VALID write delayed, resumes when TX released; no deadlock (F11) |
| T4P.15 | ENABLE_CACHE = 0 | `invalid_done = invalid_valid`; scenarios 4.8-4.11 still complete |
| T4P.16 | ACK sink | every WRITE_ACK/OUT_OF_MEM increments `dbg_ack_cnt`; nothing leaves; no overflow with 1000 packets (D9, F13) |
| T4P.17 | IDs | `axim_dm_to_cache` aw/ar id == 0 at 3 bits, `axim_dm_to_mem` id == 0 at 4 bits; no ID-width elaboration error (I3, I4) |
| T4P.18 | Loopback (with the PR) RX -> ring -> TX | bytes identical for sizes 43, 64, 129, 1500, 4000 and modes 00/01/11; TX ring entry FREE after (F8) |
| T4P.19 | Reset ordering: release `cache_arst_n` 3 cycles after `arst_n`; dm_control-level run with a packet offered during the gap (the lane router would block it) | the DM command valid is held, no lost command or beat; packet lands (I9) |
| T4P.20 | Cache-side burst size `max(1, L/64)` | at L = 64 every AR/AW on `axim_dm_to_cache` has `len = 0`; at L = 128 no burst crosses a 128 B boundary (assert in the TB slave) (§4.4) |
| T4P.21 | **64 B cache block must-test** (§4.5), `ENABLE_CACHE = 1`, `CACHE_BLOCK_SIZE = 64` | tag-RAM reset, hit/miss/evict/fetch of single-beat pages, invalidation of 1..24 lines, concurrent CE + PW + PR; no `$fatal` from `page_mover`/`cache_axi_wrapper` checks |
| T4P.22 | Line-size sweep `CACHE_BLOCK_SIZE` in {64, 128, 256}: rerun T4P.1-T4P.20 | identical functional results; alignment checks, invalidation ranges and `MAX_BURST` follow the parameter |

---------------------------------------------------------------------------------------------------

## 8. Spec item coverage

| Item | Where |
|---|---|
| F7 | §3.1, §3.2, §3.3, §3.4; T4P.1-T4P.5 |
| F7b | §3.7; T4P.9-T4P.13 |
| F8 | §2; T3.* ; T4P.18 |
| F13, D9 | §4.2 (ACK counters); T4P.16 |
| I1, D8 | §4.2, §4.4 |
| I2, D10 | §3.6, §5.4 |
| I3 | §5.3; T3.16, T4P.17 |
| I8 | §4.2, §5; T3.16 |
| I9 | §2.8, §4.3, §6; T4P.19 |
| I10 | §3.8, §4.1 |
| D14 | §3.2; T4P.1 |
| D15 | §3.7; T4P.8-T4P.13 |
| D18 | §2.5 (`bad`), §3.3; T3.6, T4P.3 |
| D19 | §3.5; T4P.6, T4P.7 |
| F2 (`metadata_ready` export only) | §3.5, §4.1 |

---------------------------------------------------------------------------------------------------

## 9. Decisions

CONFIRMED (user): TX BUSY write dropped (variant A only); buffer alignment = `CACHE_LINE_BYTES` always (RX FREE: addr, bit 31, capacity multiple of L; TX VALID: addr, bit 31, len != 0); default cache line 64 B and everything parametric; bad RX FREE entry at head is written INVALID, head advances, the packet is retried on the next entry; warm-reset precondition (driver clears desc_mem at load); up to `MAX_INFLIGHT = 32` descriptors/commands in flight.

ASSUMED:
1. PR: `FETCH_BURST = 8` descriptor read bursts, one AR outstanding, discard-and-re-read after the first not-VALID entry; fallback `FETCH_BURST = 1`.
2. PR: slot table indexed by ring idx low bits, `MAX_INFLIGHT` power of two; `ord_q` FIFO of non-skip slots pairs status/`tuser_size` with commands.
3. PR: bad TX entries take a slot flagged skip, no command, written back INVALID in ring order (not immediately).
4. PR: write-backs pipelined (AW, W next cycle, `b_ready = 1`), full 8-byte writes with the captured addr/len.
5. PR: `rresp != OKAY` on a descriptor read counts as not-VALID (stop + back-off); `bresp` errors are only counted.
6. PR: TX path is a combinational pass-through inside `packet_reader` (the lane adds `dpa_axis_skid` after it, round 1 fix M2); `tuser_size` from `ord_len_q[ord_tx]`; no watchdog on a stuck TX; no tkeep trimming (kvs_dma does it).
7. PR: MM2S TAG = 0, debug counters 32 b; firmware writes the tag word last and does not touch VALID TX entries.
8. dm_control: `META_FIFO_DEPTH = 256` (spec value, `>= PKT_FIFO_DEPTH` asserted; never fills at lane level, see §3.5), `metadata_in_ready = !full && !wr_rst_busy`.
9. dm_control: a bad FREE entry costs AR + AW + W + B (INVALID write) and the retry; priority order bad-address check, then fit check, then `ALLOC_DROP`; capacity `len % L != 0` counts as bad.
10. dm_control: mode-01 invalidation range `[hdr_line_end, addr+size-1]`, job carries `inval_start/inval_end` and loses `size[21:0]`/`buf_len`; mode 10 behaves like 00.
11. `dma_packet_writer`: new `cache_arst_n`; `axis_out_*`/`metadata_out*`/`s_axil_*` removed; `dbg_ack_cnt`/`dbg_oom_cnt` added; `AXI_CACHE_*` kept unused; parameters `RING_BASE` (default 'h800), `PR_MAX_INFLIGHT`, `CACHE_MAX_BURST`.
12. `kvs_dma` parameters: mem instance read side minimised; outstanding writes 4; cache instance `MAX_BURST = max(1, L/64)`, `MAX_OUTSTANDING_RD = 8`, `RD_CMD_Q_DEPTH = 32`, `STS_DEPTH = 64`.
13. `kvs_pkg` stub fixed at 32 in `dma/`.
14. Performance constants of §2.8 (`L_dr = L_dw = 8`, 7 cycles per cache hit beat, `L_fill = 100`) are estimates, not measurements.

### Review round 1 fixes

- **M1** `dm_control`: every packet with a non-empty invalidation range (modes 00/10 whole range, mode 01 payload range) is invalidated also **before** its mem DM command (state `S3_PREINV`, same range as the post-write invalidation, `invalid_valid/done` handshake unchanged), so a stale dirty line can no longer be evicted over the new data; the post-write invalidation stays and removes lines refilled in between. Mode 11: none. The invalidation port is shared with Stage 3: `S3_CMD` enters `S3_PREINV` only while the completion FSM is not in `C_STS`/`C_INVALIDATE`, and `C_STS` holds (takes no status) while `S3_PREINV` is active.
- **M2** TX timing: `packet_reader` keeps `ord_len_q[]` written at command issue, `tuser_size` comes from `ord_len_q[ord_tx]` (one array read instead of two chained); `dpa_lane` registers the TX stream in a `dpa_axis_skid` (PR reset).
- **m1** `RingFits` assertion computed in 64 bit (was always false: `2 ** 32` overflowed).
- **m2** a FREE RX entry with `len == 0` is a bad entry (written INVALID, head advances, packet retried).
- **m3** `mode01_payload` reuses the `hdr_ext_bytes >= packet_size` compare instead of a second compare on `cache_bytes` (equivalent: `cache_bytes < packet_size` iff not full-packet and `hdr_ext_bytes < packet_size`).
- **Nit** `packet_reader`: after a not-VALID stop and back-off the re-poll fetches one entry; full bursts resume once an entry is VALID. `MAX_INFLIGHT` outside a power of two in 2..64 now stops elaboration with a clear `$fatal`.

## 10. Open questions (none blocks the design; ordered by risk)

1. **64 B cache block (§4.5).** On paper nothing breaks (OFFSET_BITS 6, 512 sets, `page_mover` single-beat pages, burst splitter in front of the cache), but the configuration is unsimulated and `CACHE_BLOCK_SIZE = 64` sits exactly at the wrapper's minimum (`cache_axi_wrapper.sv:168`). Must-test T4P.21/T4P.22 in the lane TB. The change of `cache_ss_pkg::CACHE_BLOCK_SIZE` 128 -> 64 is an RTL step (not done here); `cache_ss_pkg::CACHE_BLOCK_SIZE_SIM` (256) is unused.
2. **MM2S error after the packet started** cannot be flagged on TX: entry INVALID + counter. Confirm acceptable.
3. **Descriptor write atomicity.** CE stores are 32 b: the tag word must be written last on both rings; and the CE must not modify VALID TX entries (firmware owner to confirm both).
4. **Testbench packaging:** `dma/tb/run_tb.sh:58-59` expects `kvs_pkg.sv`/`metadata_pkg.sv` two levels above `dma/` and `__au280__` runs; repoint, and re-run the kvs_dma block TB at `MEM_ADDR_WIDTH = 32` and `MAX_BURST = 1`.
5. **Lane agent coordination:** `cache_arst_n`, `metadata_in_ready`, MM2S ports, removed `axis_out_*`/`metadata_out*`/`s_axil_*`, ID widths 4 (`axim_dm_to_mem`) and 3 (`axim_dm_to_cache`, `axim_pr_to_desc`), `RING_BASE`/`PR_MAX_INFLIGHT`/`CACHE_LINE_BYTES` constants from `dpa_pkg`/`cache_ss_pkg`.
6. **Descriptor burst reads.** `axi_mux` has no read-outstanding limit and `axi_to_mem` handles INCR bursts by construction, but 8-beat reads on `desc_mux`/`rtl_bram` are unsimulated (T3.20, T4P). Fallback `FETCH_BURST = 1`.
7. **Read/write fairness at the cache.** The cache accepts an AR and an AW in the same cycle only if both FSMs are IDLE (`cache_filter.sv:406,530`); with 32 queued reads the PW S2MM writes get a slot only when the read FSM idles; check RX latency in the loopback test with both directions busy.
8. **Large-packet TX throughput** is cache-bound (~7 cycles/beat on a hit, ~107 per line on a miss, §2.8); not addressable in this block.

Resolved by the user or by code reading: BUSY drop, alignment (neighbour-line invalidation hazard disappears because buffers own whole lines), bad RX entry policy, warm-reset ring state, cache burst support (burst splitter).

### 3.7a Pre-write invalidation range in mode 01 (rev: collide fix)

Problem found with the N-way cache (W >= 2): the pre-write invalidation (`S3_PREINV`, M1) used the post-write range, which in mode 01 starts at `hdr_line_end`, so the header line was never dropped. A dirty copy of it left by an earlier mode-11 (or CE-written) use of the buffer could be evicted by an unrelated write miss after the mem DM write landed, putting the old bytes over the new HBM data (the cache itself stayed coherent; the HBM image of the header was stale).

Change (`dm_control.sv`): the pre-write range is `[addr, addr + size - 1]` for every packet that goes to memory (`preinv_needed = mem_only`, registered in stage B; `preinv_start_q <= s3_op.addr`, `preinv_end_q <= inval_end32`). The post-write range (`inval_start32`, `needs_invalidate`, the `cmpl_job_t` fields) is unchanged: mode 00/10 `[addr, end]`, mode 01 `[hdr_line_end, end]` (never the new header line), mode 11 none. Consequences:
- Mode 01 with the line-extended header covering the packet (`size <= cache_bytes`) now has one invalidation (pre only, whole packet = header lines) instead of none; otherwise two, the first `[addr, end]`, the second `[hdr_line_end, end]`.
- Examples (`hdr = 42`, `addr = 0x8000_0000`, L = 64): `size=300`: pre `[0x8000_0000, 0x8000_012B]`, post `[0x8000_0040, 0x8000_012B]`; `size=65`: pre `[0x8000_0000, 0x8000_0040]`, post `[0x8000_0040, 0x8000_0040]`; `size=64` or `50`: pre `[addr, addr+size-1]` only. L = 128: `size=300`: pre `[0x8000_0000, 0x8000_012B]`, post `[0x8000_0080, 0x8000_012B]`.
- Ordering: dropping the old dirty line is safe because the buffer was re-armed (its previous packet is fully consumed); `S3_PREINV` completes before `S3_STREAM`/the DM commands, so the header write through the cache allocates a fresh line. The `S3_CMD`/`C_STS`/`C_INVALIDATE` interlock is unchanged (`C_STS` holds only when its own job invalidates, while `S3_PREINV` is active). Timing: the start register already existed; no new adder.
- Mode 11 has no symmetric problem: it writes every byte through the cache only (no memory write to race with), a stale dirty or clean line is merged by the cache write, and the bytes outside the packet are not part of its image.
- T4P.9-T4P.11 expectations: the post-write range is as before; the pre-write range is the whole packet; T4P.10 (`size = L`, `size = 50`) now sees one invalidation `[addr, addr+size-1]` (pre only) instead of zero.

### 3.8 Ring layout rev: 256 RX / 128 TX entries (user request)

The lane desc_mem window stays 4 KB: mailbox `0x000-0x07F`, job area `0x080-0x3FF` (896 B, was `0x080-0x7FF`), RX ring `0x400-0xBFF` (256 x 8 B), TX ring `0xC00-0xFFF` (128 x 8 B). Descriptor format and tag protocol unchanged.
- `desc_pkg::NUM_DESCRIPTORS` is split into `NUM_RX_DESC = 256` and `NUM_TX_DESC = 128`. `dm_control` and `packet_reader` take `NUM_DESC` (defaults the RX / TX count; the lane passes `dpa_pkg::DESC_RX_RING_ENTRIES` / `DESC_TX_RING_ENTRIES`); all index widths are `$clog2(NUM_DESC)` (RX 8 b, TX 7 b). `PR_MAX_INFLIGHT = 32` still satisfies 2..`NUM_DESC`/2 = 64.
- dm_control `desc_byte_addr` was `RING_BASE | idx << 3`, exact only for a ring aligned to its size; the 2 KB RX ring at 0x400 is not, so it is now `RING_BASE + (idx << 3)` (an 11-bit add of a constant). The `RingBaseAligned` assert is relaxed to `RING_BASE % 8 == 0`, plus `NUM_DESC` power of two and `RingFits`.
- RX and TX entries no longer pair by index. The loopback firmware (descriptors_test, coherence_test) keeps an RX scan index, a TX producer index and a TX-slot -> RX-slot map: it posts the next VALID RX entry (in ring order) to the next free TX slot; when `TX[c]` becomes FREE/INVALID it re-arms the mapped RX entry. An INVALID RX entry (bad FREE entry invalidated by the PW) is re-armed directly and posts nothing, so a skipped RX entry no longer stalls the TX path (T4L.11 inverted: all packets must come out).
- Buffers stay per RX slot: `BUF(i)` for i in 0..255, 2 KB stride from `0x8010_0000` (512 KB, up to `0x8017_FFFF`; the payload image is at `0x8001_0000`, the stack below `0x8008_0000`). Testbenches that reuse buffers (`nbuf` < 256) must limit the packets in flight to `nbuf` (up to 256 packets can be in flight now).

