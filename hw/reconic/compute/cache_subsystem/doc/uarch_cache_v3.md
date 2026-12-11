# Lane cache v3: out-of-order hits across AXI IDs (uarch, delta on v2 + ways)

Status: design (three-queue version, review rounds 1-2 applied), approved by the user for implementation (2026-12-10), not implemented. This is a delta on `uarch_cache_v2.md` (v2) plus the ways extension `uarch_cache_ways.md` (ways). Anything not named here stays as in v2/ways. All latency, logic-level and resource numbers are estimates, not measured.

Motivation: `cache_v2_measured_behaviour.md` (a CE store hit waits ~28 cycles behind packet-reader read misses because v2 completes in request order).

Spec: F1-F13, P1-P5, I1-I4, C1-C5, Q1-Q14, D1-D8 (cache_v3 spec, summarised below), as changed by the CONFIRMED (user) decisions U1-U5 and the round-2 lead decisions:
- U1: three in-order queues (miss queue MQ, read-hit queue RH, write-hit queue WH) replace a request pool; cross-queue order is recorded at insert.
- U2: MQ depth 64; S0 admission per direction; fill and write-back credits (N_MSHR) taken when an MQ entry issues to HBM; hits never held by miss-side resources.
- U3: pending stored per {way,set}; a per-{id,dir} MQ count decides hit routing.
- U4: keep the S3 direct path for quiet hits (P1 +0), the per-slot W buffer, splitter plast/b_acc, the mem_if seq/done vector if still needed (it is not: §9), OOO_EN=0 = v2 cycle-exact, and the probes.
- U5: N_MSHR legal up to 64, default 16.

Spec summary:
- **F1** No wait on older requests of a different AXI ID (except F4/F5/F6/F9).
- **F2** Per-ID order (R in AR order, B in AW order).
- **F3** R and B independent.
- **F4** Pending lines are not hittable.
- **F5** Per-line lookup order (two hits to one line keep lookup order, Q5).
- **F6** A miss touches its {way,set} only after older requests to it.
- **F7** Refetch after the write-back's B.
- **F8** Invalidation only when drained.
- **F9** B after the array write is decided.
- **F10** Full-line skip / partial merge kept.
- **F11** One R burst / one B per client burst.
- **F12** Parametric as v2.
- **F13** OOO_EN=0 = v2.
- **P1** Quiet hit latency +0.
- **P2** 1 lookup + 1 beat per cycle at 250 MHz, ≤ ~6-8 levels.
- **P3** Profile 2 mode 0 L=128: st_dram_lat ≤ 42, ccls_rdhaz ≤ 65.
- **P4** No regression in modes 1/3 (≥ baseline − 1 %).
- **P5** (should) Write B not held by another client's R back-pressure.
- **I1** Wrapper ports/ID width unchanged (CacheIdWidth 2 with CE_VEX, 4 default).
- **I2** invalid_* unchanged.
- **I3** Probe names kept.
- **I4** R interleaves across IDs only at line boundaries.
- **C1** No CE/HBM-protocol change.
- **C2** Misses complete in fill order.
- **C3** Only cache_subsystem RTL/TB/profiling probes change.
- **C4** v2 deadlock properties hold.
- **C5** (relaxed by the user, 2026-12-10): area is reported (OOC and implementation), not an acceptance gate. Reference: v2 W=4 OOC run, 6814 LUT / 9330 FF.

Baseline: `sim/dpa_profiling/20261210_v2_head`.

Terminology. v2's "ROB" (cache_exec.sv:116-121) is an in-order request queue, not a reorder buffer. This document calls it the "v2 request queue". The signal names `rob_*` stay; their OOO meaning is in §11.

## Decisions
| # | Decision | Label |
|---|---|---|
| 1 | **Three in-order queues.**<br>MQ: every miss that needs a fill, every dirty-victim miss (full-line writes included), pending hits, hits whose {id,dir} has an MQ entry, hits whose hit queue is full, and clean full-line write misses whose victim way is pending.<br>RH: read hits.<br>WH: write hits and clean-victim full-line write misses with no MQ dependency. | CONFIRMED U1, lead F2 |
| 2 | Cross-queue order is recorded at insert: fence flags on the tail of the queue waited on, plus release counters. Queues are FIFO internally. | CONFIRMED U1 (mechanism ASSUMED: no age matrix, registered heads only) |
| 3 | Data-port arbiter: the oldest eligible head by a global sequence `gseq` (16 b; decides fairness only, see §7.10). The S3 direct path is the lowest-priority fourth candidate. | CONFIRMED U1, U4 |
| 4 | N_MQ = 64. Admission credits N_RD = 48 reads, N_WR = 16 writes. N_WR equals the W-buffer line slots. S0 does not gate on fill/wbc. | CONFIRMED U2 |
| 5 | The fill credit (N_MSHR) is taken when the AR scan pushes the FRQ. Write-back credits (wbc N_MSHR, wbd beats) are taken at the grant of a dirty-victim entry (MQ only). | CONFIRMED U2 |
| 6 | Pending is stored per {way,set} as two single-writer LUTRAM count tables, inc (S3 MQ push) and dec (MQ grant). `pend = inc != dec`: the slot has an MQ entry not yet granted. | CONFIRMED (user, question 1a) |
| 7 | Per-{id,dir} MQ count: inc/dec LUTRAM tables, 2^(ID_W+1) × 7 b, read at S2 with forwarding from S3. | CONFIRMED U3 |
| 8 | Older same-slot or same-id entries in RH/WH are found by an 8-entry CAM per hit queue: set at S1, id and per-way slot vector at S2, way select at S3. | CONFIRMED U3 (split ASSUMED) |
| 9 | Kept: S3 direct path, per-slot W buffer, splitter plast/b_acc, OOO_EN=0 = v2 files through generate branches, probes. | CONFIRMED U4 |
| 10 | N_MSHR legal 2..64, default 16; 4 or more recommended. Buffers deeper than 64 beats use BRAM (cache_bfifo). | CONFIRMED U5, lead F8 |
| 11 | R FIFO 16 deep, B FIFO 8 deep (OOO only; OOO_EN=0 keeps 8/4). | ASSUMED: same LUTRAM cost (RAM32M); room for BPL=4 reservations |
| 12 | All write-backs are granted from MQ in seq order. The B order on m_axi_mem (AW id 1, in order) equals seq order, so the v2 ack counter is exact. The done vector, bseq FIFO, seq-window grant rule and k1 guard of the previous version are removed. The wbc credit returns at the B handshake (= ack advance). | CONFIRMED lead F2 (consequence ASSUMED; open question 1) |
| 13 | Every queue-state flag read at S3 (full, empty/non-empty, tail flags, valid vectors) is the queue's registered state in the S3 cycle. It includes the push made at the previous edge by the request ahead. | CONFIRMED lead F1 |
| 14 | A dirty-victim full-line write miss always goes to MQ. A clean-victim one goes to MQ only if its victim way is pending (or for the generic reasons: id, WH full). | CONFIRMED lead F2; the user's 5a is superseded by this |
| 15 | Supersedes Q13 (N_ROB = 16): N_ROB is used only with OOO_EN=0. | CONFIRMED U2 |
| 16 | **Out-of-order guarantee (F1/P5):**<br>A hit completes out of order with respect to older requests of other IDs when it does not enter MQ: no pending slot, no MQ entry of its {id,dir}, and room in RH/WH. Such hits are never held by FRQ/FB/WB/fill/wbc resources.<br>Their only limits are the S0 admission credit of their direction (48/16), the fences to older same-slot hit entries, and the R/B credits of their own direction.<br>A class stalled by client back-pressure absorbs N_HQ = 8 hits in its queue. The 9th goes to MQ, and from then on MQ order applies to it. | CONFIRMED U2, lead F2 |
| 17 | `nxt_q` look-ahead: 1 entry between the arbiter and cur. Grants only when `!nxt_v_q`; a grant goes straight to cur when cur takes in the same cycle (bypass). | CONFIRMED lead F3 (bypass ASSUMED: needed for 1 grant/cycle, §7.6) |
| 18 | The scheduler is split into cache_route, cache_queues, cache_arb and cache_arscan_credits. | CONFIRMED lead F7 |
| 19 | `fb_unclaimed_q` (FB beats not yet claimed by granted fills) replaces `cur_fill_left`. | ASSUMED: nxt may hold a fill |
| 20 | The CAM slot match is precomputed per way at S2. | ASSUMED: removes the S3 way compare from the direct path |
| 21 | Not changed after round 2:<br>F4: area (C5 relaxed).<br>F5: pending counts include id-parked hits (measure in profiling).<br>F6: AR-scan backlog (measure; the "next fill index" option is noted in §7.8). | CONFIRMED lead |
| 22 | N_MQ = 64 caps read-only fills at 48. | CONFIRMED (user, question 3a) |
| 23 | P1 is judged in the O1/F1 scenario with the hit-path counters, not as a worst case. | CONFIRMED (user, question 4) |

## 0. Files
| File | Change |
|---|---|
| cache_ss_pkg.sv | New parameters: `CACHE_OOO_EN` (1), `CACHE_N_MQ` (64), `CACHE_N_HQ` (8), `CACHE_N_WR` (16), `CACHE_BUF_BRAM_TH` (64). `CACHE_N_MSHR` stays 16 (:253). Each new one gets a `` `ifdef `` override, as WAYS has (:248-251). |
| cache_subsystem.sv | `generate if (OOO_EN)`: cache_sched_ooo + cache_beat_ooo, cache_wbuf and the splitter in OOO mode. The else branch is the v2 instances, unchanged. L_D_W (:120) in OOO mode = N_WR·BPL. WBD_CREDITS (:236) unchanged. L_SEQ_W passed to cache_filter and cache_mem_if. |
| cache_filter.sv | OOO generate branches:<br>- the S0 gate (:278-285);<br>- pend_s1 input (from cache_route), registered to `pend_s2_q`, used at S2 (:373-404);<br>- optional S1 victim precompute (§5.3);<br>- S3 outputs to the scheduler instead of the request-queue/FRQ push (:543-561);<br>- credits (:569-596) move to cache_arscan_credits;<br>- drained (:463-464);<br>- lk1_set replicas. |
| cache_exec.sv | Unchanged. Used only with OOO_EN=0. |
| cache_sched_ooo.sv (new) | Structural wrapper only, instantiating the four modules below (OOC unit for the scheduler). |
| cache_route.sv (new) | S1-S3 CAM compares, pend tables, id-count tables, routing, waits and coverage, init walk. |
| cache_queues.sv (new) | MQ/RH/WH (cache_oq instances), CAM key/valid registers, fence flags, release counters, MQ scan port. |
| cache_arb.sv (new) | Eligibility, oldest-first grant, direct, `nxt_q`, iss interface to the beat module. |
| cache_arscan_credits.sv (new) | AR scan and FRQ push, admission and resource credits, `fb_unclaimed_q`, probe counters. |
| cache_beat_ooo.sv (new) | cur_q, the v2 beat pipeline (cache_exec.sv:152-244), data RAM, R/B FIFOs, WB push. OOC-able. |
| cache_oq.sv (new) | FWFT queue: registered head, LUTRAM body, exact registered count/full/empty, optional second asynchronous read port. |
| cache_bfifo.sv (new) | BRAM FWFT FIFO (xpm_memory_sdpram, READ_LATENCY_B 2) with exact counters. |
| cache_wbuf.sv | OOO generate branch: per-slot W buffer (§4). |
| cache_mem_if.sv | Parameter L_SEQ_W. FB/WBD use cache_bfifo above the threshold (§9). Exports FB `count_q` and `fb_push`. Otherwise v2. |
| cache_line_splitter.sv | OOO generate branch: plast user bit, per-ID b_acc. rinfo (:149-154) and cb (:237-242) FIFOs not instantiated (§3). |
| cache_axi_wrapper.sv | Ports unchanged (I1). s_split AXI_USER_WIDTH 1 (:110-115) is now used. |
| TB files | §17. |

## 1. Parameters and derived widths
- BPL = L/64. ID_W = dpa_pkg::CacheIdWidth: 4 by default, 2 with CE_VEX (dpa_pkg.sv:30-52).
- N_MQ = 64, N_HQ = 8, N_WR = 16, N_RD = N_MQ − N_WR = 48.
- N_MSHR ∈ [2, 64], default 16. Recommended ≥ 4. Full fill rate needs FB depth N_MSHR·BPL ≥ BPL + 2, because of the v2 `rready_q` margin of depth − 2 (cache_mem_if.sv:141-159).
- Derived widths:
- CNT_W = clog2(N_MQ) + 1 = 7.
- GSEQ_W = 16 (lead decision 2026-12-10, after the phase-A coder's question). The age gap between two queue heads counts every S3 event between their pushes, including entries granted directly, so it is not bounded by the 64 admitted entries: a fill can wait at the MQ head for HBM while any number of quiet hits go direct. No width makes `older()` provably exact; 16 bits needs a head to wait more than 32767 S3 events before a compare can flip (§7.10).
- L_SEQ_W (OOO) = clog2(N_MQ + N_MSHR) + 1 = 8 for every N_MSHR ≤ 64. This is the v2 formula with N_ROB replaced by N_MQ (§7.11).
- set_ram wbseq widens to 8 bits; it stays one RAMB18 (at W=8: 32 ≤ 36 b).
- OOO_EN=0 keeps the v2 SEQ_W.
- Elaboration asserts (`$error` in an initial generate block, in cache_sched_ooo and cache_subsystem):
- 2 ≤ N_MSHR ≤ 64, and N_MSHR ≤ N_MQ;
- N_MQ, N_HQ, N_WR powers of two; N_WR < N_MQ; N_MQ ≤ 64;
- ID_W ≤ 5; WAYS ∈ {1,2,4,8};
- R_DEPTH ≥ BPL;
- N_MQ + N_MSHR ≤ 2^(L_SEQ_W−1).

## 2. Block diagram (OOO_EN=1)
```
s_axi ─► splitter(plast) ─► ARQ/AWQ ─► S0 (rd/wr credits) ─► S1 (tag/set RAM, pend read, CAM set) ─► S2 (decide, CAM id/slot) ─► S3
                                                                                                                      │ route, waits
 ┌──────────────────────────────── cache_sched_ooo ──────────────────────────────────────────────────────────────────┴────────┐
 │ cache_route ──push/flags──► cache_queues: MQ(64) RH(8) WH(8), fence flags, release counters                                  │
 │                                   │ heads (registered)          ▲ pop                                                     │
 │ cache_arscan_credits ◄─scan port──┘                             │                                                           │
 │   AR scan ─► FRQ (mem_if); credits ─► ok flags ─────────────► cache_arb: el, oldest-first, direct(S3), nxt_q ──iss──────────┤
 └───────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────┘
                                                                   ▼ iss_valid/iss_data, iss_take
                  cache_beat_ooo: cur_q ─► v2 beat pipeline ─► data RAM ─► R FIFO(16) / B FIFO(8) ─► splitter
                       ▲ W buffer (per slot)    ▲ FB (fills)        └─► WB addr/data ─► mem_if AW/W (seq order) ─► B ─► ack
```

## 3. cache_line_splitter (OOO generate)
- **AR/AW (:120-160, :201-248).** Children are unchanged (one line each, len ≤ BPL−1). Each child carries `aruser[0]` / `awuser[0]` = plast, set on the last child of its parent. The cache stores plast with the request (MQ/RH/WH/nxt/cur) and returns it on `ruser[0]` / `buser[0]`.
- **R (:170-186).**
- Pass-through: `rlast_out = rlast_child && ruser[0]`, rid passes through.
- The rinfo FIFO (:149-154) is not instantiated.
- I4: the cache sends one child's beats contiguously, because cur holds one entry until `go && last`. ID changes happen only at child boundaries.
- **B (:279-298).**
- `b_acc[id]`: 2^ID_W × 2 b FF, worst bresp.
- Child B with buser = 0: `b_acc[bid] <= max(b_acc[bid], bresp)`; not forwarded; child bready = 1.
- buser = 1: forward `bresp_out = max(b_acc[bid], bresp)`, then reset `b_acc[bid]` to OKAY; child bready = client bready.
- The cb FIFO (:237-242) is not instantiated.
- **R-interleave tolerance of the clients (review R-F11, read in the RTL):**
- PULP axi_mux routes R per beat by ID select bits (axi_mux.sv:448-449).
- The CE upsizer matches R to its tracker by ID per beat (axi_dw_upsizer.sv:294-307), with the slave R arbiter LockIn (:95-101).
- The CE xbar is built with UniqueIds '0 (compute_engine_vex.sv:76, :230-239).
- kvs_dma drives ID 0 only (kvs_dma_axi.sv:184-187) and pops its tracker on rlast (kvs_dma_rd.sv:217).
- Lane wiring: dpa_lane.sv:363-376, :611-628.
- Interleaving at child boundaries is safe for every client. SPEC I4/Q8.

## 4. Input side and W buffer (cache_wbuf, OOO generate)
**Storage.** N_WR = 16 line slots × BPL beats × 576 b (data 512 + strb 64), LUTRAM. Depth 16·BPL = 16/32/64 beats at L = 64/128/256. Cost 384/384/768 LUT, the same as the v2 W FIFO at N_MSHR = 16. SPEC Q6/D3.

**Slot allocation.**
- `slot_busy[15:0]` FF.
- At the first W beat of a line, take the lowest free slot (16:1 priority encoder, registered as `wslot_q` for the rest of the line).
- Write beat b to `mem[{slot,b}]`.
- When the line completes, push the slot number into `winfo` (16 × 4 b LUTRAM).
- `wready = !all_busy || line_in_progress`.
- W lines arrive in AW order (AXI W has no ID), so the k-th AWQ entry takes `winfo` entry k.

**S0.** `burst_avail` keeps the v2 meaning (cache_wbuf.sv:130-161). At AW accept, the `winfo` head pops into the request as `wslot` (4 b).

**Beat read.**
- cache_beat_ooo reads `mem[{cur.wslot, boff}]` asynchronously at t+1 and registers it into the v2 W data stage at t+2.
- `slot_busy[cur.wslot]` clears at t+1 of the last W beat.
- The v2 W FIFO registered head (576 FF) is removed.

**W-buffer back-pressure (review R-F6).** The W buffer's only back-pressure is wready. dm_control's `cache_room` measures the DM stream FIFO (DM_STREAM_FIFO_DEPTH − cache_occ, dm_control.sv:807-817), not this buffer. §14 D1.

## 5. Lookup changes (cache_filter + cache_route)

### 5.1 S0 gate
- v2 (:284): `READY && !invalid_valid && rob_ok_q && fill_ok_q && wbc_ok_q`.
- OOO: `READY && !invalid_valid && sched_init_done`, with `elig_ar &= rd_ok_q` and `elig_aw &= wr_ok_q`. Both flags come from cache_arscan_credits (§7.9) and are exact.
- `blk_ar` / `blk_aw` (H1, :278-285) and prefer_w_q are unchanged.

### 5.2 Pending tables (cache_route)
- **Tables.** Per way w: `pinc[w]`, `pdec[w]`, each NUM_SETS × 7 b LUTRAM (RAMnX1D: one write/read port plus one read port).
- **Write.**
- `pinc[w][set] <= pinc_spo + 1` at S3 when the entry pushes to MQ (way = s3.way).
- `pdec[w][set] <= pdec_spo + 1` at the MQ grant (way/set from the registered MQ head).
- The SPO address is the write address: an asynchronous read of a registered address.
- **Read.**
- DPRA = S1 set (`lk1_set` replicas, §12), all ways.
- `pend_s1[w] = pinc_dpo != pdec_dpo` (2 levels after the LUTRAM read).
- Sent to cache_filter and registered as `pend_s2_q`.
- **No pinc forwarding needed.** H1 keeps two same-set requests out of S1..S3 together, so a pinc write is never to the set being read at S1.
- **pdec write race.** A pdec write in the same cycle as an S1 read of the same slot leaves `pend` stale at 1 for one request. That request routes to MQ: correct, slower.
- **Meaning.** The slot has an MQ entry not yet granted: a miss, a pending hit, a hit parked behind an id dependency, or a clean full-line write with a pending victim way. SPEC F4, Q1, Q4.
- The counts cover Q2 reuse.
- Including id-parked hits is accepted (lead F5); profiling measures it (§11).
- **Init.** Walk to zero (§10).
- **pending_any (F8/Q4).** Every pending count belongs to an MQ entry, so `pending_any ≡ mq_cnt != 0`.

### 5.3 S2 decision (:373-395, ways)
- Tag match per way: `tm[w]`.
- `s2_hit = |(tm & ~pend_s2_q)`.
- `s2_phit = |(tm & pend_s2_q)` (Q1: no allocation, no fill).
- **Victim.**
- Non-pending candidates `np[w] = !pend[w]`.
- Invalid-first among them; else LRU among them:
  - `lrunp_oh[w] = np[w] && AND_{v≠w}(pend[v] || lt[v][w])`;
  - `lt[v][w]` = "v more recent than w" from `se.rank`.
- If every way is pending: the v2/ways LRU way (Q2 reuse; ordered behind its MQ entries through pend).
- **Depth.** v2 S2 slack was +2.03 ns.
- W ≤ 4: 6 levels.
- W = 8: 8 levels (round-2 review count).
- **Fallback: S1 precompute.** The ranks are in `set_rd_q` during S1 (cache_filter.sv:351-354, first register of the set RAM read), and pend_s1 is ready at 4 levels.
- Compute at S1, registered into S2:
  - `np_q`;
  - `lrunp_oh_q`;
  - `allp_q = &pend_s1`;
  - `lru_oh_q` (rank == WAYS−1).
- S2 then does only:
  - `inv_np = inv_vec & np_q`;
  - `vict_oh = |inv_np ? lowest(inv_np) : (allp_q ? lru_oh_q : lrunp_oh_q)`;
  - the hit/victim select and encode.
- W=8: S2 6 levels, S1 6 levels.
- Cost:
  - `set_rd_q` feeds fabric, so set_ram loses its DO_REG absorption for that copy. Keep a second, registered copy of `se` for S2/S3; set_ram stays a single RAMB18 by reading its output register in fabric.
  - ~W² FF.
  - Same-set safety comes from H1, as for set_rdata_raw.
- Use the fallback only if the OOC run fails at W=8.
- **Outputs to S3** as in v2, plus:
- `s2_phit`;
- `vp` = the chosen way is pending;
- `fullw` = full-line write miss (the v2 full-line skip condition).

### 5.4 S3 and the tag RAM
- Tag/state written at S3 as in v2 (H6). No new tag RAM write port (Q4).
- set_ram wbseq (8 b) written at S3 for vd entries; `seq_next` increments.
- `wait_v` / `k1` computed at S3 with v2 `f_inwin` (:543-561) at L_SEQ_W = 8 for every fill, and stored with the entry (§7.8).

## 6. Full-line write misses (Q7)
- In v2 terms nothing changes: no fill, tag written at S3, a dirty victim read at the entry's own decision.
- **Dirty victim (vd):** always MQ (lead F2). It is ordered like every other write-back.
- **Clean victim:** WH, unless:
- its victim way is pending;
- its {id,wr} has an MQ entry;
- or WH is full.

In those cases it goes to MQ.
- In WH it does not increment pinc; it is ordered by the CAM fences (§7.5).
- Q7 ("complete out of order like hits") therefore holds for clean-victim full-line writes only. Dirty-victim ones complete in MQ order.

## 7. Scheduler (cache_sched_ooo = cache_route + cache_queues + cache_arb + cache_arscan_credits)

### 7.0 Module interfaces (all synchronous to aclk, aresetn)
| Module | Inputs | Outputs |
|---|---|---|
| cache_route | `s1_v`, `s1_set` ×4 replicas; `s2_v`, `s2_id`, `s2_is_wr`; S3 bundle {v, id, is_wr, set, way, hit, phit, fill, fullw, vd, vp}; from cache_queues: `rh/wh_key_{set,way,id}[N_HQ]`, `rh/wh_val[N_HQ]`, `rh/wh_cnt_q`, `rh/wh_tail_idx`, tail flags `fRM/fRW[rh_tail]`, `fWM/fWR[wh_tail]`; from cache_arb: `mq_pop`, MQ head {way, set, id, is_wr} | `pend_s1[W]`; `s3_route` {mq, rh, wh}; `s3_wR`, `s3_wW` (after coverage); `flag_set` {RM, RW, WM, WR}; `sched_init_done`; probes `nz_id_q` |
| cache_queues | `push_v`, `push_q` (MQ/RH/WH), `push_data` (payload, gseq, wR, wW); `flag_set`; `pop_v`, `pop_sel`; `scan_addr` | heads `mq_h/rh_h/wh_h`; `*_hv`; `*_cnt_q`; `*_full_q`; `*_empty_q`; keys/val; tail idx/flags; `nzRM_q`, `nzRW_q`, `nzWM_q`, `nzWR_q`; `scan_data`; `mq_head_ptr`; `mq_tail_ptr` |
| cache_arb | heads, hv, nz flags; S3 direct candidate {route, wR, wW, payload}; credit flags `r/b/wbd/wbc_ok_q`; `fb_unclaimed_q`; `fb_push`; `iss_take` (beat) | `pop_v`, `pop_sel`; `direct` (S3 not pushed); grant event {dir, fill, vd, len, wslot, way, set, id}; `iss_valid`, `iss_data`; `nxt_v_q`; probes `cur/nxt_gseq` |
| cache_arscan_credits | `accept_ar`, `accept_aw` (S0); grant event; S3 MQ push bundle (bypass); `scan_data`, `mq_head/tail_ptr`, `mq_pop`; beat: `r_pop`, `b_pop`, `fill_retire`, `fb_pop`, `len_ret`; mem_if: `wbd_beat_out`, `b_hs`, `frq_full`, `fb_push`, `ar_hs` | `rd_ok_q`, `wr_ok_q`, `r_ok_q`, `b_ok_q`, `wbd_ok_q`, `wbc_ok_q`, `fb_unclaimed_q`; `frq_push`, `frq_data`; `scan_addr`; probes `rob_cnt`, `fills_out`, `wb_out`, `fills_adm`, `wb_adm` |
| cache_beat_ooo | `iss_valid`, `iss_data`; W buffer read; FB head; R/B ready | `iss_take = !cur_v_q \|\| (go && last)`; R/B to the splitter; WB to mem_if; `fill_retire`; `fb_pop`; `slot_free` |

### 7.1 Queues (cache_queues)
All queues are cache_oq:
- FWFT, registered head: `head_q <= has_next ? mem[rd+1] : push_data`, as in cache_fifo.
- A push into an empty queue shows at the head next cycle.
- `cnt_q`, `full_q` (= cnt_q == depth) and `empty_q` are registered and exact.

| Queue | Depth × payload | Implementation |
|---|---|---|
| MQ | 64 × ~80 b: is_wr, id, plast, set, way, tag, vtag, fill, vd, fullw, phit, boff, len, wslot, seq, gseq, wR, wW | RAM64M ~108 LUT + head regs |
| MQ scan RAM | 64 × ~38 b: line address, fill, wait_v, wait_seq | RAM64M ~52 LUT, read at `ar_ptr` |
| RH | 8 × ~60 b; CAM keys set/way/id + val in FF | RAM32M |
| WH | 8 × ~70 b (no vd); CAM keys set/way/id + val in FF | RAM32M |
| Fence flags | RH: fRM[8], fRW[8]; WH: fWM[8], fWR[8] | FF |

### 7.2 S3 queue-state flags (lead F1)
Every flag below is evaluated combinationally in the S3 cycle from the queue's registered state. A push made at the edge that ends cycle t (by the request ahead, then in S3) is in `cnt_q`, `val`, `tail_idx` and the flags at t+1, when the next request is in S3. None of these flags is sampled earlier at S2.

| Flag | Expression in the S3 cycle | Levels |
|---|---|---|
| `rh_full_s3` | `rh_full_q` (= `rh_cnt_q == N_HQ`) | 0 |
| `wh_full_s3` | `wh_full_q` | 0 |
| `rh_ne_s3` / `wh_ne_s3` | `!rh_empty_q` / `!wh_empty_q` | 0 |
| `tgt_empty_s3` | `is_wr ? wh_empty_q : rh_empty_q` | 1 |
| tail flags (coverage) | `fRM[rh_tail_idx_q]` etc. (FF, includes flags set at the previous edge) | 1-2 |
| CAM valid | `rh_val` / `wh_val` (current) | 0 |
| release-counter nz | `nz*_q` (registered from next state) | 0 |
| `nz_id_q` | table read at S2 OR the S3-push forward term (§7.7), registered | — |

- A pop in the S3 cycle is ignored (conservative):
- "full" may route one entry to MQ;
- "non-empty" may set a fence released in the same cycle (§7.5).
- Pushes into RH/WH come only from S3, one per cycle, so `cnt_q` at S3 is exact up to same-cycle pops.

Scenarios:
1. **RH overflow.** RH holds 7. Read hit R1 is at S3 in t and pushes (cnt_q = 8 at t+1). Read hit R2 is at S2 in t and at S3 in t+1, where it sees `rh_full_q` = 1 (7 if a pop happened in t) and routes to MQ. No overflow. (The previous version registered `rh_full` at S2, i.e. 7, and would have pushed a 9th entry.)
2. **Same-ID write after a WH push.** AW1 (ID A, write hit) is at S3 in t and pushes WH slot k at the edge. AW2 (ID A, partial write miss) is at S2 in t.
 - At S2, AW2's `idm2[k]` comes from the push term (S3 payload id == s2.id, index = `wh_tail_idx_q`), because slot k's key is written only at the edge.
 - At S3 (t+1): `idm_q[k]` = 1, `wh_val[k]` = 1, `wh_ne_s3` = 1, so `wW` = 1.
 - AW2 routes to MQ (fill) and waits until AW1 pops. F2 holds.
3. **Direct after a push.** R' (ID A, read hit) is at S3 in t and not direct (an older MQ head was eligible), so it pushes RH. R (ID A) is at S3 in t+1: `rh_empty_q` = 0, so `tgt_empty_s3` = 0 and there is no direct. R pushes behind R'. (With the S2-sampled flag, R would have gone direct ahead of R', breaking F2.) If R' had gone direct in t, it is already granted (older in nxt/cur), and R may go direct.

SVAs (cache_route/cache_arb):
- `a_hq_no_overflow`: `push_v && push_q==RH |-> !rh_full_q`, and likewise for WH and MQ.
- `a_direct_empty`: `direct |-> (is_wr ? wh_empty_q : rh_empty_q) && !$past(push_v && push_q == tgt)`.

### 7.3 Routing at S3 (cache_route)
```
route_mq = fill || phit || nz_id_q || (is_wr ? wh_full_s3 : rh_full_s3)
       || (fullw && (vd || vp_q))
route_rh = !route_mq && !is_wr          // read hit
route_wh = !route_mq &&  is_wr          // write hit, or clean-victim full-line write miss
```
- `fill` = read miss or partial write miss (dirty victim or not).
- Every vd entry is in MQ.
- An MQ push always finds room (admission, §7.9). RH/WH are used only when not full. S2/S3 never stall (U2).

### 7.4 CAM over RH and WH (cache_route)
Per hit queue, entries i = 0..7; keys in cache_queues.
- **S1:** `sm1[i] = val[i] && key_set[i] == lk1_set` (≤ 9 b: 2 levels + AND), registered.
- **S2:**
- `idm2[i] = val[i] && key_id[i] == s2.id`, plus the push term for the entry pushed in this cycle (index `tail_idx_q`, compared against the S3 payload id). 2 levels.
- `swm2[w][i] = sm1_q[i] && key_way[i] == w` for every way w (W × 8 bits per queue). Entries pushed during this request's S1/S2 have a different set (H1), so they need no term.
- Registered.
- **S3:**
- `slm = |(swm_q[s3.way] & val)`: an 8:1 select plus an 8-OR, 2 levels.
- `idm = |(idm_q & val)`: 1 level.

### 7.5 Fences (cache_route + cache_queues)
- **Waits at S3:**
- MQ push:
  - `wR = rh_ne_s3 && ((!is_wr && idm_rh) || slm_rh)`
  - `wW = wh_ne_s3 && ((is_wr && idm_wh) || slm_wh)`
- RH push: `wW = wh_ne_s3 && slm_wh` (RAW behind an older write to the slot, F5/Q5).
- WH push: `wR = rh_ne_s3 && slm_rh` (WAR behind an older read of the slot, F5/F6).
- Direct: only when every wait is 0.
- **Coverage rule.** If a wait toward queue B is needed and B's tail already carries this consumer's flag, the wait bit is 0. The earlier waiter is ahead in the same in-order queue and waits on that tail. A flag still set means its waiter has not popped, because the waiter needs that entry's release.
- **Otherwise:** wait bit 1, and `flag_set` on B's tail (FF write at the S3 edge).
- **Release counters** (4 b each, reset 0):
- relRM: RH pops, MQ waiters;
- relRW: RH pops, WH waiters;
- relWM: WH pops, MQ waiters;
- relWR: WH pops, RH waiters.
- When B pops its head, the counter increments if `f[head]` is set, or if the flag is being set this cycle on a tail equal to the head. The popped slot's flag clears.
- When a consumer pops with the wait bit set, the counter decrements.
- `nz*_q` = next-state value ≠ 0, registered.
- **Correctness.**
- One flag per waiting entry.
- Flags placed in B order and consumed in consumer order, so a count suffices.
- Waiting on B's tail means waiting on every older B entry.
- Wait edges point only to older entries, and RH/WH never wait on MQ, so the wait graph is acyclic.
- F6:
  - older same-slot RH/WH entries are reached through slm fences;
  - older same-slot MQ entries through pend, so the new entry is in MQ itself.
- Releases happen at grant. Grant order = execution order (nxt/cur are in order), so a release means the B entry executes earlier.

### 7.6 Arbiter, nxt_q and direct path (cache_arb)
```
el_M = mq_hv && (!mq.wR || nzRM_q) && (!mq.wW || nzWM_q)
     && (mq.is_wr ? b_ok_q : r_ok_q)
     && (!mq.vd || (wbd_ok_q && wbc_ok_q))
     && (!mq.fill || fb_unclaimed_q > 0 || (fb_unclaimed_q == 0 && fb_push))
el_R = rh_hv && (!rh.wW || nzWR_q) && r_ok_q
el_W = wh_hv && (!wh.wR || nzRW_q) && b_ok_q
older(a,b) = signed(a.gseq - b.gseq) < 0
g_M = el_M && (!el_R || older(M,R)) && (!el_W || older(M,W))      // likewise g_R, g_W
grant_q  = !nxt_v_q                                                // registered: no go term
pop_X    = g_X && grant_q
direct   = grant_q && s3_v && !route_mq && tgt_empty_s3 && !wR && !wW && !(el_M||el_R||el_W)
         && (is_wr ? b_ok_q : r_ok_q)
gnt_any  = (|pop_X) || direct
iss_valid = nxt_v_q || gnt_any
iss_data  = nxt_v_q ? nxt_q : (direct ? s3_payload : head_mux(g_M,g_R,g_W))
nxt_q    <= iss_data          when !iss_take       (holds nxt when nxt_v_q)
nxt_v_q  <= iss_valid && !iss_take
cur_q    <= iss_data          when iss_valid && iss_take   (beat module)
```
- **nxt_q** is a 1-entry skid between the arbiter and cur.
- Grants happen only when `nxt_v_q` = 0, a registered signal, so the pop, head-reload, fence-counter and credit paths carry no `go`.
- `go` feeds only `iss_take`, which enables cur_q / nxt_q (4 levels, local).
- **Why the bypass.** With a plain nxt_q and grants only into nxt, entries of a single beat (all entries at L=64) alternate:
- t0: cur A finishes; B moves nxt → cur; nxt is empty only from t1.
- t1: grant C into nxt; B finishes at t1, but nxt is still empty.
- t2: cur is idle.

That is one beat every 2 cycles. With the bypass, the grant at t1 goes straight to cur, giving 1 entry/cycle (no throughput loss).
- **Ordering effect.** At most one granted entry waits in nxt. An older entry that becomes eligible after a younger one was granted into nxt waits behind that one entry. Correctness is unaffected (fences and queues).
- **fb_unclaimed_q** (signed, clog2(N_MSHR·BPL)+2 b, reset 0, in cache_arscan_credits): +1 per FB push, −BPL per fill grant. FB pops change both the count and the claims, so they cancel.
- A fill is eligible when its first beat is in the FB or arriving this cycle.
- Fills granted to nxt/cur are counted.
- FB order = AR order = MQ fill order = grant order.
- **One grant per cycle.** Direct fires only when no head is eligible, so it never coincides with a pop. A direct S3 entry is not pushed.
- **Starvation.** A head loses only to an eligible head that `older()` ranks first: bounded (with a 16-bit wrap the ranking can flip for a head older than 2^15 S3 events, and flips back as gseq advances; §7.10).
- **Progress.**
- The globally oldest unexecuted entry is a queue head.
- Its fences point to older entries, all executed (released).
- Its resources return independently:
  - r/b from client R/B drain;
  - wbd from the W drain;
  - wbc at B;
  - fill data because its AR has been issued (§7.8).
- nxt and cur always drain (the beat pipeline waits only on FB data for an issued AR, on R/B FIFO space reserved at grant, and on W data already buffered).

### 7.7 Per-{id,dir} MQ count (cache_route)
- `cinc` / `cdec` LUTRAM tables, 2^(ID_W+1) × 7 b each (~20 LUT).
- `cinc[{id,dir}]++` at the S3 MQ push; `cdec[{id,dir}]++` at the MQ pop.
- Read at S2 with key {s2.id, s2.is_wr}.
- `nz_id = (cinc != cdec) || (s3_v && route_mq && {s3.id,s3.is_wr} == {s2.id,s2.is_wr})`, registered as `nz_id_q`.
- The table write from the push two requests ahead is visible to the asynchronous read.
- A pop in the same cycle leaves a stale 1 (conservative).
- Init walk to zero.

### 7.8 AR scan (cache_arscan_credits; replaces the filter's FRQ push)
- `ar_ptr` walks MQ through the scan RAM. For the entry at `ar_ptr`:
- not a fill: `ar_ptr++`;
- a fill, with `fill_cred_q != 0` and the FRQ not full: push FRQ {line, wait_v, wait_seq}, `fill_cred--`, `ar_ptr++`;
- otherwise: hold.
- **Bypass.** When `ar_ptr == mq_tail` and S3 pushes a fill, the S3 payload is used in the same cycle (v2 :543-561 timing), so AR timing equals v2: FRQ push c0+4, arvalid c0+6.
- **Head pop.** If the MQ head pops while `ar_ptr == head` (a non-fill head granted before the scan reached it), `ar_ptr <= head+1`.
- **Rate and order.**
- Rate: one MQ entry per cycle. The FRQ keeps the v2 sticky wait (cache_mem_if.sv:115-119).
- Fills issue in MQ order (C2).
- Up to 64 accepted misses with N_MSHR in flight: the scan holds at the first fill without a credit.
- **Backlog (lead F6, not changed).** A fill behind k non-fill MQ entries issues its AR k cycles later. Measure it in profiling (§11, `ar_lag`).
- Option if it matters: a "next fill index" field written at the MQ push. The scan jumps from fill to fill: one extra 6-bit field, and the S3 write of the previous fill's link needs a second LUTRAM write port, so a FF tail register for the last fill index.

### 7.9 Credits (cache_arscan_credits)
| Credit | Init | Take | Return | Flag |
|---|---|---|---|---|
| rd (admission) | N_RD = 48 | S0 AR accept | grant or direct of a read (registered pulse) | `rd_ok_q <= rd_cnt_d < 48` |
| wr (admission) | N_WR = 16 | S0 AW accept | grant or direct of a write | `wr_ok_q <= wr_cnt_d < 16` |
| r (R FIFO) | R_DEPTH = 16 | BPL at a read grant | BPL − (len+1) the next cycle; 1 per R FIFO pop | `r_ok_q <= r_cred_d ≥ BPL` |
| b (B FIFO) | 8 | 1 at a write grant | B FIFO pop | `b_ok_q <= b_cred_d ≥ 1` |
| wbd (WB data beats) | N_MSHR·BPL (cache_subsystem.sv:236) | BPL at a vd grant | per W beat drained (v2 :310-324) | `wbd_ok_q <= wbd_d ≥ BPL` |
| wbc | N_MSHR | 1 at a vd grant | m_axi_mem B handshake (= ack advance) | `wbc_ok_q <= wbc_d ≥ 1` |
| fill | N_MSHR | FRQ push (AR scan) | fill line retire (last FB beat popped) | `fill_cred_q != 0` |
- Admission bound: reads admitted and not granted ≤ 48, writes ≤ 16. MQ (64) and the W slots (16) always fit.
- Every `*_ok_q` is computed from next-state counts. Returns are registered pulses, so a returned credit is usable 1 cycle later.

### 7.10 gseq
16-bit counter, incremented at every S3 (push or direct). Stored in every queue entry, nxt and cur.
- `older()` decides only which eligible head is granted first (fairness and the progress argument). No ordering requirement depends on it: F2, F5, F6, C2 and the write-back order come from the in-order queues, the fences and the routing (§7.3-7.5, §7.11).
- A compare is wrong only when two heads are 2^15 or more S3 events apart. The result is a transient wrong pick between two eligible heads; the flipped compare turns back as gseq advances, so starvation stays bounded.
- The SVA "granted gseq is older than every queued entry of the same {id,dir}" (§7.12) uses the TB order checker's unbounded sequence, not the 16-bit gseq.

### 7.11 Write-back sequence (replaces the previous window rule and k1 guard)
- Every vd entry is in MQ (§7.3). Seqs are assigned at S3 in gseq order and granted from the in-order MQ head, so write-backs reach m_axi_mem in seq order. AW id 1 B is in order, so the v2 ack counter (`wb_ack_ptr` += 1 per B) is exact.
- **Bound.** seq_next − ack ≤ queued vd (≤ 64) + granted and not B-acked (≤ N_MSHR ≤ 64) ≤ 128 = 2^(L_SEQ_W−1). So v2 `f_inwin` is exact at 8 bits.
- **k1 exactness.** A fill F with wait_v has k1 ∈ [ack_S3, seq_next_S3). Until F is granted, every vd entry behind it in MQ is still queued, so ack ≤ seq_next_S3 and ack − k1 ≤ 128 at the FRQ check. The modular compare is exact, with no guard. (Before F2, WH dirty writes broke this; that is why the previous version had the guard.)

### 7.12 SVA (scheduler)
- `a_hq_no_overflow`, `a_direct_empty` (§7.2). No push to a full MQ.
- One grant per cycle; `direct` ⇒ no pop; `gnt_any` ⇒ `!nxt_v_q`.
- A pop with a wait bit set ⇒ the matching release counter is nonzero. Counters never underflow and never exceed N_HQ.
- `a_flag_owner`: a flag is set only on a tail whose flag for that consumer is 0.
- The granted gseq is older than every queued entry of the same {id,dir}.
- `ar_ptr` ∈ [head, tail]. Fill grants ≤ FRQ pushes.
- **Review R-F5:**
- a fill grant ⇒ `fb_unclaimed_q + fb_push ≥ 1`;
- on every fill beat pop, the FB head line tag == cur.line (TB-side tag FIFO).
- Every credit ∈ [0, init]. `rd_cnt ≤ 48`, `wr_cnt ≤ 16`, `mq_cnt ≤ 64`.
- `seq_next − wb_ack_ptr ≤ 128`. A vd grant has `seq == seq of the previous vd grant + 1`.

## 8. Beat module (cache_beat_ooo)
- **Handshake.**
- `iss_take = !cur_v_q || (go && last)`.
- cur_q loads `iss_data` when `iss_valid && iss_take`.
- `cur_v_q <= iss_valid || (cur_v_q && !(go && last))`.
- **Unchanged from v2** (cache_exec.sv:152-244):
- go/coll from registers;
- beat counter;
- t+1 port B address, t+2 write port A, t+3 doutb, t+4 rvalid;
- merge (:168-179);
- victim read at the decision;
- H4/H5 stall.
- **Changes.**
- W data from the per-slot buffer (§4).
- Fill beats pop the FB per beat (v2 :165-166); `fill_retire` pulses on the last beat.
- R FIFO 16 × {data 512, id, plast, resp} and B FIFO 8 × {id, plast, resp} (RAM32M).
- WB push: wba {line} then BPL beats (v2 format).

## 9. cache_mem_if and the N_MSHR buffers
- **FRQ (:102-136).** Unchanged (depth N_MSHR, AR id 2, sticky `wait_clr_q`); pushed by the AR scan.
- **FB (:141-159).** Depth N_MSHR·BPL; exports `count_q` and `fb_push`.
- **WBA/WBD (:173-185), AW/W (:187-231), B/ack (:233-241).** As v2 with L_SEQ_W = 8.
- No done vector, no bseq FIFO: write-backs leave in seq order (§7.11). U4 kept them "if still needed".
- `lines_avail`: AW only with a whole line buffered.
- **Storage rule (U5).**
- FB and WBD use cache_fifo (LUTRAM) when N_MSHR·BPL ≤ `CACHE_BUF_BRAM_TH` (64), else cache_bfifo:
  - xpm_memory_sdpram, READ_LATENCY_B 2, 514 b → 8 RAMB36 (512×72 mode);
  - FWFT with a 2-entry prefetch, exact counters;
  - push → head in 3 cycles when empty (+2 vs LUTRAM).
- In bfifo mode:
  - `fb_push` / `count_q` count entries written (`fb_unclaimed_q` may grant a fill whose beat is still in the prefetch; the beat go stalls on head valid);
  - `lines_avail` counts a WB line 3 cycles after its last beat, so W streams with no gaps (D1).
- The default (N_MSHR 16) is LUTRAM at every L. The rule applies in both OOO modes and does not change the default.

| depth = N_MSHR·BPL (per FIFO, ×2 for FB and WBD) | L=64 | L=128 | L=256 |
|---|---|---|---|
| N_MSHR=16 | 16: 342 LUT | 32: 342 LUT | 64: 683 LUT |
| N_MSHR=32 | 32: 342 LUT | 64: 683 LUT | 128: 8 RAMB36 + ~60 LUT |
| N_MSHR=64 | 64: 683 LUT | 128: 8 RAMB36 + ~60 LUT | 256: 8 RAMB36 + ~60 LUT |

FRQ and WBA stay LUTRAM: 23-48 LUT each.

## 10. Reset
- **Reset (synchronous, active low):**
- queue pointers, counts, head-valid bits;
- CAM valid bits; fence flags; release counters and nz flags;
- gseq, seq_next, wb_ack_ptr;
- every credit to its init; rd_cnt/wr_cnt 0; fb_unclaimed_q 0; ar_ptr 0;
- nxt_v_q 0, cur_v_q 0, slot_busy 0;
- b_acc[] OKAY;
- the v2 resets.
- **Don't-care:** queue payloads, CAM keys, nxt/cur payload, the W buffer, swm/idm/sm registers (qualified by val).
- **LUTRAM tables** (pinc/pdec per way, cinc/cdec): a walk of max(NUM_SETS, 2^(ID_W+1)) cycles writes 0 to all of them in parallel. `sched_init_done` gates S0, with the v2 tag-init walk.
- **drained (OOO, :463-464):** the v2 terms plus:
- mq/rh/wh empty, !nxt_v_q, !cur_v_q, no S1-S3 valid;
- fill_cred == N_MSHR, wbc == N_MSHR;
- wb_ack_ptr == seq_next;
- FRQ empty.

After a flush inc == dec everywhere, so no re-init.
- F8 SVA: `!(FLUSHING && mq_cnt != 0)`.

## 11. Probes (I3) and profiling
- **v2/ways names kept:** s2_v_q, s2_q.{is_wr,id,idx,tag}, s2_hit, s2_vdirty, s2_fill, s2_way, s2_hit_oh, s2_vict_inv, rob_cnt, fills_out, wb_out, tag_ram_state, invalid_valid, accept, s0_req.id, tag_wr_en_q, gate, burst_avail, awq_hv/arq_hv, awq_h/arq_h.addr, tag_ram, set_ram.
- **New:** s2_phit, pend_s2_q, mq_cnt, rh_cnt, wh_cnt, s3_route[1:0], gseq, nxt_v_q, cur_gseq, ar_ptr, wb_ack_ptr, seq_next, fills_adm, wb_adm, ar_lag (MQ entries between ar_ptr and the next fill).
- **Counter meanings:**

| Probe | v2 meaning (cache_filter.sv:565-596) | OOO meaning |
|---|---|---|
| rob_cnt | taken at S0, back at execution retire | rd_cnt + wr_cnt: admitted at S0, not yet granted (excludes nxt/cur: ≤ 2 less than the v2 view) |
| fills_out | taken at S0, back at S3 if no fill, else at fill retire | fills with AR pushed to the FRQ and not retired (N_MSHR − fill_cred) |
| wb_out | taken at S0, back at S3 if no vd, else at B | vd entries granted and not B-acked (N_MSHR − wbc) |
| fills_adm (new) | — | v2 bookkeeping: +1 at S0 accept, −1 at S3 if not a fill, −1 at fill retire |
| wb_adm (new) | — | +1 at S0 accept, −1 at S3 if not vd, −1 at B |

- **Profiling comparison** with `20261210_v2_head`:
- compare v3 `fills_adm` / `wb_adm` histograms against v2 `fills_out` / `wb_out` (same meaning);
- report v3 `fills_out` (AR in flight) separately;
- compare `rob_cnt` directly, noting the ≤ 2 offset;
- tb_dpa_lane_prof.svh:328-342 gets the new columns.
- **Hit-path counters** (`` `ifndef SYNTHESIS ``): cnt_hit_direct, cnt_hit_hq, cnt_hit_mq_{phit, id, full}, cnt_hit_not_direct, plus cnt_hit_mq_id_parked_pend (lead F5 measurement: hits parked for id that make their slot pending).
- **Hit classification** (tb_dpa_lane_prof.svh:334): `s2_hit || s2_phit`.

## 12. Timing (L=64; c0 as in v2 §11)
Quiet read hit, P1 cycle table (queues empty, nxt and cur idle):

| Cycle | Event |
|---|---|
| c0+1 | S0 accept |
| c0+2 | S1 |
| c0+3 | S2 |
| c0+4 | S3: route RH, empty, no waits, no eligible head, `!nxt_v_q` → direct; `iss_take` = 1 (cur idle) → cur_q loads at the edge |
| c0+5 | decision |
| c0+6 | port B address |
| c0+8 | doutb |
| c0+9 | rvalid (= v2) |

| Case | v3 OOO | vs v2 |
|---|---|---|
| Quiet write hit / clean full-line write miss (direct) | decision +5, bvalid +6; L=128/256 bvalid c0+2·BPL+4 | +0 |
| Quiet hit while cur finishes in the same cycle | direct + bypass → decision +5 | +0 |
| Quiet hit while cur is busy longer | direct into nxt; decision = cur's last beat + 1 | as v2 |
| Hit ID B while a miss of ID A waits on HBM (F1) | direct: rvalid c0+9 | v2 c0+12+H_rt |
| Hits back-to-back from RH/WH | 1 entry per cycle (bypass) | +0 |
| Hit that loses to an older eligible head | +1 per older grant | order (CONFIRMED, question 4) |
| Hit same ID behind a miss (F2) | decision = miss's last beat + 1 | +0 |
| Clean read miss | FRQ +4, arvalid +6, first R +6+H_rt (`fb_push` → grant, bypass), decision +7+H_rt, rvalid +11+H_rt | +0 (LUTRAM FB); +2 with bfifo |
| Dirty read miss / dirty full-line write miss | as v2; AW/W +12+H_rt (read miss) | +0 |
| Partial write miss | as v2 (S0 = W complete + 1) | +0 |
| Fill behind k non-fill MQ entries | AR +k cycles | new (lead F6, measured) |
| Same set X then Z | Z blocked 3 cycles (H1) | +0 |
| Re-fetch of an evicted dirty line | AR the cycle after the ack passes k1 | +0 |
| Invalidation | starts when drained (§10) | same FSM |

**Throughput.** One lookup and one data-array beat per cycle: 64 B × 250 MHz = 16 GB/s, as v2.

**Logic levels** (P2 target ≤ 6-8):
| Path | Levels | Note |
|---|---|---|
| S1: pend read + compare, CAM set | 4 | `lk1_set` fanout ~400 at W=8 (pend tables 2·W·7 bits + 2×8 CAM compares) → 4 register replicas (pend ways 0..W/2−1, pend ways W/2..W−1, RH CAM, WH CAM), each ≤ ~100 loads, `(* max_fanout = 100 *)` as backup |
| S2 | 6 (W ≤ 4), 8 (W=8) | fallback S1 precompute (§5.3): S2 6, S1 6 |
| S2 CAM (idm, swm) | 2-3 | |
| S3 → route/waits/coverage → push data/enables | 5 | |
| S3 → direct → iss_data → cur_q/nxt_q D | 7 | direct enters the last 2:1 mux |
| heads → el → older → g → pop → head reload / pointers / release counters | 7 | `older(*)` can be registered from the head next-state (−2) |
| heads → g → head_mux → iss_data → cur_q/nxt_q D | 7 | |
| go → iss_take → cur_q/nxt_q enables | 4 | go is out of the pop path (lead F3) |
| grant → credit next-state → `*_ok_q` | 7 | |
| AR scan | 6 | |
| beat pipeline, mem_if | = v2 | |

## 13. Hazards
| Hazard | Resolution |
|---|---|
| v2 H1, H2 | unchanged |
| v2 H3 (data RAW/WAR/WAW) | per-slot order: same queue (pend → MQ, or the same hit queue) or slm fences (§7.5); single execution stream |
| v2 H4/H5 | unchanged |
| v2 H6 | phit → MQ behind the fill |
| v2 H7 | different ways while non-pending ways exist; else reuse ordered by pend (A9) |
| v2 H8 | v2 k1/wait_v, exact by §7.11 |
| v2 H9 | as v2 |
| v2 H10 (WB vs WB) | write-backs leave in seq order (all vd in MQ) |

| # | Hazard | Resolution | Cost |
|---|---|---|---|
| N-H1 | per-ID order | nz_id → MQ; idm fences | 0 |
| N-H2 | Q5 same line, two IDs | slm fences | wait for the older entry |
| N-H3 | stale pend (same-cycle pdec) | conservative (MQ) | ≤ 1 entry |
| N-H4 | stale nz_id (same-cycle pop) | conservative | idem |
| N-H5 | CAM entry popped during S1-S3 | val AND at S3 plus same-cycle release | 0 |
| N-H6 | W-slot reuse | freed at the last W read (t+1); a new line needs `!slot_busy` | 0 |
| N-H7 | AR scan vs head pop | §7.8 | 0 |
| N-H8 | fill grant before data / fill already in nxt | `fb_unclaimed_q` (§7.6) | 0 |
| N-H9 | gseq wrap | 16 b; `older()` is fairness only, a wrap gives a transient wrong pick, no ordering effect (§7.10) | 0 |
| N-H10 | clean full-line write miss on a pending way | → MQ | MQ latency |
| N-H11 | k1 stale after a long dwell | vd in MQ order (§7.11) | 0 |
| N-H12 | seq overflow | bound 128 (§7.11) | 0 |
| N-H13 | S3 flags missing the push of the request ahead | §7.2 (S3-cycle state) | 0 |

## 14. Deadlock
v2 D1-D7 (C4):
- **D1** (W lane): AW only with a whole line buffered, W follows at once (§9, bfifo included). cache_room measures the DM FIFO (dm_control.sv:807-817). Writes accepted ≤ 16 W slots; reads do not use the W lane. The gate stays sufficient.
- **D2:** the FRQ waits only on older write-backs, which are ahead of the fill in MQ and granted without it.
- **D3:** a fill grant needs its data. Its AR was issued in MQ order, with credits held only by fills at or after the MQ head.
- **D4:** W slots ≥ 1 line.
- **D5:** client R back-pressure holds the RH and MQ reads.
- Write hits of other IDs keep going through WH: B is independent of R (P5), within decision 16.
- Once RH is full (8), more read hits go to MQ and then also hold MQ entries behind them.
- **D6:** WB data drains independently.
- **D7:** HBM outstanding causes back-pressure only.

New:
- **N-D1:** fences are acyclic.
- **N-D2:** the arbiter is oldest-first with progress; nxt/cur always drain (§7.6).
- **N-D3:** fill credits are held only by issued fills.
- **N-D4:** wbc returns at B.
- **N-D5:** admission fits MQ, so S3 never stalls.

## 15. Limits
- HBM path (v2 §14): BD port 32 outstanding (shared with the PW mem DMA); RAMA at defaults, possibly 8. These cap usable fills below N_MSHR = 64. Raising them is out of scope.
- Read-only workloads: MQ fills ≤ N_RD = 48 (CONFIRMED, question 3a).
- Baseline (20261210_v2_head):
- average fills ≤ 3.5;
- the 16-23 bin at 0 %;
- 12-15 fills for 13-15 % of cycles, only in the 1500 B runs.
- A hit is held at S0 only when 48 reads (or 16 writes) are admitted and not granted.
- Dirty-victim full-line writes (e.g. packet-writer streams once the cache is full of dirty lines) run in MQ order. Same-{id,wr} hits behind them then follow MQ order too.

## 16. Estimates (not measured; information only, C5 relaxed)
**Default configuration** (N_MSHR 16, W=4; reference OOC 6814 LUT / 9330 FF):
| Item | LUT |
|---|---|
| MQ + scan RAM | ~150 |
| RH/WH + CAM (incl. S2 per-way slot vectors) | ~210 |
| pend tables (≈ 7/16 LUT per cache line; 512 lines) | 224 |
| id tables | 20 |
| routing / arbiter / scan / credits | ~200 |
| gseq (16 b, stored per entry) | ~80 |
| iss mux + nxt_q | ~100 |
| wbuf | +60 |
| filter | +40 |
| splitter | −10 |
| mem_if | +0 (done vector and bseq removed) |
| v2 request queue removed | −35 |
| **Total** | **≈ +900..1050 (+13-15 %)** |

- FF ≈ −250..−350 net:
- removed: the W FIFO head (576) and one W data register (576);
- added: ~900 (heads, nxt, cur, CAM keys and per-way vectors, flags, lk1_set replicas).
- BRAM +0; the MQ payload is in LUTRAM.

**Extra resources vs the default:**
| N_MSHR | L=64 | L=128 | L=256 |
|---|---|---|---|
| 32 | ~+40 LUT | ~+720 LUT | ~−1250 LUT, +16 RAMB36 |
| 64 | ~+730 LUT | ~−580 LUT, +16 RAMB36 | ~−1270 LUT, +16 RAMB36 |

These include the FRQ/WBA growth (+40 LUT at 64) and the credit widths. xcu55c has 2016 RAMB36.

## 17. Tests
- **Scoreboard.** tb_cache_subsystem.sv:215, :364-393 change from global to per-{id,dir} expected queues (F2). IDs stay random 4-bit (:190, :209); ID_W = 2 variant (I1).
- **Independent order checker (review R-F8).**
- Inputs: S3 events (gseq, id, dir, slot, fill, set, vd) and every grant, MQ/RH/WH pops and direct grants alike, taken at the iss handshake (`iss_valid && iss_take`, with its gseq).
- Checks:
  - per-{id,dir} order;
  - per-slot order when either entry writes or is a miss;
  - fill grant order = AR order;
  - vd grant order = seq order;
  - R/B data against the reference memory.
- **HBM-side monitor.** On m_axi_mem, an AR to a line that has an AW issued and no B yet is an error (F7/H8).
- **Changed expectations.**
- N5 (tb_cache_subsystem_tests.svh:176-196): a different-ID hit completes before the miss; a same-ID hit waits.
- AS6 (tb_cache_subsystem_as.svh:161-200): per-ID for OOO_EN=1; unchanged for OOO_EN=0.
- **New directed tests.**
- O1 (F1/P1): the F1 scenario with cycle counts: rvalid c0+9, bvalid c0+6 (c0+2·BPL+4); cnt_hit_direct ≥ the number of those hits; cnt_hit_not_direct = 0.
- O2 (F3).
- O3 (F4/Q1/Q2): hits on the new/victim lines during the fill window; WAYS=2 with every way pending.
- O4 (F6, WAYS=1, the spec scenario).
- O5 (Q6): a write hit overtakes a partial write miss.
- O6 (Q7):
  - clean-victim full-line writes out of order;
  - dirty-victim ones in MQ order;
  - two write-backs of one line, B delayed 500.
- O7 (P5, decision 16):
  - (a) 40 long-latency misses + 16 hits: the hits complete first;
  - (b) more than 48 reads offered: the S0 rd credit stalls, no deadlock;
  - (c) rready = 0 until RH holds 8, while an MQ fill waits for a fill credit (N_MSHR fills outstanding, long HBM latency): other-ID write hits complete through WH, the 9th read hit goes to MQ, and everything completes after rready resumes;
  - (d) 16 write-backs outstanding (bready = 0 on m_axi_mem) with a dirty-victim full-line write waiting in MQ for wbc: other-ID write hits complete through WH; same-ID write hits queue in MQ behind it.
- O8: L=64 chain of RH/WH fences.
- O9: credit SVAs under random R/B ready.
- O10: HBM R gaps.
- O11: bready = 0 for 2000 cycles.
- O12: seq bound: 64 dirty misses queued + N_MSHR write-backs outstanding with B delayed; refetch waits correct.
- O13: invalidation with OOO traffic (F8).
- O14: N_MSHR = 64 at W=4, L=64 and L=256 (bfifo path), random.
- O15: more than 16 fills in flight, HBM latency 500, N_MSHR = 64 (≥ 31 AR outstanding).
- O16: N_MSHR = 2 random run (bounds); N_MSHR = 1 and 65 elaboration must fail.
- O17: §7.2 scenarios 1-3, directed with cycle checks.
- N4: ≥ N_MSHR−1 AR outstanding (P4).
- Sweep W ∈ {1,2,4,8} × L ∈ {64,128,256} (F12).
- **Cover points (fence corners), each required to hit in the random regression:**
- a flag set on a tail that pops in the same cycle;
- the coverage rule taken;
- the coverage rule not taken because the tail moved (B pushed after the earlier waiter);
- a waiter arriving after the earlier waiter on the same B entry has popped;
- a release counter at N_HQ;
- an S3 full/empty decision with a push in the previous cycle (RH and WH);
- direct with cur finishing (bypass);
- a grant into nxt while cur is busy.
- **Mutation run** (one mutation per build, random regression; each must fail):
- coverage rule removed (a covered waiter also sets wait = 1): detected by `a_flag_owner` / watchdog (a shared flag gives one release for two waiters);
- same-cycle release removed: watchdog hang, or the order checker (a later release taken by the wrong waiter);
- CAM `val` term removed: only adds waits (stale keys), so the order checker cannot see it. Detected by the assertion `a_wait_live`: a wait bit set from slm/idm ⇒ a currently valid entry matched.

Report each detection.
- **AS11 (F13).** OOO_EN=0 at W=1 and W=4, L 64/128/256, golden = HEAD copy. Extend the run_as11_equiv.sh SUBST list with cache_wbuf, cache_mem_if, cache_line_splitter and the new files. gen_cache_tb_filelist.py picks up new files automatically.
- **Lane and system.**
- Lane tests coh*, modes, stale, collide, cacheroom, bp_stall, loop_*, fullline (F9, C4, I2).
- run_profile.sh Profile 2 vs the v2 HEAD baseline (P3, P4, txbp for P5), with the §11 comparison.
- Vivado OOC of cache_sched_ooo (and each of its four modules), cache_beat_ooo and cache_axi_wrapper: WNS ≥ 0 at 4.0 ns (P2); utilization reported.

## 18. Hash
Unchanged (ways).

## 19. Questions
Answered (CONFIRMED, user):
1. Pending as inc/dec counts: keep (1a).
2. Area: run OOC, then trim if needed (2a). C5 is now a report, not a gate.
3. N_MQ = 64 with read-only fills capped at 48: accept (3a).
4. P1 judged in the O1/F1 scenario with the hit-path counters.
5. Q7 remainder: keep conservative (5a). Superseded by lead F2: dirty-victim full-line writes always go to MQ.

Decided by the lead (2026-12-10), following from the round-2 F2 decision:
1. Done vector, bseq FIFO, seq-window grant rule and k1 guard removed (1a): every write-back leaves in MQ order, so the v2 ack counter is exact.
2. The CAM val mutation is detected by the `a_wait_live` SVA (2a), not by the order checker.

## 20. Stale v2 text
- v2 §7 "in-order executor" (OOO_EN=0 only).
- v2 §11 "Miss then hit" (now same ID only).
- v2 H3, H10, D3, D5 wording.
- "ROB" → v2 request queue.
