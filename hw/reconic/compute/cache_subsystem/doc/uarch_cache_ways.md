# Lane cache v2: N-way set associativity (CACHE_WAYS)

Status: IMPLEMENTED 2026-12-04 (rtl-coder); rev 1 uarch change spec (uarch-designer), accepted by the lead 2026-12-04. See "As-built notes" at the end. Applies on top of uarch_cache_v2.md including §17 (index hash).
User request: "add an n-way (4 default) associativity parameter" (earlier: LRU replacement).

## Decisions
- SPEC: CACHE_WAYS default 4; WAYS=1 reproduces today's direct-mapped behavior; capacity stays CACHE_SIZE; LRU replacement, invalid ways first; IB = log2(CACHE_SIZE/(L*WAYS)) with the existing fold hash; 250 MHz; credits, drained precondition, ROB/FRQ structure kept.
- ASSUMED (designer, accepted by lead):
  - True LRU with per-way ranks (not tree-PLRU): no BRAM cost, short S3 path, what the user asked.
  - wbseq stays per set (correctness in A3).
  - Per-way BRAMs plus a separate set RAM (per-way write enables make the flush hazard-free).
  - LRU/wbseq computed in S3, written at the same edge as the way write: no new stage, same blocking window.
  - Same-set blocking stays per set (covers all ways).
  - WAYS in {1,2,4,8}.
  - LRU updated at lookup (S3), not at execution: equivalent with in-order execution.
  - `lt` matrix precomputed in S2.
  - `tag_wr_en_q` keeps its meaning ("some tag write pending").
- Lead: WAYS=1 costs +1 RAMB18 (wbseq moves to the set RAM): accepted, to keep one RTL path.
- Lead: TB/probe updates (A11) are done together with the RTL change.

## A1. Scope
Changes: cache_ss_pkg (param), cache_axi_wrapper (param + index width formula), cache_subsystem (param + `rob_way` bundle), cache_filter (tag storage, S2 decision, S3 set-state write, flush/reset writes, probes), cache_exec (ROB `way` field, data address).
Unchanged: cache_line_splitter, cache_wbuf, cache_mem_if, cache_data_ram (DEPTH 512), cache_fifo, credits, FRQ/wbseq window logic, invalidation handshake, arbiter, hash functions, all cache_axi_wrapper ports, all client latencies.

## A2. Parameters and geometry
- cache_ss_pkg.sv: `localparam int unsigned CACHE_WAYS = 4;`
- cache_axi_wrapper.sv: `parameter CACHE_WAYS = cache_ss_pkg::CACHE_WAYS`; `INDEX_BITS = $clog2(CACHE_SIZE) - OFFSET_BITS - $clog2(CACHE_WAYS)`; pass `.WAYS(CACHE_WAYS)`; `CACHE_SIZE` / `CACHE_BLOCK_SIZE` default to the cache_ss_pkg values and `CACHE_SIZE` is passed down to cache_subsystem and cache_filter (the geometry assert checks against that parameter, not the package). Existing instances (dpa_lane.sv:625, compute_logic_wrapper.sv:446, unit TB) stay legal and get 4 ways.
- cache_subsystem.sv: `parameter int unsigned WAYS = cache_ss_pkg::CACHE_WAYS`, passed to cache_filter and cache_exec; new `logic [L_WAYW-1:0] rob_way`.
- Localparams (filter/exec/subsystem): `L_WB = $clog2(WAYS)` (0 at WAYS=1), `L_WAYW = (L_WB < 1) ? 1 : L_WB`, `L_RKW = L_WAYW`, `NUM_SETS = 1 << INDEX_BITS`.
- Elaboration `$fatal` in cache_filter: WAYS in {1,2,4,8}; NUM_SETS >= 2; `(1 << (L_WB + INDEX_BITS + L_BEAT_BITS)) * (DATA_WIDTH/8) == CACHE_SIZE` (the parameter; all numbers below are for CACHE_SIZE = 32 KB, the geometry scales: sets = CACHE_SIZE / (L x WAYS)).
- Tag width TB = 32 - log2(CACHE_SIZE/WAYS): at 32 KB 17/18/19/20 for W = 1/2/4/8, at 64 KB 16/17/18/19 (independent of L). Smallest geometry: 16 sets (32 KB, L=256, W=8), 32 sets at 64 KB.

| WAYS=4 | L=64 | L=128 | L=256 |
|---|---|---|---|
| 32 KB: sets / IB | 128 / 7 | 64 / 6 | 32 / 5 |
| 32 KB: TB | 19 | 19 | 19 |
| 32 KB: data addr {way, set, beat} | 2+7+0 = 9 | 2+6+1 = 9 | 2+5+2 = 9 |
| 64 KB: sets / IB | 256 / 8 | 128 / 7 | 64 / 6 |
| 64 KB: TB | 18 | 18 | 18 |
| 64 KB: data addr {way, set, beat} | 2+8+0 = 10 | 2+7+1 = 10 | 2+6+2 = 10 |

(Data RAM depth = CACHE_SIZE / 64 B beats: 512 words at 32 KB, 1024 at 64 KB = 16 RAMB36 at 512 b wide.)

Hash: `set = idx ^ fold(tag)`, IB = INDEX_BITS, existing `cache_set_hash` / `cache_idx_unhash`, unchanged.

## A3. Tag storage (cache_filter)
```
typedef struct packed { logic valid; logic dirty; logic [L_TB-1:0] tag; } we_t;                 // L_WE_W = 2 + L_TB
(* ram_style = "block" *) logic [L_WE_W-1:0] tag_ram [WAYS][NUM_SETS];
typedef struct packed { logic [L_SEQ_W-1:0] wbseq; logic [WAYS-1:0][L_RKW-1:0] rank; } se_t;   // L_SE_W = L_SEQ_W + WAYS*L_RKW
(* ram_style = "block" *) logic [L_SE_W-1:0] set_ram [NUM_SETS];
```
- Read, latency 2 as today: `for w: tag_rd_q[w] <= tag_ram[w][tag_rd_addr]; tag_rdata_raw[w] <= tag_rd_q[w]; set_rd_q <= set_ram[tag_rd_addr]; set_rdata_raw <= set_rd_q;`. The `tag_rd_addr` mux is unchanged. The second register must be absorbed as DOB_REG.
- Way RAM write (registered request, lands at the end of S3): `for w: if (tag_wr_we_q[w]) tag_ram[w][tag_wr_addr_q] <= tag_wr_data_q;`. `tag_wr_data_q` is shared by all ways; `tag_wr_we_q[WAYS-1:0]` is new (reset 0); `tag_wr_en_q` = some write pending (used by blk, drained, SVA).
- Set RAM write (combinational from S3, same edge as the way write): `set_wr_en = s3_v_q || tag_wr_rst_q; set_wr_data = tag_wr_rst_q ? SET_INIT : {wbseq_new, rank_new}; SET_INIT = {wbseq 0, rank[w] = w}; if (set_wr_en) set_ram[tag_wr_addr_q] <= set_wr_data`. `tag_wr_rst_q` is new (reset 0) and loads `tag_ram_state == RESET` every cycle. `s3_v_q` and `tag_wr_rst_q` are never 1 together.
- wbseq per set stays correct: a re-fetch of line X can only be outstanding behind write-backs from X's own set (the set is a function of the line); wb_ack_ptr advances in order, so waiting for the set's newest write-back (k1 >= seq(WB X)) covers WB X. k1 is the set's wbseq before this lookup's own eviction, so a fill never waits for its own victim (H8/H16 unchanged). Cost: a possible extra wait behind another way's write-back (performance only, at most one HBM B round trip; sticky `wait_v` prevents deadlock).
- BRAM (RAMB18 SDP each): W=1: 2 (today 1); W=2: 3; W=4: 5 (4 way RAMs x 21 b, depth 128/64/32, + set RAM 15 b); W=8: 9. One wide word is not possible (4 x 21 = 84 b > 72 b, and byte enables cannot write one 21-bit way).
- Fallback if the 3-D array is not inferred as WAYS RAMB18: `gen_way[w]` generate blocks, each with its own `(* ram_style="block" *) logic [L_WE_W-1:0] tag_ram [NUM_SETS]`; TB probes then use a constant-index `case`. Check the synth_design "RAM inference" lines.

## A4. S2 decision (`te_w = we_t'(tag_rdata_raw[w])`, `se = se_t'(set_rdata_raw)`)
```
hit_oh[w]   = te_w.valid && te_w.tag == s2_q.tag
inv[w]      = !te_w.valid;  any_inv = |inv;  inv_oh = lowest set bit of inv
lru_oh[w]   = (se.rank[w] == L_RKW'(WAYS-1))
vict_oh     = any_inv ? inv_oh : lru_oh                 // independent of the compares
s2_hit      = |hit_oh                                   // existing probe, same meaning
s2_sel_oh   = s2_hit ? hit_oh : vict_oh
s2_way      = s2_hit ? enc(hit_oh) : enc(vict_oh)       // NEW probe, valid with s2_v_q
s2_vict_inv = !s2_hit && any_inv                        // NEW probe
s2_vdirty   = !s2_hit && !any_inv && |(lru_oh & dirty_vec)
s2_fill     = !s2_hit && !(s2_q.is_wr && s2_q.full)    // unchanged
vtag        = te[enc(vict_oh)].tag
hit_dirty   = |(hit_oh & dirty_vec)
lt[i][j]    = (se.rank[i] < se.rank[j]), lt[i][i] = 0  // registered to S3
```
Tag write request (same priority as today):
```
default: addr = s2_q.idx;        data = {1, s2_q.is_wr | hit_dirty, s2_q.tag}; we = s2_v_q ? s2_sel_oh : '0
RESET:   addr = tag_ram_reset_i; data = '0;                                     we = '1
fl_v2_q: addr = fl_idx2_q;       data = {0, 0, fl_tag2_q};                      we = flush_hit_oh   // flush_hit_oh[w] = te_w.valid && te_w.tag == fl_tag2_q
tag_wr_en_d  = RESET || (fl_v2_q && |flush_hit_oh) || s2_v_q
tag_wr_rst_d = (tag_ram_state == RESET)
```
`wb_dec_ptr_q++` when `s2_v_q && s2_vdirty` (unchanged). The wbseq term leaves `tag_wr_data_d` and moves to S3. New `s3_q` fields: `way` (L_WAYW), `sel` (WAYS), `rank` (WAYS x L_RKW), `lt` (WAYS x WAYS); `k1 = se.wbseq` and `dec_b` keep their meaning; `vtag` is the muxed value.

## A5. S3
```
inc[i]      = |(s3_q.sel & s3_q.lt[i])          // ways more recent than the selected one age by 1
rank_new[i] = s3_q.sel[i] ? '0 : s3_q.rank[i] + L_RKW'(inc[i])
wbseq_new   = s3_q.vdirty ? s3_q.dec_b : s3_q.k1
rob_way     = s3_q.way                          // ROB/FRQ pushes otherwise unchanged
```

## A6. LRU rules (rank 0 = MRU, WAYS-1 = LRU; ranks always a permutation)
- Read or write hit: the hit way becomes MRU; ways with a smaller old rank get +1; a hit on the MRU way changes nothing.
- Miss with fill, and full-line write skip (no fill, dirty=1): the victim (lowest invalid way, else the rank WAYS-1 way) becomes MRU by the same rule.
- Invalidation flush: ranks untouched (set RAM not written); the invalidated way is preferred by invalid-first.
- Reset walk: rank[w] = w, wbseq = 0, all ways {0, 0, 0}.
- The update happens at lookup (S3), in lookup order.
- Rejected: tree-PLRU (3 b/set at W=4, 7 at W=8, ~15 LUT less at W=4); true LRU costs no extra BRAM here.

## A7. Timing (4.0 ns)
- All latencies unchanged (read hit S0 c0+1 ... rvalid c0+9; 3-bubble same-set window; invalidation). Reset walk = NUM_SETS cycles (128 at L=64, W=4). Throughput 1 lookup/cycle.
- Same-set blocking stays per set over all ways. Fewer sets means more same-set pairs, but consecutive lines still map to consecutive sets.
- Estimated levels at W=4: S0 ~5 (blk compares 2 bits narrower); S2 ~5-6 (19-bit compare LUT+CARRY8 2, `|hit` 1, sel->we 1, way/vdirty/fill 1-2; the victim path runs in parallel; the wbseq mux leaves S2); S3 -> set RAM DIN 3 levels (4 at W=8).
- Risks, in order:
  - (a) `tag_rd_addr` fans out to WAYS+1 BRAMs on the S0 path. Mitigations: duplicate the address mux per RAM / max_fanout, or LUTRAM way RAMs (`ram_style="distributed"`, same 2 registers, ~40 LUT per way at L=64). No spec change needed.
  - (b) S2 at W=8: `|hit` over 8 adds 1 level; `!any_inv`/`vict_oh` are already in parallel.
  - (c) S3 -> BRAM DIN. Fallback: register the set write and add `(set_wr_en_q && set_wr_addr_q == idx)` to blk (+1 bubble on the same set only; needs lead approval).
  - Last resort: an extra S2b stage (+1 hit latency, +1 same-set bubble): needs user approval.

## A8. cache_exec
- ROB entry: `way [L_WAYW]` after `idx`; new input `rob_way`.
- `L_AW = L_WB + INDEX_BITS + L_BEAT_BITS` (= 9).
- `waddr = (L_AW'(rob_h.way) << (INDEX_BITS + L_BEAT_BITS)) | (L_AW'(rob_h.idx) << L_BEAT_BITS) | L_AW'(b)` (the way term drops at W=1).
- `coll` unchanged as an expression, now over {way, set, beat}. The victim read uses the same `waddr` (victim way = allocated way). `wba_line` unchanged (`{vtag, unhash(vtag, idx)}`). cache_data_ram unchanged (512 deep, 8 RAMB36).

## A9. Hazards and in-flight work
- H1/H2 unchanged.
- H7, victim chosen while an older ROB entry fills or uses that way: safe. Lookup order = tag/LRU update order = ROB order, so the slot {way, set} goes allocate X -> fill -> uses of X -> evict X in ROB order; the younger entry's victim read happens at its execution, after the older fill write (H4/H5 collision stall).
- Fills to one set: up to N_MSHR = 32 in flight, including the same way twice (allocated and evicted before its fill arrives): correct for the same reason, the cost is a wasted fill.
- New invariant: no two valid ways of a set hold the same tag (allocation only on a miss over all ways; same-set lookups serialized).
- Credits, FRQ/wbseq/inwin/wb_ack_ptr unchanged.
- Invalidation: drained precondition unchanged; walk 1 page/cycle; each read compares all ways and writes only the matching way. Pages that hash to the same set within 3 cycles are safe: different tags match different ways (or none), each write is {0, 0, own tag} on its own way. The `NUM_SETS >= 4` assert becomes `NUM_SETS >= 2`.

## A10. Reset
New resets: `tag_wr_we_q = '0`, `tag_wr_rst_q = 0`. New `s3_q` fields and `lt` are not reset. Way and set RAMs are initialized by the walk.

## A11. Probes (cache_filter, stable names)
- Kept: `s2_v_q`, `s2_q.{is_wr, id, idx (hashed set), tag}`, `s2_hit`, `s2_vdirty`, `s2_fill`, `rob_cnt`, `fills_out`, `wb_out`, `tag_ram_state`, `invalid_valid`, `accept`, `s0_req.id`, `tag_wr_en_q`.
- New: `s2_way`, `s2_vict_inv`, `s2_hit_oh`.
- Arrays: `tag_ram[way][set]` entry {valid, dirty, tag[TB]} (valid at bit TB+1, dirty at TB); `set_ram[set]` entry {wbseq[7], rank[WAYS][L_RKW]} with rank[w] at `[w*L_RKW +: L_RKW]`.
- TB updates: tb_dpa_lane.sv:240-250 (IXB includes `- $clog2(CACHE_WAYS)`, set from `awq_h`/`arq_h`, "harm" check over all ways); tb_dpa_lane_prof.svh:262 `PF_NSET = CACHE_SIZE / (L * CACHE_WAYS)`; unit TB `NSET = 32768/(L*WAYS)`, T9/N14 stale pokes `CFI.tag_ram[w][s] = {1, 1, TGB'(6+w)}` for every w.

## A12. SVA (ifndef SYNTHESIS)
- `s2_v_q |-> $onehot0(s2_hit_oh) && $onehot(s2_sel_oh)`
- ranks are a permutation at S2
- no duplicate valid tags in a set at S2
- `s2_v_q && !s2_hit && any_inv |-> !valid[s2_way]`
- `s3_v_q |-> tag_wr_en_q && tag_wr_addr_q == s3_q.idx`
- `!(s3_v_q && tag_wr_rst_q)`
- `$onehot0(flush_hit_oh)` during the flush

## A13. Resources (estimates, W=4 vs today)
BRAM +4 RAMB18 (data array unchanged, 8 RAMB36); W=8 +8; W=1 +1. LUT ~+150..250, FF ~+80..120 at W=4; W=8 ~+450 LUT, +250 FF.

## A14. Unit tests (cache_subsystem/tb), sweep W in {1,2,4,8} x L in {64,128,256}
The TB gets a WAYS parameter (`-defparam`, `-W` in run_tb_cache_subsystem.sh); `A(tag, set, off)` builds addresses in the hashed set.
- AS1 LRU order: fill the W ways of a set, touch them in a permutation (read and write hits), miss with a new tag: `s2_way` = LRU way; re-reading the LRU line costs 1 HBM AR, the others 0. All 24 permutations at W=4, random at W=8; include a full-line write skip as the allocation (must become MRU).
- AS2 all ways dirty, then a miss: exactly 1 AW with the LRU line's data; the other W-1 still hit.
- AS3 W lines in one set, two passes: the second pass gives 0 AR, 0 AW.
- AS4 W+1 conflicting lines cyclic: every access misses; data correct with writes mixed in.
- AS5 invalid first: after reset W misses allocate ways 0..W-1; invalidate the page of way k (not LRU); the next miss allocates way k with no AW; the others still hit.
- AS6 same-set back-to-back across ways: exactly 3 bubbles between same-set accepts; hit on way A while way B's fill is pending returns in order; write X then read Z (other way) while X's fill is pending; AR/AW tie in one set.
- AS7 victim with its fill in flight: W+1 misses to one set back to back, HBM latency 200: data correct, no AW, R in order.
- AS8 re-fetch after dirty eviction: evict dirty X, evict another dirty line of the same set, re-read X: AR(X) only after B(WB X) with B delayed 500; no deadlock.
- AS9 flush with ways: range covering lines in several ways of a set plus one out-of-range line in the same set: only matching ways cleared, dirty lines dropped (no AW), the out-of-range line still hits.
- AS10 reset: stale valid+dirty in all ways and a non-permutation rank; after the walk all ways miss clean, rank SVA holds.
- AS11 WAYS=1 equivalence: same seeds, cycle-by-cycle trace of client and m_axi_mem channels vs a golden trace from the pre-change RTL: identical.
- AS12 random integrity at W=2/4/8: reference memory, 2-4 sets x 2W tags plus a uniform mix, random readies, interleaved invalidations, all SVA on.

## As-built notes (2026-12-04)

Implemented as specified (cache_ss_pkg CACHE_WAYS / CACHE_WAYS_DEFAULT, cache_filter, cache_exec, cache_subsystem, cache_axi_wrapper). Probes s2_way / s2_vict_inv / s2_hit_oh and the SVAs of A12 exist in cache_filter. Review items folded in: stale cache_filter comment fixed, NUM_SETS >= 2 assert, INDEX_BITS <= CACHE_MAX_IB and tag width <= 32 elaboration asserts (cache_filter, cache_exec), uarch_cache_v2.md section 17 fix.

Verification (Xcelium 23.03):
- Unit bench (tb/run_tb_cache_subsystem.sh): all tests (t*, n1..n19, as1..as10, as12) pass at W in {1,2,4,8} x L in {64,128,256} (hash on), and at W=1/W=4 L=64 with the hash off (N19 is skipped with the hash off: consecutive pages never share a set).
- AS11 (tb/run_as11_equiv.sh): the client + m_axi_mem cycle trace at WAYS=1 is identical to the pre-change RTL for L = 64/128/256, seeds 1-3 (the golden is a copy of the pre-change cache_subsystem/*.sv; both use the same CACHE_N_MSHR / CACHE_N_ROB).
- Lane regressions: see the report of the change; Vivado OOC synthesis not yet run (timing of S2/S3 at 4.0 ns is the A7 risk).

Deviations / notes:
- The unit bench takes N_MSHR / N_ROB from cache_ss_pkg (CACHE_N_MSHR / CACHE_N_ROB, currently 16 / 16) instead of the hard-coded 32 / 64; N4 expects N_MSHR-1 ARs outstanding.
- Lane aliasing helper: alias k of a buffer is k*WAYS way-sized steps (32 KB apart), more than WAYS aliases are needed to force an eviction; the ring of 128 entries needs a power-of-two number of aliased buffers (NB_ALIAS = max(4, 2*WAYS)).
- Known hazard exposed by the higher retention (not an RTL change): see the lane collide finding below.

Lane collide finding (W >= 2 with the hash, L=64): a mode-01 packet whose header line holds an older dirty copy (earlier mode-11 packet at the same address) loses the race when that stale dirty line is evicted by an unrelated write miss after dm_control's memory write of the new packet landed: the write-back (old bytes) reaches HBM after the memory-DM write, so the HBM image of the header differs until the newer dirty header line is written back. The cache itself is coherent (the CE / PR read the new header). With W=1 the stale line is evicted long before the packet arrives, so the window does not show. dm_control's mode-01 pre-invalidation starts at the first line after the header (spec F7b), so it does not drop the header line.

Vivado OOC synthesis (lead's run; cache_axi_wrapper, CACHE_SIZE 64 KB, L=128, hash on, 250 MHz, xcu55c):
- W=4: WNS +1.670 ns, 6814 LUT, 9330 FF, 18.5 BRAM.
- W=8: WNS +1.886 ns, 6791 LUT, 9398 FF, 20.5 BRAM.
- The per-way tag RAMs and set_ram are each inferred as RAMB18; the data RAM (1Kx512 XPM) is 16 RAMB36.
- Worst path overall: line_splitter address arithmetic. Worst cache_filter path: tag/set RAM address, +2.03 ns slack at W=8, 5 logic levels.

CACHE_SIZE plumbing (post-review): cache_axi_wrapper -> cache_subsystem -> cache_filter carry a CACHE_SIZE parameter (default cache_ss_pkg::CACHE_SIZE); the unit bench takes NSET = cache_ss_pkg::CACHE_SIZE / (L x WAYS) and passes the package size to the wrapper. Unit sweep W in {1,4,8} x L in {64,128} at 64 KB passes.
