# uarch: cache_filter tag RAM to BRAM, mailbox clear on lane reset

Status: approved by the user (tag RAM restructure; option (a) for the stale-GO gap, C6/D23). Lead review done. Timing/resource numbers are estimates until the OOC run.

## 1. cache_filter tag RAM to BRAM

Problem (OOC post-route, 250 MHz, xcu55c-2L): `[Synth 8-7186] ram_style="block" is ignored ... tag_ram` (cache_filter.sv:144) → 9728 FF + ~25k LUT of 512:1 muxes. Causes: three write addresses (read_req_index, write_req_index, flush_index) and a combinational read at flush_index (FLUSHING compare) besides the two registered reads (read_current_line, write_current_line). Failing paths: flush -1.512 ns, AR lookup -1.138, AW lookup -0.936.

Scope: only cache_filter.sv. Ports and handshake semantics of cache_filter / cache_subsystem / cache_axi_wrapper unchanged; cache_ss_pkg unchanged. Unchanged: ar_grant/aw_grant/prefer_w_q, invalidation start condition, malformed-range ack, page_mover issue, datapath mux, tag-update sources and their states.

Must keep (guarded by tests): FLUSHING clears valid AND dirty on a tag match; AR/AW arbitration (FSMs never accept in the same cycle); invalidation handshake (invalid_valid held until a 1-cycle invalid_done; starts only with both FSMs IDLE); eviction waits for B (page_mover).

### 1.1 Geometry
OFFSET = clog2(CACHE_BLOCK_SIZE), INDEX = clog2(32 KB) - OFFSET, entry {valid, dirty, tag[17]} = 19 b.
L=64: 512 sets; L=128: 256; L=256: 128. One RAMB18 in every case; keep `ram_style="block"`.

### 1.2 Tag RAM (inferred SDP, keep the array name `tag_ram` and type `cache_tag_t`: tb_dpa_lane.sv probes tag_ram[idx].valid/.tag)
- Write: `always_ff @(posedge aclk) if (tag_wr_en_q) tag_ram[tag_wr_addr_q] <= tag_wr_data_q;` (single port, all inputs registered).
- Read: `tag_rd_q <= tag_ram[tag_rd_addr];` then `tag_rdata <= tag_rd_q;` (no reset/enable: second stage = DOREG). Read enable tied to 1; data used exactly 2 cycles after the read is issued (accept cycle or FLUSHING cycle).
- `tag_rd_addr = (tag_ram_state==FLUSHING) ? flush_index : (s_axi_awvalid && (!s_axi_arvalid || prefer_w_q)) ? awaddr index : araddr index;` (select equals aw_fire whenever a fire happens).

### 1.3 Registered write request (decided at t, written at end of t+1). tag_wr_en_q sync reset 0; addr/data no reset. Priority:
| # | Condition | addr_d | data_d {valid,dirty,tag} |
|---|---|---|---|
| 1 | tag_ram_state==RESET | tag_ram_reset_i | {0,0,0} |
| 2 | fl_v2_q && flush_hit | fl_idx2_q | {0,0,tag_rdata.tag} |
| 3 | r_invalid_tag (CHECK_TAG miss) | read_req_index | {0,tag_rdata.dirty,tag_rdata.tag} (clears valid only, as before) |
| 4 | r_update_tag | read_req_index | {1,0,read_req_tag} |
| 5 | w_invalid_tag | write_req_index | {0,tag_rdata.dirty,tag_rdata.tag} |
| 6 | w_update_tag | write_req_index | {1,0,write_req_tag} |
| 7 | w_tag_as_dirty | write_req_index | {1,1,write_req_tag} (full word; equals old dirty-only write since entry is {1,write_req_tag} at ACCESS_CACHE) |
`flush_hit = tag_rdata.valid && tag_rdata.tag == fl_tag2_q`. Rows 3-7 are mutually exclusive (FSMs exclusive). Compute addr_d/data_d from registered selects; only tag_wr_en_d depends on the compare.

### 1.4 Flush pipeline (RMW, 1 page/cycle)
Registers: fl_v1_q, fl_v2_q (sync reset 0); fl_tag1_q/fl_tag2_q, fl_idx1_q/fl_idx2_q (no reset). Every cycle: fl_v1 <= (state==FLUSHING), fl_tag1 <= flush_tag, fl_idx1 <= flush_index; stage 2 <= stage 1.
tag_ram_state_t: {RESET=0, READY=1, FLUSHING=2, FLUSH_DRAIN=3} (READY stays 1 for the tb monitor).
| State | Transition | Action |
|---|---|---|
| RESET | reset_i == NUM_SETS-1 → READY | row 1 write, reset_i++ |
| READY | unchanged (start → FLUSHING, malformed → done) | unchanged |
| FLUSHING | flush_page == flush_page_end → FLUSH_DRAIN (no done here); else flush_page++ | read at flush_index |
| FLUSH_DRAIN | !fl_v1_q && !fl_v2_q → READY, invalid_done_reg <= 1 | none |
invalid_done_reg stays a 1-cycle pulse. Last write lands before invalid_done.

### 1.5 FSM changes
- state_t → logic [3:0], existing values 0-7 kept, add TAG_WAIT = 4'd8 (tb compares == 3'd0 for IDLE: keep IDLE = 0).
- IDLE accept: add `&& !tag_wr_en_q` on both FSMs; next state TAG_WAIT instead of CHECK_TAG. TAG_WAIT → CHECK_TAG.
- CHECK_TAG uses tag_rdata: hit = tag_rdata.valid && tag_rdata.tag == req_tag; evict decision on tag_rdata.dirty.
- read_current_line / write_current_line: load tag_rdata in CHECK_TAG (sync/async reset as today); still used by page_mover_req for the eviction address.

### 1.6 Hazards (no bypass needed)
H1 lookup vs pending write: guard !tag_wr_en_q (only stalls the first READY cycle after RESET). H2 one FSM's dirty update vs other FSM's lookup: serialized (accept needs other FSM IDLE) + H1. H3 flush read vs pending FSM write: flush starts with both FSMs IDLE. H4 flush RMW same index within 3 pages: needs NUM_SETS ≤ 3 → assert NUM_SETS >= 4. H5 accept during flush: blocked (not READY). H6 unconsumed read colliding with write: SDP only corrupts read data.

### 1.7 Latency
Hit: +1 cycle (c+2 → c+3 to m_cache_ar/awvalid). Clean/dirty miss: +1. Invalidation of N pages: s+N+1 → s+N+4 (+3 once). Malformed range: unchanged. First accept after reset: +1.

### 1.8 Tests
Full lane regression at L 64/128/256 and EC 0, plus tb_cache_filter (cache_subsystem/tb/sim_cache_filter.do). Add: (a) stale tag at NUM_SETS-1 before reset, AR to it at first cycle after reset must miss; (b) write hit then immediate AR to same set, other tag, must evict; (c) flush range wrapping past NUM_SETS with dirty lines at both pages of one index; (d) sim-only shadow array with old immediate-write semantics, assert tag_rdata == shadow at CHECK_TAG; (e) SVA under `ifndef SYNTHESIS`: (ar_fire||aw_fire) |-> !tag_wr_en_q; !(ar_fire && aw_fire); $onehot0({r_state!=IDLE, w_state!=IDLE}).

## 2. Mailbox clear on lane reset (option (a))

Facts: desc_mem is `rtl_bram` (cache_bram.sv), 512 × 64 b, single port behind axi_to_mem, mem_gnt tied to 1; reset desc_mem_reset_n = axis_rstn. desc_mux, host CDC destination and CE (ref_areset_n) are on axis_rstn. Mailbox = 16 harts × 8 B = words 0..15 (DESC_MBOX_OFFSET = 0).

Design: stall at the memory port inside rtl_bram.
- rtl_bram gets `parameter int unsigned CLR_WORDS = 0` (0 → nothing generated; the cache_axi_wrapper and compute_logic_wrapper instances are unchanged).
- dpa_pkg: `localparam int unsigned DESC_MBOX_BYTES = 'h80;` dpa_lane: desc_mem `.CLR_WORDS(DESC_MBOX_BYTES / (ce_DataWidth/8))` = 16, and an assertion DESC_MBOX_OFFSET == 0.
- gen_clr (CLR_WORDS > 0): clr_busy_q, clr_idx_q[$clog2(CLR_WORDS)], sync reset: busy <= 1, idx <= 0; then if busy: idx == CLR_WORDS-1 ? busy <= 0 : idx++.
- mem_gnt = !clr_busy_q (1 when CLR_WORDS = 0). axi_we/axi_re qualified by mem_gnt; mem_rvalid <= mem_req && mem_gnt.
- One port, registered select: addr = busy ? clr_idx : mem addr; wdata = busy ? 0 : wdata; strb = busy ? '1 : strb. Write when busy or axi_we, else read on axi_re.
- Timing: 16 cycles after axis_rstn release, first access granted at cycle 16. lane_rst_done unchanged (+3). Host writes in the window are stalled, not lost.
- Confirm in sim that pulp axi_to_mem handles mem_gnt = 0 as a stall (axi_to_mem.sv:58-60).
- Not cleared on purpose: job area 0x080-0x3FF, RX ring, TX ring (stale TX VALID still replays after a lane reset: left to the driver clear, D23).

Tests: stalego passes and joins the default regression (remove KNOWN-FAILING marking and its xfail line); extend it: backdoor non-zero writes to all 16 mailbox words, job word 0x080 and RX word 0x800 during reset, then check mailbox == 0 and the others unchanged. t_reset: lane_rst_done delay stays 3. SVA in rtl_bram: mem_rvalid |-> $past(mem_req && mem_gnt); on $fell(clr_busy_q) mem[0..CLR_WORDS-1] == 0.
