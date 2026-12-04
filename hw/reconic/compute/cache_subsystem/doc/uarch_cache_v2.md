# uarch: DPA lane cache v2 (line splitter, skip refill on full-line writes, 32 misses in flight)

Status: approved by the user (2026-12-04). Estimates (latency, resources, timing) are not yet measured.
Predecessors: ../../dpa/doc/uarch_tagram_mbox.md (BRAM tag RAM, flush pipeline; kept where not superseded here).

## Decisions
- CONFIRMED (user): direct-mapped (associativity deferred); skip the refill on full-line writes; several requests in flight, `N_MSHR = 32` (parametric); responses to clients in request order (a hit may wait behind an older miss); on the memory side several outstanding transactions with the same AXI ID (SmartConnect → RAMA per HBM channel, hbm_multichannel.tcl:476-497, in order per ID); burst splitter widened to cache-line granularity; native 250 MHz data array (replaces the 125 MHz rtl_bram + axi_mux + axi_cdc + axi_to_mem + page_mover path); packet writer cache-side kvs_dma `MAX_OUTSTANDING_WR` 4 → 16 (dma_packet_writer.sv:217); RAMA outstanding limit left as is (performance-only).
- SPEC (kept contracts): invalid_valid held until a 1-cycle invalid_done; invalidation clears valid and dirty (drop, no write-back); invalidation starts only when the cache is drained (nothing in flight, all write-backs acknowledged by B); an eviction counts as done only after its B; AR/AW fairness (prefer_w_q); flat BRAM tag storage; cache_axi_wrapper ports, parameters and ID widths unchanged (s_axi ID = CacheIdWidth 4; m_axi_mem ID 4, AR id 4'b0010, AW id 4'b0001, as today cache_subsystem.sv:387-388,442-443); 250 MHz on xcu55c-2L, ≤ ~6-8 logic levels.
- Lead decisions: keep page_mover.sv / cache_bram.sv as files (no longer instantiated by the cache; rtl_bram still used by desc_mem); HBM rresp/bresp errors ignored as today (sim assertion flags them); WRAP bursts accepted and split into single beats (today SLVERR); fill buffer sized for all misses: `N_MSHR × BPL` beats (not 32 beats), BRAM or LUTRAM per synthesis; the `cacheroom +force_cache_room` xfail test must be enlarged so it still hangs with the gate defeated (cache part > W FIFO + write-back buffering).
- ASSUMED (designer): `N_ROB = 64`; W FIFO `D_W = min(N_MSHR×BPL, 64)` beats; write-back data/address FIFOs 32 lines; R FIFO 8; B FIFO 4; `SEQ_W = clog2(N_MSHR)+2 = 7`; tag written on every lookup; the W burst is buffered before the lookup (exact full-line decision); B is returned once the array write is decided; requests waiting in ARQ/AWQ are held during an invalidation.
- Also in scope (Xcelium portability, equivalent rewrites): cache_axi_wrapper.sv:383 (interface instances in a `{}` concatenation; rewritten anyway), dm_control.sv:111-112 (`axim_desc.AXI_ADDR_WIDTH/DATA_WIDTH` in a localparam → `$bits(axim_desc.aw_addr)` / `$bits(axim_desc.w_data)`).

## 0. Files
| File | Change |
|---|---|
| cache_axi_wrapper.sv | axi_burst_splitter → cache_line_splitter (same struct ports). Remove axi_mux_intf, BUFGCE_DIV, BRAM reset sync, axi_cdc_intf, rtl_bram instance and the m_cache / m_pm_to_cache / mux_to_cache(_cdc) buses. Keep i_mem_cut, m_mem tie-offs, module ports and parameters. |
| cache_subsystem.sv | Rewired. Keep s_axi_*, m_axi_mem_*, invalid_* ports. Remove m_axi_cache_* / m_axi_pm_to_cache_* ports (only user is the wrapper). New params N_MSHR, N_ROB. |
| cache_filter.sv | Rewritten: input queues, AR/AW arbiter, tag RAM, lookup pipeline S0-S3, reset/flush FSM (kept), credits, invalidation handshake. Exports probe signals (§10). |
| new cache_line_splitter.sv, cache_wbuf.sv, cache_exec.sv, cache_mem_if.sv, cache_data_ram.sv | §3-§8 |
| cache_ss_pkg.sv | add CACHE_N_MSHR = 32, CACHE_N_ROB = 64 |
| packet_writer/dma_packet_writer.sv | cache kvs_dma MAX_OUTSTANDING_WR = 16 |
| packet_writer/dm_control.sv | :111-112 Xcelium fix only |

## 1. Geometry (32 KB, direct-mapped, 32-bit address, 512-bit beats)
| | L=64 | L=128 | L=256 |
|---|---|---|---|
| OB / IB / TB | 6 / 9 / 17 | 7 / 8 / 17 | 8 / 7 / 17 |
| BPL (beats per line) | 1 | 2 | 4 |
| beat field L_BB = max(1, OB-6) | 1 (always 0) | 1 | 2 |
| data word address {idx, beat} | 9 b | 9 b | 9 b |
Tag entry (flat): `{valid, dirty, wbseq[SEQ_W], tag[TB]}` = 26 b, one RAMB18 for every L: `(* ram_style="block" *) logic [L_TE_W-1:0] tag_ram [NUM_SETS]`.

## 2. Block diagram
```
s_axi (ID 4) ─► cache_line_splitter ─► cache_subsystem
   AR ─► ARQ(2) ─┐
   AW ─► AWQ(2) ─┤ arbiter (prefer_w_q) S0 → tag RAM (RAMB18, read lat 2) S1 → S2 decide → S3 push
   W  ─► cache_wbuf (W FIFO + winfo)          │ ROB push (credit)          │ FRQ push (fills)
                                              ▼                             ▼
          cache_exec: ROB(64) → beat sequencer ─► cache_data_ram (SDP 512x512, lat 2)      cache_mem_if: FRQ(32) → AR
                      R FIFO(8) ─► s_axi R (in order)                                       FB (N_MSHR×BPL beats) ◄─ R
                      B FIFO(4) ─► s_axi B (in order)                                       WB data/addr FIFOs → AW/W
m_axi_mem ─► i_mem_cut ─► hbm_mux ─► i_dram_remap ─► HBM (SmartConnect → RAMA)              B → wb_ack_ptr
```

## 3. cache_line_splitter (replaces axi_burst_splitter, same ports)
Params ADDR_WIDTH, DATA_WIDTH, ID_WIDTH, LINE_BYTES, MAX_PARENTS = 64, axi_req_t, axi_resp_t; ports clk_i, rst_ni, slv_req_i, slv_resp_o, mst_req_o, mst_resp_i.
- AR: `ar_busy_q`, `ar_q = {id, addr, rem[7:0], size, burst}`. Parent accept `arready = !ar_busy_q && !rinfo_full`, push rinfo {len}. Child registered (cycle after accept): full-size INCR (size == 6, INCR): `child_len = min(rem, BPL-1-addr[OB-1:6])`; else 0. Next addr: INCR aligned(addr) + ((child_len+1) << size); FIXED unchanged; WRAP per AXI A3.4.1 (mask = ((len+1) << size) - 1). `rem -= child_len+1`, parent done on underflow.
- R: `rlast_out = (r_cnt_q == rinfo.head.len)`, pop rinfo on the last beat; rresp per beat; core rlast ignored; 2-entry skid (+1).
- AW/W/B: AW children as AR; per child push wlen (W child-length FIFO, depth 8) and last_child (child-B FIFO, depth 128, 1 b); child generation stalls if either is full. W: `wlast_out = (w_cnt == wlen.head)`, pop then; skid (+1). B: OR the bresp of child Bs; on last_child emit one B with the parent id; registered (+1).
- Every child stays in one line: len ≤ BPL-1, len > 0 only for full-size INCR. Up to 64 parents per direction outstanding.

## 4. Input side
- ARQ/AWQ: 2-entry FIFOs, registered heads, ready = !full. AR entry {id, addr, len[L_BB-1:0]}; AW entry adds `geom_full = (addr[OB-1:0] == 0) && (len == BPL-1) && (size == 6)` (registered).
- cache_wbuf: W FIFO D_W beats × 576 b (wdata + wstrb), LUTRAM, registered FWFT head, wready = !full. winfo FIFO D_W × 1 b: on the wlast handshake push `all_full = AND(&wstrb)` over the burst's beats. `burst_avail_q = winfo count != 0` (registered). Exports w_head {data, strb}, w_valid, w_pop (exec); burst_avail, burst_full_head, burst_pop (filter S0).

## 5. Lookup pipeline (cache_filter), one request per cycle
S0 accept:
```
elig_ar = arq_v && !blk(arq.idx)
elig_aw = awq_v && burst_avail && !blk(awq.idx)
blk(i)  = (s1_v && s1.idx == i) || (s2_v && s2.idx == i) || (tag_wr_en_q && tag_wr_addr_q == i)
accept only if tag_ram_state == READY && !invalid_valid && rob_ok_q && fill_ok_q && wbc_ok_q
```
Both eligible: prefer_w_q picks (the one not served last). On accept: tag read address = idx; pop the queue (and burst_pop for AW); reserve 1 ROB, 1 fill, 1 WB credit; S1 = {is_wr, id, tag, idx, lo = addr[OB-1:6], hi = lo + len, full = geom_full && burst_full_head}.
S1: tag read in flight. S2 (tr = tag_rdata):
```
hit      = tr.valid && tr.tag == s2.tag
vdirty   = tr.valid && tr.dirty && !hit
fill     = !hit && !(s2.is_wr && s2.full)
tag_wr_d = {1, s2.is_wr | (hit & tr.dirty), vdirty ? wb_dec_ptr_q : tr.wbseq, s2.tag}
```
Tag written on every lookup through the registered write port (lands end of S3). If vdirty, wb_dec_ptr_q++ at the end of S2. Register to S3: hit, fill, vdirty, vtag = tr.tag, k1 = tr.wbseq, dec_b = wb_dec_ptr_q (before this increment).
S3: push ROB `{is_wr, id, idx, lo, hi, b_start = hit ? lo : 0, nb = hit ? hi-lo : BPL-1, hit, fill, vdirty, vtag}`; if fill push FRQ `{line = {tag, idx}, wait_v = inwin(k1, wb_ack_ptr, dec_b), wait_seq = k1}` with `inwin(k,a,d) = ((k-a) mod 2^SEQ_W) < ((d-a) mod 2^SEQ_W)`; return the fill credit if !fill, the WB credit if !vdirty.
Credits (sync reset to max; *_ok_q registered): rob N_ROB (taken S0, back at ROB retire); fill N_MSHR (S0; back at S3 if !fill, else when exec retires the fill entry); wbc N_MSHR (S0; back at S3 if !vdirty, else on the write-back's B).
Reset/flush FSM: as ../../dpa/doc/uarch_tagram_mbox.md §1.3-1.4; the flush writes {0, 0, tr.wbseq, tr.tag}.
Invalidation start: `READY && invalid_valid && !invalid_done_reg && drained`, `drained = rob_cred == N_ROB && fill_cred == N_MSHR && wbc_cred == N_MSHR && !tag_wr_en_q` (S1-S3, ROB, FRQ empty, fill data consumed, all write-backs acknowledged).

## 6. Full-line skip
A write enters S0 only after its whole W burst is in the W FIFO. `full = line-aligned && len == BPL-1 && size == 6 && all strobes of all beats set`; `fill = !hit && !(is_wr && full)`. A partial write miss refills and merges per byte at execution (`strb ? W : fill`). Packet tails (tkeep-trimmed) therefore refill correctly; at L=64 every full beat skips the refill. Cost: BPL cycles of W latency before the lookup.

## 7. cache_exec (in-order executor)
ROB N_ROB = 64, LUTRAM + registered head (written end of S3, head at S3+1 if empty; pop at t → next head at t+1).
Per beat at t: `b = head.b_start + boff_q`, `last = (boff_q == head.nb)`, `inr = (b >= lo && b <= hi)`; `rd = hit ? !is_wr : vdirty`; `wr = is_wr || !hit`; `uw = is_wr && inr`; `mr = !is_wr && inr`.
Write data / byte enables: fill & uw → merge(fb, w, strb), all ones; fill & !uw → fb, all ones; no fill (write hit or full-line write miss) → w, `hit ? strb : '1`. R source: array (read hit) or fb bypass (read miss).
```
go = head_v && (!fill || fb_v) && (!uw || w_v) && (!mr || r_cred != 0)
     && (!(vdirty && !hit) || wbd_cred != 0) && !(last && is_wr && bfifo_full)
     && !(rd && wr_q1.en && wr_q1.addr == {idx, b})        // 1-bubble collision stall
```
On go: pop FB if fill; pop W if uw; r_cred-- if mr; wbd_cred-- if victim; boff++, or on last: pop ROB, push {id} to the B FIFO if is_wr, push {vtag, idx} to the WB address FIFO if vdirty, pulse fill_retire if fill.
Pipeline: t decision; t+1 rd_addr_q to port B, wr_q1; t+2 wr_q2 to port A (written end of t+2); t+3 doutb valid → R FIFO (rsrc_q3 ? doutb : byp_q3, + {id, last}) or WB data FIFO ({doutb, last}); t+4 R FIFO head → s_axi_rvalid. The victim read (t+1) always precedes the new write of the same word (t+2); bypass data goes through byp_q1..q3 to stay in order.
R FIFO 8 × 517 b, r_cred 8 (+1 per s_axi R handshake); B FIFO 4 × ID (bresp OKAY); wbd_cred 32 (+1 per m_axi_mem W handshake).
cache_data_ram: xpm_memory_sdpram, MEMORY_SIZE 262144, WRITE_DATA_WIDTH_A 512, BYTE_WRITE_WIDTH_A 8, READ_DATA_WIDTH_B 512, ADDR_WIDTH_A/B 9, READ_LATENCY_B 2, MEMORY_PRIMITIVE "block", CLOCKING_MODE "common_clock", WRITE_MODE_B "no_change", MEMORY_INIT_PARAM "0" (8 RAMB36). Same-address read+write in one cycle never happens (SVA).

## 8. cache_mem_if
- FRQ N_MSHR × ~34 b, LUTRAM, registered head with sticky wait_v (clears when `!inwin(wait_seq, wb_ack_ptr, wb_dec_ptr)`, never sets again). AR register load when `head_v && !wait_v && (!arvalid_q || arready)`: araddr {line, OB'0}, arlen BPL-1, arsize 6, INCR, arid 4'b0010.
- FB: N_MSHR × BPL beats × 512 b (lead decision), registered head; `rready_q <= fb_cnt_next <= depth-2`.
- Write-back: WB data FIFO 32 lines × BPL beats × 513 b; WB address FIFO 32 × line address. `lines_ready++` when a beat marked last is pushed. AW register load when lines_ready > aw_issued and the address head is valid: awlen BPL-1, awid 4'b0001. `w_allowed` +1 on AW load, -1 on wlast; `wvalid = data_v && w_allowed != 0` (W never waits for AWREADY); wstrb '1; wlast on beat BPL-1. AW issued only with the whole line buffered: the cache never holds the hbm_mux W lane while waiting for data.
- B: bready = 1; each B: wb_ack_ptr++, WB credit back to the filter. Errors ignored (sim assertion).

## 9. Reset
Sync reset: tag_ram_state = RESET, reset_i, flush_page, invalid_done_reg, prefer_w_q; valid bits (ARQ, AWQ, S1-S3, tag_wr_en_q, fl_v1/2, ROB, FRQ, FB, W, winfo, R/B FIFO pointers); counters (credits to max, wb_dec_ptr = wb_ack_ptr = 0, boff, lines_ready, aw_issued, w_allowed, splitter counters/FIFOs); AXI valid registers. Not reset: data pipeline registers, LUTRAM bodies, tag/data arrays. The reset walk writes wbseq = 0.

## 10. Probe signals for the testbenches (stable names, exported from cache_filter / cache_exec)
s2_v_q, s2_q.{is_wr, id}, s2_hit, s2_vdirty, s2_fill, rob_cnt, fills_out, wb_out, tag_ram_state, plus the flat tag_ram array.

## 11. Timing (L=64; c0 = handshake at cache_subsystem s_axi; wrapper +1 in, +1 out; H_rt = m_axi_mem arvalid → first rvalid ≈ H_hbm + 4)
| Case | Timeline |
|---|---|
| Read hit | S0 c0+1, S1 +2, S2 +3, S3 +4, decision +5, addr +6, doutb +8, rvalid +9 (wrapper AR→R 11; today ~20). Multi-beat +1/beat. |
| Write hit / full-line write miss | decision c0+5 (B push, victim read same decision), bvalid +6, array written end of +7. Dirty victim: WB FIFO +8, AW/W on m_axi_mem +10. L=128/256: bvalid = c0 + 2·BPL + 4. |
| Clean read miss | FRQ push +4, arvalid +6, R +6+H_rt, decision +7+H_rt, rvalid +11+H_rt (~57 wrapper; today ~95). |
| Dirty read miss | as clean; victim read at the same decision; AW/W +12+H_rt; client not delayed. |
| Partial write miss | S0 = W complete + 1; arvalid S0+5; decision S0+6+H_rt (merge); bvalid S0+6+H_rt+BPL. |
| Back-to-back misses, different sets | S0 +1,+2,+3; arvalid +6,+7,+8; overlapping latencies. |
| Miss then hit | hit waits: decision c0+8+H_rt, rvalid c0+12+H_rt. |
| Same set X then Z | Z blocked 3 cycles (S1, S2, tag write); Z's victim = X, read at Z's execution after X's write. |
| Re-fetch of an evicted dirty line | FRQ wait_v on WB(X): AR the cycle after wb_ack_ptr passes it. |
| Invalidation with requests in flight | S0 blocked from invalid_valid; flush starts the cycle after drained; FLUSHING, FLUSH_DRAIN (3), 1-cycle invalid_done. |

## 12. Hazards
H1 tag RAW same set: S0 blk (≤ 3 bubbles). H2 pending reset/flush tag write: same index compare. H3 data RAW/WAR/WAW: in-order execution. H4 victim read vs new data same slot: read t+1, write t+2. H5 BRAM same-address read+write: wr_q1 compare stall. H6 hit on a line with pending fill: tag written at allocation + in order. H7 two misses one set: allowed (H1 + in-order victim reads). H8 fill of X vs pending write-back of X: per-set wbseq, FRQ head waits for that B. H9 write-back of X vs older fill of X: impossible (victim read after the fill is consumed). H10 write-back vs write-back same line: same AWID. H11 invalidation vs in-flight work: drained first. H12 W/AW association: in-order W FIFO + winfo. H13 R order array vs bypass: common 3-stage alignment. H14 overflow: credits at S0. H15 narrow multi-beat: splitter makes single beats. H16 wbseq wrap: spurious waits only on older write-backs (sticky wait_v). H17 false "not pending": window ≤ 32 < 128.

## 13. Deadlock
D1 lane circular wait (mem DM vs cache write-back on the hbm_mux W lane): the cache issues AW only with the line buffered and W follows immediately; the dm_control cache_room gate stays required and sufficient. D2 FRQ waits only on older write-backs. D3 with the fill buffer full, the ROB head is the oldest fill and its data is buffered. D4 W FIFO ≥ BPL. D5 client R back-pressure stalls the ROB and delays invalidation (stall, not deadlock). D6 WB data drains independently. D7 HBM outstanding caps only back-pressure.

## 14. Limits below 32 on the HBM path (from the design review)
Removed: axi_burst_splitter Max*Txns 2, axi_cdc LOG_DEPTH 3. Kept: kvs_dma cache RD 8 (WR now 16); CE axi_dw_converter AXI_MAX_READS 4 (CE only); cache_mux / hbm_mux MAX_W_TRANS 1 (W-lane serialization); BD port 32 outstanding shared with the PW mem DMA; RAMA at defaults (possibly 8; left as is by the user).

## 15. Estimates (not measured)
PW write cost per line today ~118 cycles (L=64, 1 KB). New: L=64 ~2 cycles (cache), L=128 2-3, L=256 4-5; cache ceiling ~35-40 cycles per 1 KB packet. Loopback estimate: 256 B ~2-3.4 Gb/s (today 0.61), 1 KB ~8-14 Gb/s (today 0.90); then the CE loop limits. CE store AW→B ~13-15 cycles unless behind a miss (today ~111). Resources: 8 RAMB36 data + 1 RAMB18 tag; LUTRAM ~1.3-1.7k LUT plus the fill buffer; logic ~3-4k LUT, ~8k FF; ~10k FF removed. Paths to watch: S0 compares → arbitration → tag address (~5 levels); S2 compare → tag write/S3 (~5); exec go → pops/credits (~6, precompute per-beat flags in the ROB); inwin subtract (~4, at S3 and FRQ head); splitter child_len (~4, registered).

## 16. Tests
Existing guards: stale, collide, modes (F7b, pre/post invalidation); cacheline L=64/128/256; arbrace; cacheroom (enlarge the force_cache_room case); coh*; loop_*, bp_stall; stalego; perf/prof probes (update to §10 names: tb_dpa_lane.sv:228-249, tb_dpa_lane_perf.svh:147-153, tb_dpa_lane_prof.svh:14,299-306).
tb_cache_filter.sv loses its interface (page-mover ports): port TESTs 1-11 to a new tb_cache_subsystem.sv with an AXI HBM model (count HBM AR/AW instead of fetch/evict).
New unit tests (L=64/128/256): N1 full-line write miss → no HBM AR, dirty victim → 1 AW with old data; N2 partial tail → fill + byte merge; N3 multi-beat line with one partial beat → refill; N4 32 misses to different sets, HBM latency 200 → ≥ 31 AR outstanding, R in order; N5 miss then hits: order and wait; N6 same-set X then Z: write-back carries X's data; N7 dirty X evicted then re-read: AR(X) only after B(WB X) with B delayed 500; N8 read of a write miss waiting for its fill returns merged data; N9 invalidation with 32 misses in flight: flush after the last B, no AW of invalidated lines, 1-cycle done; N10 write then immediate read same word (SVA); N11 splitter: len 0..255, line crossings, narrow, FIXED, WRAP, rlast, one B per burst with OR'ed bresp; N12 random ready on client R/B and HBM AR/AW/W; N13 saturated AR+AW, no starvation; N14 stale tag across reset; N15 ROB/credit exhaustion; N16 W before AW.
Lane: new `fullline` test (64·k-byte packets → zero cache HBM AR; sizes 65/127 → one fill per tail); run_profile.sh before/after at L=64/128/256.
SVA: credits in bounds; ROB push never refused; no same-address read+write in one data-array cycle; m_axi_mem AW only with lines_ready > 0; !(FLUSHING && !drained); inwin true ⇒ ack pointer has not passed the seq; splitter child len ≤ BPL-1 and inside one line; W beats per burst == awlen+1.

## 17. Index hash
Packet buffers sit at a power-of-two stride (2 KB), so plain modulo indexing maps 8 buffers onto each set and uses only 16 slots of the cache. The set is therefore hashed with the tag.
- **Parameter**: `cache_ss_pkg::CACHE_INDEX_HASH` (bit, default 1; compile-time override `+define+CACHE_INDEX_HASH_DEFAULT=0`). 0 = exactly the plain mapping `set = addr[OB +: IB]`.
- **Function**: `set = idx ^ fold(tag)`, idx = addr[OB +: IB], tag = addr[ADDR_WIDTH-1 : OB+IB], `fold(tag)` = XOR of the tag split into IB-bit chunks starting at tag bit 0 (last chunk zero padded). Package functions `cache_fold_tag(tag, ib)`, `cache_set_hash(tag, idx, ib)` and `cache_idx_unhash(tag, set, ib)` (the same XOR: for a fixed tag the map idx -> set is a bijection and an involution). Arguments are right-aligned 32-bit/16-bit vectors (`CACHE_MAX_IB` = 16 index bits max) and `ib` is a constant at every call site (synthesizable loop; for the N-way follow-up pass IB = log2(32K/(L*WAYS))).
- **Stored tag**: the full unhashed tag. Line address = `{tag, set ^ fold(tag)}`.
- **Where applied**: (a) cache_filter: the hashed set is computed when a request is pushed into the ARQ/AWQ and stored in the queue entry (`set` field); `arq_idx`/`awq_idx` (tag RAM read address, hazard compares blk_ar/blk_aw, S1/S2 `idx`, tag write address) are that field. Logic depth added on the S0 path: none (the XOR sits before the queue register, on the s_axi_ar/awaddr input path: one LUT level: the lowest set bits XOR the index bit with one bit of each tag chunk: 3 inputs at L=64 (IB=9, 2 chunks), up to 4 inputs at L=128/256 (IB=8/7, 3 chunks); the tag is 17 bits at WAYS=1 for every L, 17..20 with the ways of uarch_cache_ways.md). (b) frq_line (fill AR address) = `{s3_q.tag, s3_q.idx ^ fold(s3_q.tag)}`, one XOR level after the S3 register. (c) cache_exec victim line `wba_line <= {vtag, rob_h.idx ^ fold(vtag)}`, one XOR level after the ROB head register. (d) Invalidation flush walk: it runs over the lines {tag, index} of the range, so the tag RAM address of a line is its hashed set (`flush_set`, registered into fl_idx1/2 for the tag write); the walk order and timing are unchanged. The tag RAM reset walk is per set and unchanged.
- **Probes**: `s2_q.idx` / `s3_q.idx` / `rob_idx` are now the hashed set.
- **Tests**: tb_cache_subsystem `A(tag, set, off)` builds an address with the given tag in the given physical set; `AR()` is the raw address (invalidation ranges are address ranges); new tests h1 (hash bijection, 128 buffers 2 KB apart use 128 sets, DUT conflict counts) and h2 (random data integrity over many tags). `run_tb_cache_subsystem.sh -H 0` selects the plain mapping. Lane TB: `alias_addr()`; firmware: `dpa_cache_alias()` in `sw/dpa/platform/dpa_desc_map.h`.
