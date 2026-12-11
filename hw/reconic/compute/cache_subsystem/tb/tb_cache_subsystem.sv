`timescale 1ns/1ps
//==============================================================================================
// tb_cache_subsystem: self-checking unit testbench of the DPA lane cache v2 (uarch_cache_v2.md), DUT = cache_axi_wrapper
//   (the wrapper keeps the s_axi / m_axi_mem AXI_BUS ports and the splitter, so the whole cache path s_axi -> HBM is under test).
//
//   AXI client driver (tb_cache_subsystem_client.svh)  -> s_axi -> cache_axi_wrapper -> m_axi_mem -> tb_cache_hbm_model
//   reference memory (refw: 64 B words, byte accurate; fallback = the HBM model's content) -> every R beat is compared on the
//   lanes of its transfer; every B is checked for id/order/OKAY; HBM AR/AW/W/B are checked by the HBM model (attributes, write-back
//   ordering, strobes) and counted by the tests (hb_snap / hb_expect).
//
// Run: +test=<name>|all  +seed=<n> (also -svseed)   parameters L = 64 | 128 | 256 (CACHE_BLOCK_SIZE of the wrapper), WAYS = 1 | 2 | 4 | 8
//   t1..t11  : TESTs 1-11 of tb_cache_filter.sv (HBM AR / AW counts instead of page-mover fetch / evict)
//   as1..as12: uarch_cache_ways.md A14 (associativity: LRU, invalid-first, flush with ways, ...); as11 is run by run_as11_equiv.sh
//   n1..n16  : uarch_cache_v2.md s16 N1..N16;  h1 index hash checks, h2 random data integrity over many tags;  n17 reset during traffic;  n18 HBM error responses (ignored by the cache)
// Plusargs: +tmo=<cycles> per-test timeout, +nops=<n> (n12), +noprobe (no hierarchical probes: compile with -define NO_PROBES)
// Verdict lines: "TESTRES <name> PASS|FAIL" per test, then "TEST PASSED" / "TEST FAILED: ..."
//==============================================================================================
module tb_cache_subsystem;
  import tb_cache_pkg::*;

  parameter int L = 64;
  parameter int WAYS = 4;                      // associativity of the DUT (1, 2, 4, 8); xmelab -defparam tb_cache_subsystem.WAYS
  parameter int IDW  = 4;                      // AXI ID width of the wrapper ports (I1: CacheIdWidth 4 default, 2 with CE_VEX); xmelab -defparam tb_cache_subsystem.IDW
  localparam int OB   = $clog2(L);
  localparam int NSET = cache_ss_pkg::CACHE_SIZE / (L * WAYS);    // sets
  localparam int IB   = $clog2(NSET);
  localparam int TGB  = 32 - OB - IB;
  localparam int BPL  = L / 64;
  localparam int N_MSHR = cache_ss_pkg::CACHE_N_MSHR, N_ROB = cache_ss_pkg::CACHE_N_ROB;   // the DUT defaults
  // OOO_EN of the DUT (uarch_cache_v3.md): the run script defines TB_HAS_OOO when cache_ss_pkg has CACHE_OOO_EN (then the value of the
  // package is used, CACHE_OOO_EN_DEFAULT of -O included); a v2 RTL has none: OOO_EN = 0 and every OOO-only test is reported SKIPPED.
`ifdef TB_HAS_OOO
  localparam bit OOO_EN = (cache_ss_pkg::CACHE_OOO_EN != 0);
`elsif TB_OOO_STUB
  localparam bit OOO_EN = 1;       // compile / mechanics check of the OOO tests on a v2 RTL (probes are TB-local zeros): the OOO tests are expected to FAIL there
`else
  localparam bit OOO_EN = 0;
`endif
  localparam int IDN = 1 << IDW, HID = IDN - 1, WID = IDN - 2;     // number of ids; ids of the OOO tests for the hits / for other-id writes (distinct from the miss ids)
  localparam int N_MQ = 64, N_HQ = 8, N_RD = 48, N_WR = 16;        // uarch_cache_v3.md section 1 (RTL pkg: CACHE_N_MQ / _N_HQ / _N_WR)
  localparam int ROB_MAX = OOO_EN ? N_MQ : N_ROB;                  // upper bound of rob_cnt (v3: rd_cnt + wr_cnt <= 64)
  // fills / write-backs that can be in flight at most (N_MSHR sweep points 2..64): v2 is also limited by its request queue (N_ROB = 16), v3 fills by the S0 read credit N_RD
  localparam int LIM_FILL = OOO_EN ? ((N_MSHR < N_RD) ? N_MSHR : N_RD) : ((N_MSHR < N_ROB) ? N_MSHR : N_ROB);
  localparam int LIM_WB   = N_MSHR;                                // measured: v2 reaches N_MSHR write-backs in flight at N_MSHR 32 / 64 too
`ifndef NO_PROBES
  `define CFI dut.cache_subsystem_instance.cache_filter_instance
`endif
  `define CSI dut.cache_subsystem_instance
  // credit probes: in OOO mode the filter's rob_cnt / fills_out / wb_out are tied 0, the scheduler outputs carry them (uarch_cache_v3.md s11)
`ifdef TB_HAS_OOO
  `define V3_SCH  `CSI.gen_ooo.cache_sched_ooo_instance
  `define V3_BEAT `CSI.gen_ooo.cache_beat_ooo_instance
  `define PRB_ROB   `V3_SCH.rob_cnt
  `define PRB_FILLS `V3_SCH.fills_out
  `define PRB_WBO   `V3_SCH.wb_out
`else
  `define PRB_ROB   `CFI.rob_cnt
  `define PRB_FILLS `CFI.fills_out
  `define PRB_WBO   `CFI.wb_out
`endif

  // ---------------------------------------------------------------- clock, reset, interfaces
  logic clk = 0;
  logic rstn = 0;
  always #2 clk = ~clk;                       // 250 MHz

  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(512), .AXI_ID_WIDTH(IDW), .AXI_USER_WIDTH(1)) s_axi ();
  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(512), .AXI_ID_WIDTH(IDW), .AXI_USER_WIDTH(1)) m_axi_mem ();

  logic        invalid_valid = 0;
  logic [31:0] invalid_address_start = 0, invalid_address_end = 0;
  logic        invalid_done;

  cache_axi_wrapper #(
    .ADDR_WIDTH       (32),
    .DATA_WIDTH       (512),
    .ID_WIDTH         (IDW),
    .CACHE_SIZE       (cache_ss_pkg::CACHE_SIZE),
`ifdef OLD_RTL
    .CACHE_BLOCK_SIZE (L)                  // pre-ways RTL (AS11 golden trace): direct mapped, no CACHE_WAYS parameter
`else
    .CACHE_BLOCK_SIZE (L),
    .CACHE_WAYS       (WAYS)
`endif
  ) dut (
    .aclk                  (clk),
    .aresetn               (rstn),
    .s_axi                 (s_axi),
    .m_axi_mem             (m_axi_mem),
    .invalid_valid         (invalid_valid),
    .invalid_address_start (invalid_address_start),
    .invalid_address_end   (invalid_address_end),
    .invalid_done          (invalid_done)
  );

  tb_cache_hbm_model #(.L(L), .ID_W(IDW)) hbm (.clk(clk), .rstn(rstn), .s(m_axi_mem));

  longint unsigned cyc = 0;
  always @(posedge clk) cyc <= cyc + 1;

  // independent HBM-side order monitor (F7 / H8): an AR to a line with an AW and no B yet. Works on every RTL version.
  // (cache_order_checker, with the S3 / grant event ports, is bound only when the v3 RTL exposes them: tb_cache_subsystem_ooo.svh, CACHE_ORDER_CHK_BIND)
  cache_hbm_order_mon #(.L(L)) hbm_order_mon_inst (
    .aclk(clk), .aresetn(rstn),
    .m_ar_valid(m_axi_mem.ar_valid), .m_ar_ready(m_axi_mem.ar_ready), .m_ar_addr(m_axi_mem.ar_addr),
    .m_aw_valid(m_axi_mem.aw_valid), .m_aw_ready(m_axi_mem.aw_ready), .m_aw_addr(m_axi_mem.aw_addr),
    .m_b_valid(m_axi_mem.b_valid),   .m_b_ready(m_axi_mem.b_ready)
  );

  // ---------------------------------------------------------------- geometry helpers
  // address with the given tag that maps to the PHYSICAL set `set` (index bits = set ^ fold(tag), cache_ss_pkg hash)
  function automatic logic [31:0] A(int tag, int set, int off);
    logic [15:0] ix = 16'(cache_ss_pkg::cache_idx_unhash(32'(tag), 16'(set % NSET), IB));
    return (32'(tag) << (OB + IB)) | (32'(ix[IB-1:0]) << OB) | 32'(off);
  endfunction
  // raw address {tag, index, off}: no hash (invalidation ranges are address ranges)
  function automatic logic [31:0] AR(int tag, int idx, int off);
    return (32'(tag) << (OB + IB)) | (32'(idx % NSET) << OB) | 32'(off);
  endfunction
  // physical set an address maps to
  function automatic int set_of(logic [31:0] a);
    return int'(cache_ss_pkg::cache_set_hash(32'(a >> (OB + IB)), 16'(a >> OB) & 16'(NSET - 1), IB));
  endfunction
  function automatic int S(int n); return n % NSET; endfunction
  function automatic longint unsigned lkey(logic [31:0] a); return longint'(a) >> 6; endfunction
  function automatic logic [31:0] line_of(logic [31:0] a); return a & ~(32'(L) - 32'd1); endfunction

  // `n`-th line of the run of consecutive raw pages that starts at page {tag0, idx0} (the index carries into the tag)
  function automatic logic [31:0] PGA(int tag0, int idx0, int n);
    return (32'(tag0 * NSET + idx0 + n)) << OB;
  endfunction
  // physical set `set` of the cache holds a stale valid+dirty entry in every way (tag 6+w) and a non-permutation rank
  // (all ways rank 0 / all ones): a reset must clear it (T9, N14, AS10)
  task automatic poke_stale(int st);
`ifndef NO_PROBES
`ifdef OLD_RTL
    `CFI.tag_ram[st] = {1'b1, 1'b1, 7'd0, TGB'(6)};
`else
    for (int w = 0; w < WAYS; w++) `CFI.tag_ram[w][st] = {1'b1, 1'b1, TGB'(6 + w)};
    `CFI.set_ram[st] = '1;
`endif
`endif
  endtask
  // read WAYS new lines (tags tag0 .. tag0+WAYS-1) of a physical set: every older line of the set is evicted
  task automatic evict_set(int st, int tag0);
    for (int k = 0; k < WAYS; k++) rdw(A(tag0 + k, st, 0));
  endtask

  // ---------------------------------------------------------------- reference memory
  logic [511:0] refw [longint unsigned];
  function automatic logic [511:0] ref_get(longint unsigned k);
    return refw.exists(k) ? refw[k] : hbm.get_word(k);
  endfunction
  function automatic logic [511:0] lane_bits(logic [63:0] m);
    logic [511:0] r;
    for (int j = 0; j < 64; j++) r[j*8 +: 8] = {8{m[j]}};
    return r;
  endfunction
  // an invalidation drops the dirty copies: the view of the lines of the range falls back to the HBM content
  function automatic void ref_drop_range(logic [31:0] st, logic [31:0] en);
    longint unsigned ps = longint'(st) >> OB, pe = longint'(en) >> OB;
    longint unsigned ks[$]; longint unsigned k;
    if (ps > pe) return;
    if (refw.first(k)) do begin
      longint unsigned pg = (k << 6) >> OB;
      if (pg >= ps && pg <= pe) ks.push_back(k);
    end while (refw.next(k));
    foreach (ks[i]) refw.delete(ks[i]);
  endfunction

  // ---------------------------------------------------------------- transactions
  class txn;
    int tid;
    bit is_wr;
    logic [3:0]  id;
    logic [31:0] addr;
    int len, size, burst;               // len = AxLEN, size = AxSIZE, burst 0 FIXED 1 INCR 2 WRAP
    int adly = 0, wdly = 0, wgap = 0;   // idle cycles before AR/AW, before the first W beat, percent idle cycles between W beats
    logic [31:0]  baddr [];
    logic [511:0] wd [];  logic [63:0] ws [];
    logic [511:0] ex [];  logic [511:0] ex2 [];  logic [63:0] exm [];
    bit alt;                            // race read: the whole beat may also equal ex2 (the write came first)
    bit done, aw_hs, w_hs_done;
    int beats;
    longint unsigned t_sub, t_done, t_acc;   // submit, completion (last R beat / B), AR / AW handshake at s_axi
    string nm;
  endclass

  // beat addresses (AXI A3.4.1) and byte-lane masks
  function automatic void calc_beats(txn t);
    int n = t.len + 1, nb = 1 << t.size;
    logic [31:0] cur = t.addr, nxt;
    logic [31:0] wl = 32'(n) * 32'(nb);
    logic [31:0] lo = t.addr & ~(wl - 32'd1);
    t.baddr = new[n]; t.exm = new[n];
    for (int i = 0; i < n; i++) begin
      logic [31:0] alg = cur & ~(32'(nb) - 32'd1);
      logic [64:0] mm;
      int off = int'(cur[5:0]), aoff = int'(alg[5:0]);
      t.baddr[i] = cur;
      mm = (65'd1 << (aoff + nb)) - 65'd1;
      mm = mm & ~((65'd1 << off) - 65'd1);
      t.exm[i] = mm[63:0];
      case (t.burst)
        0: nxt = cur;
        1: nxt = alg + 32'(nb);
        default: begin nxt = alg + 32'(nb); if (nxt >= lo + wl) nxt = lo; end
      endcase
      cur = nxt;
    end
  endfunction

  function automatic logic [63:0] rnd64();
    return {$urandom, $urandom};
  endfunction
  function automatic logic [511:0] rnd512();
    logic [511:0] v;
    for (int i = 0; i < 16; i++) v[i*32 +: 32] = $urandom;
    return v;
  endfunction

  // smode: 0 all lanes of the transfer, 1 random subset, 2 contiguous low bytes (packet tail), 3 all but one byte (hole), 4 all but the byte at position 'hole'
  function automatic txn mk_wr(logic [31:0] addr, int len = 0, int size = 6, int burst = 1, int smode = 0, int id = -1);
    txn t = new;
    t.is_wr = 1; t.addr = addr; t.len = len; t.size = size; t.burst = burst;
    t.id = (id < 0) ? 4'($urandom_range((1 << IDW) - 1)) : 4'(id);
    calc_beats(t);
    t.wd = new[len + 1]; t.ws = new[len + 1];
    for (int i = 0; i <= len; i++) begin
      logic [63:0] m = t.exm[i], s;
      t.wd[i] = rnd512();
      case (smode)
        1: s = m & rnd64();
        2: begin int k = $urandom_range(63) + 1; s = m & ((64'd1 << k) - 64'd1); end
        3: begin int h = $urandom_range(63); s = m & ~(64'd1 << h); if (s == m) s = m & ~64'd1; end
        default: s = m;
      endcase
      t.ws[i] = s;
    end
    return t;
  endfunction
  function automatic txn mk_rd(logic [31:0] addr, int len = 0, int size = 6, int burst = 1, int id = -1);
    txn t = new;
    t.is_wr = 0; t.addr = addr; t.len = len; t.size = size; t.burst = burst;
    t.id = (id < 0) ? 4'($urandom_range((1 << IDW) - 1)) : 4'(id);
    calc_beats(t);
    return t;
  endfunction

  txn arq_c[$], awq_c[$], wq_c[$];     // driver queues
  // expected responses: per {id,dir} queues (F2: R in AR order and B in AW order of ONE id; different ids may complete in any order).
  // rexp / bexp keep all outstanding requests in handshake order (counts, quiesce, N17); rq_id / bq_id are the checked queues.
  txn rexp[$], bexp[$];
  txn rq_id[32][$], bq_id[32][$];
  txn r_last_t = null;                            // transaction of the previous accepted R beat (I4 check)
  longint unsigned n_r_ooo = 0, n_b_ooo = 0;      // reads / writes completed while an older request of another id was outstanding
  longint unsigned n_r_interleave = 0;            // R beats of a burst interleaved with another id at a line boundary (I4)
  function automatic void exp_push_r(txn t); rexp.push_back(t); rq_id[int'(t.id)].push_back(t); endfunction
  function automatic void exp_push_b(txn t); bexp.push_back(t); bq_id[int'(t.id)].push_back(t); endfunction
  function automatic void exp_clear();
    rexp.delete(); bexp.delete();
    for (int i = 0; i < 32; i++) begin rq_id[i].delete(); bq_id[i].delete(); end
  endfunction
  function automatic void exp_retire(ref txn q[$], input txn t, ref longint unsigned nooo);   // removes t from the flat list, counts out-of-order completion
    foreach (q[i]) if (q[i] == t) begin if (i != 0) nooo++; q.delete(i); break; end
  endfunction
  int tid_next = 0;

  function automatic void snap_ex(txn t);
    t.ex = new[t.len + 1];
    for (int i = 0; i <= t.len; i++) t.ex[i] = ref_get(lkey(t.baddr[i]));
  endfunction
  function automatic void snap_ex2(txn t);
    t.ex2 = new[t.len + 1]; t.alt = 1;
    for (int i = 0; i <= t.len; i++) t.ex2[i] = ref_get(lkey(t.baddr[i]));
  endfunction
  function automatic void apply_wr(txn t);   // program-order update of the reference
    for (int i = 0; i <= t.len; i++) begin
      logic [511:0] w = ref_get(lkey(t.baddr[i]));
      for (int j = 0; j < 64; j++) if (t.ws[i][j]) w[j*8 +: 8] = t.wd[i][j*8 +: 8];
      refw[lkey(t.baddr[i])] = w;
    end
  endfunction
  // submit: reads snapshot the reference now (program order), writes update it now
  logic [31:0] dbg_line = 32'hFFFF_FFFF;       // +dbg=<hex line address>: log the transactions of that line
  initial void'($value$plusargs("dbg=%h", dbg_line));
  function automatic void launch(txn t);
    t.tid = tid_next++; t.t_sub = cyc;
    if (dbg_line != 32'hFFFF_FFFF && line_of(t.addr) == dbg_line) $display("[%0t] DBG launch %s txn %0d addr %h len %0d size %0d", $time, t.is_wr ? "WR" : "RD", t.tid, t.addr, t.len, t.size);
    if (t.is_wr) begin apply_wr(t); awq_c.push_back(t); wq_c.push_back(t); end
    else begin if (!t.alt) snap_ex(t); arq_c.push_back(t); end
  endfunction
  function automatic txn rd_nb(logic [31:0] addr, int len = 0, int size = 6, int burst = 1, int id = -1, int adly = 0);
    txn t = mk_rd(addr, len, size, burst, id); t.adly = adly; launch(t); return t;
  endfunction
  function automatic txn wr_nb(logic [31:0] addr, int len = 0, int size = 6, int burst = 1, int smode = 0, int id = -1, int adly = 0, int wdly = 0);
    txn t = mk_wr(addr, len, size, burst, smode, id); t.adly = adly; t.wdly = wdly; launch(t); return t;
  endfunction
  // race pair: the read and the write are submitted without ordering; the read may return the old or the new word
  function automatic void race_pair(txn w, txn r, bit rd_first);
    snap_ex(r);
    if (rd_first) begin r.tid = tid_next++; r.t_sub = cyc; arq_c.push_back(r); end
    launch(w);
    snap_ex2(r);
    if (!rd_first) begin r.tid = tid_next++; r.t_sub = cyc; arq_c.push_back(r); end
  endfunction

  task automatic wait_done(txn t);
    wait (t.done);
  endtask
  task automatic wait_all(ref txn q[$]);
    foreach (q[i]) wait_done(q[i]);
  endtask

  // ---------------------------------------------------------------- client driver processes
  int vgap_pct = 0;                    // percent idle cycles before a new AR / AW / W beat
  process p_ar, p_aw, p_w;

  task automatic ar_driver();
    p_ar = process::self();
    forever begin
      txn t;
      while (arq_c.size() == 0) @(posedge clk);
      t = arq_c.pop_front();
      repeat (t.adly) @(posedge clk);
      while ($urandom_range(99) < vgap_pct) @(posedge clk);
      s_axi.ar_id <= t.id; s_axi.ar_addr <= t.addr; s_axi.ar_len <= 8'(t.len); s_axi.ar_size <= 3'(t.size); s_axi.ar_burst <= 2'(t.burst);
      s_axi.ar_valid <= 1;
      do @(posedge clk); while (!s_axi.ar_ready);
      s_axi.ar_valid <= 0; t.t_acc = cyc;
      exp_push_r(t);
    end
  endtask
  task automatic aw_driver();
    p_aw = process::self();
    forever begin
      txn t;
      while (awq_c.size() == 0) @(posedge clk);
      t = awq_c.pop_front();
      repeat (t.adly) @(posedge clk);
      while ($urandom_range(99) < vgap_pct) @(posedge clk);
      s_axi.aw_id <= t.id; s_axi.aw_addr <= t.addr; s_axi.aw_len <= 8'(t.len); s_axi.aw_size <= 3'(t.size); s_axi.aw_burst <= 2'(t.burst);
      s_axi.aw_valid <= 1;
      do @(posedge clk); while (!s_axi.aw_ready);
      s_axi.aw_valid <= 0; t.t_acc = cyc;
      t.aw_hs = 1; exp_push_b(t);
    end
  endtask
  task automatic w_driver();
    p_w = process::self();
    forever begin
      txn t;
      while (wq_c.size() == 0) @(posedge clk);
      t = wq_c.pop_front();
      repeat (t.wdly) @(posedge clk);
      for (int i = 0; i <= t.len; i++) begin
        while ($urandom_range(99) < ((t.wgap > vgap_pct) ? t.wgap : vgap_pct)) @(posedge clk);
        s_axi.w_data <= t.wd[i]; s_axi.w_strb <= t.ws[i]; s_axi.w_last <= (i == t.len);
        s_axi.w_valid <= 1;
        do @(posedge clk); while (!s_axi.w_ready);
        s_axi.w_valid <= 0; s_axi.w_last <= 0;
      end
      t.w_hs_done = 1;
    end
  endtask

  task automatic client_idle_signals();
    s_axi.ar_valid <= 0; s_axi.aw_valid <= 0; s_axi.w_valid <= 0;
  endtask
  task automatic stop_clients();
    if (p_ar != null) begin p_ar.kill(); p_ar = null; end
    if (p_aw != null) begin p_aw.kill(); p_aw = null; end
    if (p_w  != null) begin p_w.kill();  p_w  = null; end
    client_idle_signals();
    arq_c.delete(); awq_c.delete(); wq_c.delete(); exp_clear(); r_last_t = null;
  endtask
  task automatic start_clients();
    fork ar_driver(); aw_driver(); w_driver(); join_none
  endtask

  // client tie-offs and defaults
  initial begin
    s_axi.ar_valid = 0; s_axi.aw_valid = 0; s_axi.w_valid = 0; s_axi.r_ready = 0; s_axi.b_ready = 0;
    s_axi.ar_id = 0; s_axi.ar_addr = 0; s_axi.ar_len = 0; s_axi.ar_size = 0; s_axi.ar_burst = 0;
    s_axi.aw_id = 0; s_axi.aw_addr = 0; s_axi.aw_len = 0; s_axi.aw_size = 0; s_axi.aw_burst = 0;
    s_axi.w_data = 0; s_axi.w_strb = 0; s_axi.w_last = 0;
    s_axi.aw_lock = 0; s_axi.aw_cache = 0; s_axi.aw_prot = 0; s_axi.aw_qos = 0; s_axi.aw_region = 0; s_axi.aw_atop = 0; s_axi.aw_user = 0; s_axi.w_user = 0;
    s_axi.ar_lock = 0; s_axi.ar_cache = 0; s_axi.ar_prot = 0; s_axi.ar_qos = 0; s_axi.ar_region = 0; s_axi.ar_user = 0;
  end

  // ---------------------------------------------------------------- client R / B ready generators and response checkers
  // modes: 0 always ready, 1 random (pct), 2 stall windows (low 16..40 cycles, high 2..30), 3 never ready
  int r_mode = 0, r_pct = 50, b_mode = 0, b_pct = 50;
  int r_cnt = 0, b_cnt = 0; bit r_lvl = 1, b_lvl = 1;
  function automatic bit rdy_next(input int mode, input int pct, ref int cnt, ref bit lvl);
    case (mode)
      0: return 1;
      1: return ($urandom_range(99) < pct);
      2: begin
        if (cnt > 0) cnt--;
        else begin lvl = ~lvl; cnt = lvl ? $urandom_range(30, 2) : $urandom_range(40, 16); end
        return lvl;
      end
      default: return 0;
    endcase
  endfunction

  longint unsigned n_r_beats = 0, n_b_resp = 0;
  int ar_stall_cyc = 0, aw_stall_cyc = 0;         // cycles with arvalid / awvalid high and the DUT not ready (input back-pressure seen)
  longint unsigned lastr_cyc = 0, lastb_cyc = 0;

  task automatic chk_r();
    txn t;
    int rid = int'(s_axi.r_id);
    n_r_beats++; lastr_cyc = cyc;
    if ($isunknown(s_axi.r_id) || rid >= (1 << IDW)) begin tb_err($sformatf("R id %0h is X or out of range", s_axi.r_id)); return; end
    if (rq_id[rid].size() == 0) begin tb_err($sformatf("R beat of id %0h without an outstanding AR of that id", s_axi.r_id)); return; end
    t = rq_id[rid][0];                              // the oldest outstanding AR of this id
    // I4: another burst may start / resume only at a line boundary of the one that was interrupted (full-size INCR bursts: one child = one line)
    if (r_last_t != null && r_last_t != t && !r_last_t.done && r_last_t.burst == 1 && r_last_t.size == 6) begin
      if (line_of(r_last_t.baddr[r_last_t.beats - 1]) == line_of(r_last_t.baddr[r_last_t.beats]))
        tb_err($sformatf("R interleave inside a line: id %0h burst (txn %0d addr %h) interrupted after beat %0d by id %0h", r_last_t.id, r_last_t.tid, r_last_t.addr, r_last_t.beats, s_axi.r_id));
      else n_r_interleave++;
    end
    if (s_axi.r_resp !== 2'b00) tb_err($sformatf("R resp %0d (txn %0d addr %h)", s_axi.r_resp, t.tid, t.addr));
    if (s_axi.r_last !== (t.beats == t.len)) tb_err($sformatf("RLAST=%b at beat %0d of %0d (txn %0d addr %h)", s_axi.r_last, t.beats, t.len + 1, t.tid, t.addr));
    if (t.beats <= t.len) begin
      logic [511:0] msk = lane_bits(t.exm[t.beats]);
      logic [511:0] d = (s_axi.r_data ^ t.ex[t.beats]) & msk;
      if (d !== '0) begin
        bit ok2 = 0;
        if (t.alt) ok2 = (((s_axi.r_data ^ t.ex2[t.beats]) & msk) === '0);
        if (!ok2) begin
          int fb = 0; for (int j = 0; j < 64; j++) if (d[j*8 +: 8] !== 8'h0) begin fb = j; break; end
          tb_err($sformatf("R data mismatch txn %0d id %0h addr %h beat %0d (beat addr %h) first bad byte %0d: got %02h exp %02h%s",
                           t.tid, t.id, t.addr, t.beats, t.baddr[t.beats], fb, s_axi.r_data[fb*8 +: 8], t.ex[t.beats][fb*8 +: 8], t.alt ? " (alt also differs)" : ""));
        end
      end
    end
    t.beats++;
    r_last_t = t;
    if (s_axi.r_last || t.beats > t.len) begin
      if (t.beats != t.len + 1) tb_err($sformatf("read txn %0d addr %h ended after %0d beats, expected %0d", t.tid, t.addr, t.beats, t.len + 1));
      void'(rq_id[rid].pop_front()); exp_retire(rexp, t, n_r_ooo); t.done = 1; t.t_done = cyc;
    end
  endtask
  task automatic chk_b();
    txn t;
    int bid = int'(s_axi.b_id);
    n_b_resp++; lastb_cyc = cyc;
    if ($isunknown(s_axi.b_id) || bid >= (1 << IDW)) begin tb_err($sformatf("B id %0h is X or out of range", s_axi.b_id)); return; end
    if (bq_id[bid].size() == 0) begin tb_err($sformatf("B response of id %0h without an outstanding AW of that id", s_axi.b_id)); return; end
    t = bq_id[bid].pop_front();                     // the oldest outstanding AW of this id
    exp_retire(bexp, t, n_b_ooo);
    if (s_axi.b_resp !== 2'b00) tb_err($sformatf("B resp %0d (txn %0d addr %h)", s_axi.b_resp, t.tid, t.addr));
    if (!t.w_hs_done) tb_err($sformatf("B before the last W beat was accepted (txn %0d addr %h)", t.tid, t.addr));
    t.done = 1; t.t_done = cyc;
  endtask

  always @(posedge clk) begin
    if (!rstn) begin
      s_axi.r_ready <= 0; s_axi.b_ready <= 0;
    end else begin
      if (s_axi.r_valid && s_axi.r_ready) chk_r();
      if (s_axi.b_valid && s_axi.b_ready) chk_b();
      s_axi.r_ready <= rdy_next(r_mode, r_pct, r_cnt, r_lvl);
      s_axi.b_ready <= rdy_next(b_mode, b_pct, b_cnt, b_lvl);
      if (s_axi.ar_valid && !s_axi.ar_ready) ar_stall_cyc++;
      if (s_axi.aw_valid && !s_axi.aw_ready) aw_stall_cyc++;
    end
  end

  // ---------------------------------------------------------------- invalidation driver and done monitor
  longint unsigned n_inv = 0, inv_done_cyc = 0;
  bit inv_done_q = 0;
  always @(posedge clk) begin
    if (!rstn) inv_done_q <= 0;
    else begin
      inv_done_q <= invalid_done;
      if (invalid_done && inv_done_q) tb_err("invalid_done high for more than one cycle");
      if (invalid_done && !invalid_valid) tb_err("invalid_done without invalid_valid");
      if (invalid_done) inv_done_cyc = cyc;
    end
  end
  // invalid_valid is held until invalid_done is seen, dropped at that edge; the done pulse is one cycle. The reference drops the range.
  task automatic invalidate(logic [31:0] st, logic [31:0] en, output int cycles);
    longint unsigned c0 = cyc;
    invalid_address_start <= st; invalid_address_end <= en; invalid_valid <= 1;
    do @(posedge clk); while (!invalid_done);
    invalid_valid <= 0; n_inv++;
    cycles = int'(cyc - c0);
    if (dbg_line != 32'hFFFF_FFFF && (dbg_line >> OB) >= (st >> OB) && (dbg_line >> OB) <= (en >> OB)) $display("[%0t] DBG invalidate range %h..%h covers the line", $time, st, en);
    ref_drop_range(st, en);
  endtask

  // ---------------------------------------------------------------- activity, quiesce, HBM counters
  function automatic bit activity();
    return (arq_c.size() != 0) || (awq_c.size() != 0) || (wq_c.size() != 0) || (rexp.size() != 0) || (bexp.size() != 0) || !hbm.idle()
        || s_axi.ar_valid || s_axi.aw_valid || s_axi.w_valid || s_axi.r_valid || s_axi.b_valid
        || m_axi_mem.ar_valid || m_axi_mem.aw_valid || m_axi_mem.w_valid || m_axi_mem.r_valid || m_axi_mem.b_valid;
  endfunction
  task automatic quiesce(int idle_need = 48);
    int c = 0;
    while (c < idle_need) begin
      @(posedge clk);
      if (activity()) c = 0; else c++;
    end
  endtask

  longint unsigned snap_ar = 0, snap_aw = 0; int snap_arlog = 0, snap_awlog = 0, snap_blog = 0;
  task automatic hb_snap();
    snap_ar = hbm.n_ar; snap_aw = hbm.n_aw;
    snap_arlog = hbm.ar_log.size(); snap_awlog = hbm.aw_log.size(); snap_blog = hbm.b_log.size();
  endtask
  task automatic hb_expect(string what, int dar, int daw);
    int gar = int'(hbm.n_ar - snap_ar), gaw = int'(hbm.n_aw - snap_aw);
    if (gar != dar || gaw != daw) tb_err($sformatf("%s: HBM AR +%0d (exp %0d), AW +%0d (exp %0d)", what, gar, dar, gaw, daw));
    else $display("[%0t] CHECK ok: %s (HBM AR +%0d, AW +%0d)", $time, what, dar, daw);
  endtask
  // the HBM content of the words of a line equals the reference (write-back carried the data)
  task automatic chk_hbm_line(string what, logic [31:0] a);
    logic [31:0] la = line_of(a);
    for (int b = 0; b < BPL; b++) begin
      longint unsigned k = lkey(la) + b;
      if (hbm.get_word(k) !== ref_get(k)) begin
        logic [511:0] x = hbm.get_word(k) ^ ref_get(k); int fb = 0;
        for (int j = 0; j < 64; j++) if (x[j*8 +: 8] !== 8'h0) begin fb = j; break; end
        tb_err($sformatf("%s: HBM word %h (beat %0d) differs from the reference, first bad byte %0d: HBM %02h ref %02h", what, la, b, fb, hbm.get_word(k)[fb*8 +: 8], ref_get(k)[fb*8 +: 8]));
        return;
      end
    end
  endtask

  // blocking single transactions
  task automatic rdw(logic [31:0] a, int len = 0, int size = 6, int burst = 1);
    txn t = rd_nb(a, len, size, burst); wait_done(t);
  endtask
  task automatic wrw(logic [31:0] a, int smode = 0, int len = 0, int size = 6, int burst = 1);
    txn t = wr_nb(a, len, size, burst, smode); wait_done(t);
  endtask
  function automatic txn wr_line_nb(logic [31:0] la, int smode = 0, int id = -1);   // full-line write: line aligned, len BPL-1, size 6, INCR
    return wr_nb(line_of(la), BPL - 1, 6, 1, smode, id);
  endfunction
  function automatic txn rd_line_nb(logic [31:0] la, int id = -1);
    return rd_nb(line_of(la), BPL - 1, 6, 1, id);
  endfunction

  // ---------------------------------------------------------------- reset, defaults
  task automatic hbm_defaults();
    hbm.rd_lat_min = 20; hbm.rd_lat_max = 20; hbm.b_dly_min = 2; hbm.b_dly_max = 2;
    hbm.ar_rdy_pct = 100; hbm.aw_rdy_pct = 100; hbm.w_rdy_pct = 100; hbm.r_pct = 100; hbm.b_pct = 100;
    hbm.max_ar_out = 1024; hbm.max_aw_out = 1024; hbm.w_needs_aw = 0; hbm.inj_err_pct = 0;
    r_mode = 0; b_mode = 0; vgap_pct = 0;
  endtask
  // reset of n cycles with traffic possibly in flight: the drivers and expectations are dropped one edge after rstn falls (a response of
  // the cycle in which the reset is asserted is not checked), then everything restarts; the reference falls back to the HBM content
  task automatic do_reset_raw(int n = 8);
    @(posedge clk); rstn <= 0;
    @(posedge clk); stop_clients();
    repeat (n - 1) @(posedge clk);
    rstn <= 1;
    refw.delete();             // the cache is empty after a reset: the view is the HBM content
    start_clients();
  endtask
  task automatic do_reset(int n = 8);
    do_reset_raw(n);
  endtask
  task automatic wait_ready();
    repeat (NSET + 48) @(posedge clk);
  endtask

  // ---------------------------------------------------------------- protocol checks (SVA / procedural)
  // R and B (DUT outputs): valid held until ready, payload stable; AR/AW/W of m_axi_mem: same
  property p_stable(valid, ready, payload);
    @(posedge clk) disable iff (!rstn) (valid && !ready) |=> (valid && $stable(payload));
  endproperty
  a_r_stable:  assert property (p_stable(s_axi.r_valid, s_axi.r_ready, {s_axi.r_id, s_axi.r_data, s_axi.r_resp, s_axi.r_last}))
                 else tb_err("s_axi R: valid dropped or payload changed while !rready");
  a_b_stable:  assert property (p_stable(s_axi.b_valid, s_axi.b_ready, {s_axi.b_id, s_axi.b_resp}))
                 else tb_err("s_axi B: valid dropped or payload changed while !bready");
  a_mar_stable: assert property (p_stable(m_axi_mem.ar_valid, m_axi_mem.ar_ready, {m_axi_mem.ar_id, m_axi_mem.ar_addr, m_axi_mem.ar_len, m_axi_mem.ar_size, m_axi_mem.ar_burst}))
                 else tb_err("m_axi_mem AR: valid dropped or payload changed while !arready");
  a_maw_stable: assert property (p_stable(m_axi_mem.aw_valid, m_axi_mem.aw_ready, {m_axi_mem.aw_id, m_axi_mem.aw_addr, m_axi_mem.aw_len, m_axi_mem.aw_size, m_axi_mem.aw_burst}))
                 else tb_err("m_axi_mem AW: valid dropped or payload changed while !awready");
  a_mw_stable:  assert property (p_stable(m_axi_mem.w_valid, m_axi_mem.w_ready, {m_axi_mem.w_data, m_axi_mem.w_strb, m_axi_mem.w_last}))
                 else tb_err("m_axi_mem W: valid dropped or payload changed while !wready");
  a_x_ctrl: assert property (@(posedge clk) disable iff (!rstn)
                 !$isunknown({s_axi.ar_ready, s_axi.aw_ready, s_axi.w_ready, s_axi.r_valid, s_axi.b_valid, m_axi_mem.ar_valid, m_axi_mem.aw_valid, m_axi_mem.w_valid, invalid_done}))
                 else tb_err("X/Z on a handshake or invalid_done output");
  // R / B outputs never carry data without a matching request: checked in chk_r / chk_b

  // child bus of the line splitter (= the cache_subsystem s_axi ports): every child inside one line, len > 0 only for full-size INCR,
  // W beats per burst == awlen + 1
  int ch_awlen_q[$], ch_wlen_q[$]; int ch_wcnt = 0;
  always @(posedge clk) if (rstn) begin
    if (`CSI.s_axi_arvalid && `CSI.s_axi_arready) begin
      if (int'(`CSI.s_axi_arlen) > BPL - 1) tb_err($sformatf("child AR len %0d > BPL-1 (addr %h)", `CSI.s_axi_arlen, `CSI.s_axi_araddr));
      if (`CSI.s_axi_arlen != 0 && (`CSI.s_axi_arsize != 3'd6 || `CSI.s_axi_arburst != 2'b01)) tb_err($sformatf("child AR len>0 but not full-size INCR (addr %h)", `CSI.s_axi_araddr));
      if (`CSI.s_axi_arsize == 3'd6 && ((longint'(`CSI.s_axi_araddr) >> OB) != ((longint'(`CSI.s_axi_araddr) + 64 * longint'(`CSI.s_axi_arlen)) >> OB)))
        tb_err($sformatf("child AR crosses a line: addr %h len %0d", `CSI.s_axi_araddr, `CSI.s_axi_arlen));
    end
    if (`CSI.s_axi_awvalid && `CSI.s_axi_awready) begin
      if (int'(`CSI.s_axi_awlen) > BPL - 1) tb_err($sformatf("child AW len %0d > BPL-1 (addr %h)", `CSI.s_axi_awlen, `CSI.s_axi_awaddr));
      if (`CSI.s_axi_awlen != 0 && (`CSI.s_axi_awsize != 3'd6 || `CSI.s_axi_awburst != 2'b01)) tb_err($sformatf("child AW len>0 but not full-size INCR (addr %h)", `CSI.s_axi_awaddr));
      if (`CSI.s_axi_awsize == 3'd6 && ((longint'(`CSI.s_axi_awaddr) >> OB) != ((longint'(`CSI.s_axi_awaddr) + 64 * longint'(`CSI.s_axi_awlen)) >> OB)))
        tb_err($sformatf("child AW crosses a line: addr %h len %0d", `CSI.s_axi_awaddr, `CSI.s_axi_awlen));
      ch_awlen_q.push_back(int'(`CSI.s_axi_awlen));
    end
    if (`CSI.s_axi_wvalid && `CSI.s_axi_wready) begin
      ch_wcnt++;
      if (`CSI.s_axi_wlast) begin ch_wlen_q.push_back(ch_wcnt); ch_wcnt = 0; end
    end
    while (ch_awlen_q.size() > 0 && ch_wlen_q.size() > 0) begin
      if (ch_wlen_q[0] != ch_awlen_q[0] + 1) tb_err($sformatf("child W burst has %0d beats, AW len+1 = %0d", ch_wlen_q[0], ch_awlen_q[0] + 1));
      void'(ch_awlen_q.pop_front()); void'(ch_wlen_q.pop_front());
    end
  end
  always @(negedge rstn) begin ch_awlen_q.delete(); ch_wlen_q.delete(); ch_wcnt = 0; end

`ifndef NO_PROBES
  // way of every looked-up line (key {tag, hashed set}), recorded at S2 (s2_way is the hit way or the allocated way); accept log (S0)
  // (the processes exist in the pre-ways build too, empty: the random streams of the two builds must be identical for AS11)
  int lkway [longint];
  longint unsigned acc_cyc_q [$]; int acc_set_q [$]; bit acc_rec = 0;
  longint unsigned n_vict_inv = 0, n_lookups = 0;
  bit dbg_s2 = 0;
  initial if ($test$plusargs("dbgs2")) dbg_s2 = 1;
  function automatic longint lk(int tag, int st); return longint'(tag) * 65536 + longint'(st); endfunction
  always @(posedge clk) if (rstn) begin
`ifndef OLD_RTL
    if (`CFI.s2_v_q) begin
      lkway[lk(int'(`CFI.s2_q.tag), int'(`CFI.s2_q.idx))] = int'(`CFI.s2_way);
      n_lookups++; if (`CFI.s2_vict_inv) n_vict_inv++;
      if (dbg_s2) $display("[%0t] S2 set %0d tag %0h %s way %0d hit %b vdirty %b fill %b inv %b", $time, `CFI.s2_q.idx, `CFI.s2_q.tag, `CFI.s2_q.is_wr ? "WR" : "RD", `CFI.s2_way, `CFI.s2_hit, `CFI.s2_vdirty, `CFI.s2_fill, `CFI.s2_vict_inv);
    end
    if (acc_rec && `CFI.accept) begin acc_cyc_q.push_back(cyc); acc_set_q.push_back(int'(`CFI.s0_req.idx)); end
`endif
  end
`endif

`ifndef NO_PROBES
  // internal probes (uarch_cache_v2.md s10): credits in bounds, flush only when drained, maxima for the exhaustion tests
  int max_rob = 0, max_fills = 0, max_wbo = 0;
  always @(posedge clk) if (rstn) begin
    if (int'(`PRB_ROB) > ROB_MAX) tb_err($sformatf("rob_cnt %0d > %0d (%s)", `PRB_ROB, ROB_MAX, OOO_EN ? "N_MQ" : "N_ROB"));
    if (int'(`PRB_FILLS) > N_MSHR) tb_err($sformatf("fills_out %0d > N_MSHR %0d", `PRB_FILLS, N_MSHR));
    if (int'(`PRB_WBO) > N_MSHR) tb_err($sformatf("wb_out %0d > N_MSHR %0d", `PRB_WBO, N_MSHR));
    if (int'(`PRB_ROB) > max_rob) max_rob = int'(`PRB_ROB);
    if (int'(`PRB_FILLS) > max_fills) max_fills = int'(`PRB_FILLS);
    if (int'(`PRB_WBO) > max_wbo) max_wbo = int'(`PRB_WBO);
    if (`CFI.tag_ram_state == 2'd2 && (`PRB_ROB != 0 || `PRB_FILLS != 0 || `PRB_WBO != 0))
      tb_err($sformatf("FLUSHING while not drained (rob %0d fills %0d wb %0d)", `PRB_ROB, `PRB_FILLS, `PRB_WBO));
  end
  task automatic clr_probe_max(); max_rob = 0; max_fills = 0; max_wbo = 0; endtask
`else
  int max_rob = 0, max_fills = 0, max_wbo = 0;
  task automatic clr_probe_max(); endtask
`endif

  // ---------------------------------------------------------------- cycle trace of the client and m_axi_mem channels (AS11 golden compare)
  // +trace=<file>: one line "cycle hash" whenever the hash of all signals of s_axi and m_axi_mem (valid, ready, payload, X flag) changes.
  integer trace_fd = 0;
  longint unsigned trace_prev = 0;
  logic [4095:0] trace_v;
  longint unsigned trace_h;
  initial begin
    string tf;
    if ($value$plusargs("trace=%s", tf)) trace_fd = $fopen(tf, "w");
  end
  always @(posedge clk) if (trace_fd != 0) begin
    trace_v = 4096'({s_axi.ar_valid, s_axi.ar_ready, s_axi.ar_id, s_axi.ar_addr, s_axi.ar_len, s_axi.ar_size, s_axi.ar_burst,
                     s_axi.aw_valid, s_axi.aw_ready, s_axi.aw_id, s_axi.aw_addr, s_axi.aw_len, s_axi.aw_size, s_axi.aw_burst,
                     s_axi.w_valid, s_axi.w_ready, s_axi.w_data, s_axi.w_strb, s_axi.w_last,
                     s_axi.r_valid, s_axi.r_ready, s_axi.r_id, s_axi.r_data, s_axi.r_resp, s_axi.r_last,
                     s_axi.b_valid, s_axi.b_ready, s_axi.b_id, s_axi.b_resp,
                     m_axi_mem.ar_valid, m_axi_mem.ar_ready, m_axi_mem.ar_id, m_axi_mem.ar_addr, m_axi_mem.ar_len, m_axi_mem.ar_size, m_axi_mem.ar_burst,
                     m_axi_mem.aw_valid, m_axi_mem.aw_ready, m_axi_mem.aw_id, m_axi_mem.aw_addr, m_axi_mem.aw_len, m_axi_mem.aw_size, m_axi_mem.aw_burst,
                     m_axi_mem.w_valid, m_axi_mem.w_ready, m_axi_mem.w_data, m_axi_mem.w_strb, m_axi_mem.w_last,
                     m_axi_mem.r_valid, m_axi_mem.r_ready, m_axi_mem.r_id, m_axi_mem.r_data, m_axi_mem.r_resp, m_axi_mem.r_last,
                     m_axi_mem.b_valid, m_axi_mem.b_ready, m_axi_mem.b_id, m_axi_mem.b_resp});
    trace_h = 64'hcbf29ce484222325;
    for (int i = 0; i < 4096; i += 64) trace_h = (trace_h ^ trace_v[i +: 64]) * 64'h100000001b3;
    if ($isunknown(trace_v)) trace_h = trace_h ^ 64'h1;
    if (trace_h != trace_prev) begin $fdisplay(trace_fd, "%0d %016h", cyc, trace_h); trace_prev = trace_h; end
  end

  `include "tb_cache_subsystem_cov.svh"
  `include "tb_cache_subsystem_tests.svh"
  `include "tb_cache_subsystem_as.svh"
  `include "tb_cache_subsystem_ooo.svh"
  `include "tb_cache_order_bind.svh"
  `include "tb_cache_subsystem_main.svh"
endmodule
