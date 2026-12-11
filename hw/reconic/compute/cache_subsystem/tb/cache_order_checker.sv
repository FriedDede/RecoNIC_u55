`timescale 1ns/1ps
//==============================================================================================
// cache_order_checker: independent ORDER checker of the lane cache v3 scheduler (doc/uarch_cache_v3.md section 17, review R-F8).
//   Testbench-only (simulation) module, bind-able into cache_sched_ooo / cache_subsystem. It does not look at the scheduler's queues:
//   it sees only (a) the S3 lookup events and (b) the grant events (the iss handshake, direct and queued grants alike) and (c) the
//   m_axi_mem AR / AW / B handshakes, and rebuilds the order rules from them.
//
// Checks (each error prints "ORDERCHK <rule> ..." with the time, gseq and the entry):
//   O-GSEQ   gseq of consecutive S3 events increments by one (v3 7.10); every grant names a live S3 event, exactly once;
//            the grant payload (id, dir, fill, vd, set, way) equals the S3 record of that gseq
//   O-ID     per-{id,dir} grant order: a grant is the oldest ungranted S3 entry of its {id,dir}            (F2)
//   O-SLOT   per-slot ({way,set}) grant order: no older ungranted entry of the same slot when either entry writes or is
//            not a clean hit (miss, pending hit, full-line write miss)                                          (F5, F6)
//   O-FILL   fill grant order == HBM AR order: the k-th fill grant is for the line of the k-th AR on m_axi_mem; a fill is never
//            granted before its AR was issued                                                                     (C2, N-H8)
//   O-VD     dirty-victim grants in S3 order per set (O-VD-SET) and globally with wbseq incrementing by 1 (O-VD-SEQ)  (7.11, H10)
//   O-DIRECT a direct grant (gnt_src == 3) belongs to a clean hit (no fill, no vd, no pending hit) and is never an older-id jump
//   O-HBM    (cache_hbm_order_mon) an AR to a line that has an AW issued and no B yet                             (F7, H8)
//   at the end of a test, assert_drained() reports S3 entries never granted and ARs never claimed by a fill grant.
// Statistics (counters, for coverage): n_s3, n_gnt, n_direct, n_gnt_ooo (a grant that was not the globally oldest ungranted entry),
//   n_gnt_ooo_id (a grant that overtook an older entry of another id: F1 happening), max_live.
//
// ---- port list: what the RTL author has to expose (signal names of uarch_cache_v3.md section 7 / 11; one line each) ------------
//   aclk, aresetn            lane clock / reset (the checker clears itself while aresetn = 0)
//   -- S3 lookup event, one request per cycle, taken in the S3 cycle (cache_route S3 bundle, 7.0) --
//   s3_valid                 S3 stage holds a request (every request that leaves S3: pushed to MQ/RH/WH or direct)
//   s3_gseq   [GSEQ_W]       gseq assigned at this S3 (7.10)
//   s3_id     [ID_W]         AXI id of the request
//   s3_is_wr                 1 = write (AW), 0 = read (AR)
//   s3_set    [SET_W]        physical set (after the index hash)
//   s3_way    [WAY_W]        hit way, or the victim way of a miss (= s3.way of cache_route)
//   s3_line   [ADDR_W]       line-aligned byte address of the request (= the AR address of its fill)
//   s3_hit                   clean hit: tag match on a non-pending way (s2_hit)
//   s3_phit                  tag match on a pending way (s2_phit)
//   s3_fill                  needs a fill (read miss or partial write miss)
//   s3_fullw                 full-line write miss (no fill)
//   s3_vd                    dirty victim: a write-back is queued
//   s3_wbseq  [SEQ_W]        write-back sequence number of a vd entry (set_ram wbseq, seq_next at S3); don't care if !s3_vd
//   s3_route  [1:0]          the design's encoding (probe s3_route): 0 none, 1 RH, 2 WH, 3 MQ
//   s3_direct                the S3 entry goes direct (not pushed): s3_route is then don't care
//   -- grant event, one per cycle: the entry that moves into cur_q = iss_valid && iss_take (cache_arb iss interface, 7.6) --
//   gnt_valid                iss_valid && iss_take
//   gnt_gseq  [GSEQ_W]       gseq of the entry (cur_gseq / nxt gseq of 11)
//   gnt_id, gnt_is_wr, gnt_fill, gnt_vd, gnt_set, gnt_way        payload of iss_data (grant event of 7.0); cross-checked against S3
//   gnt_src   [1:0]          queue the entry was popped from, same encoding as s3_route (1 RH, 2 WH, 3 MQ); statistics only
//   gnt_direct               the granted entry is the S3 direct one
//   -- m_axi_mem handshakes (the wrapper's HBM port) --
//   m_ar_valid, m_ar_ready, m_ar_addr[ADDR_W]                    fills
//   m_aw_valid, m_aw_ready, m_aw_addr[ADDR_W]                    write-backs
//   m_b_valid,  m_b_ready                                        write-back acknowledges (in AW order: AW id 1 is in order)
//
// bind example (RTL author; names are the planned ones, see tb_cache_order_bind.svh):  bind cache_subsystem cache_order_checker #(...) chk (.*);
//==============================================================================================
module cache_order_checker #(
  parameter int L       = 64,     // line bytes
  parameter int ID_W    = 4,
  parameter int SET_W   = 9,      // index bits of the physical set
  parameter int WAY_W   = 2,
  parameter int GSEQ_W  = 16,
  parameter int SEQ_W   = 8,
  parameter int ADDR_W  = 32,
  parameter bit VERBOSE = 0
) (
  input logic                aclk,
  input logic                aresetn,
  // S3 event
  input logic                s3_valid,
  input logic [GSEQ_W-1:0]   s3_gseq,
  input logic [ID_W-1:0]     s3_id,
  input logic                s3_is_wr,
  input logic [SET_W-1:0]    s3_set,
  input logic [WAY_W-1:0]    s3_way,
  input logic [ADDR_W-1:0]   s3_line,
  input logic                s3_hit,
  input logic                s3_phit,
  input logic                s3_fill,
  input logic                s3_fullw,
  input logic                s3_vd,
  input logic [SEQ_W-1:0]    s3_wbseq,
  input logic [1:0]          s3_route,
  input logic                s3_direct,
  // grant event
  input logic                gnt_valid,
  input logic [GSEQ_W-1:0]   gnt_gseq,
  input logic [ID_W-1:0]     gnt_id,
  input logic                gnt_is_wr,
  input logic                gnt_fill,
  input logic                gnt_vd,
  input logic [SET_W-1:0]    gnt_set,
  input logic [WAY_W-1:0]    gnt_way,
  input logic [1:0]          gnt_src,
  input logic                gnt_direct,
  // m_axi_mem
  input logic                m_ar_valid,
  input logic                m_ar_ready,
  input logic [ADDR_W-1:0]   m_ar_addr,
  input logic                m_aw_valid,
  input logic                m_aw_ready,
  input logic [ADDR_W-1:0]   m_aw_addr,
  input logic                m_b_valid,
  input logic                m_b_ready
);

  typedef struct {
    bit                live;        // S3 seen, not granted yet
    longint unsigned   ord;         // arrival order of S3 events (checker's own counter)
    logic [GSEQ_W-1:0] gseq;
    logic [ID_W-1:0]   id;
    bit                is_wr, hit, phit, fill, fullw, vd;
    logic [SET_W-1:0]  set;
    logic [WAY_W-1:0]  way;
    logic [ADDR_W-1:0] line;
    logic [SEQ_W-1:0]  wbseq;
    logic [1:0]        route;
    bit                direct;
    longint unsigned   t_s3;
  } rec_t;

  rec_t               rec [bit [GSEQ_W-1:0]];       // live S3 entries by gseq (deleted at the grant)
  int unsigned        err_count = 0;
  longint unsigned    n_s3 = 0, n_gnt = 0, n_direct = 0, n_gnt_ooo = 0, n_gnt_ooo_id = 0;
  int                 live_cnt = 0, max_live = 0;
  longint unsigned    ord_next = 0;
  bit                 gseq_known = 0;
  logic [GSEQ_W-1:0]  gseq_prev;
  bit                 vd_known = 0;
  logic [SEQ_W-1:0]   vd_seq_prev;
  logic [ADDR_W-1:0]  ar_q [$];            // AR lines issued on m_axi_mem, not yet claimed by a fill grant (AR order)
  longint unsigned    n_ar = 0, n_fill_gnt = 0;

  function automatic string rname(rec_t r);
    return $sformatf("gseq %0d id %0h %s set %0d way %0d line %h%s%s%s%s", r.gseq, r.id, r.is_wr ? "WR" : "RD", r.set, r.way, r.line,
                     r.fill ? " fill" : "", r.vd ? " vd" : "", r.phit ? " phit" : "", r.hit ? " hit" : "");
  endfunction
  task automatic err(string rule, string msg);
    err_count++;
`ifdef CACHE_ORDER_CHK_TB_PKG
    tb_cache_pkg::tb_err($sformatf("ORDERCHK %s: %s", rule, msg));
`else
    $error("ORDERCHK %s: %s", rule, msg);
`endif
  endtask

  // the other entry x and the granted entry g touch the same slot and must keep S3 order
  function automatic bit slot_conflict(rec_t g, rec_t x);
    return (g.set == x.set) && (g.way == x.way) && (g.is_wr || x.is_wr || !g.hit || !x.hit);
  endfunction

  always @(posedge aclk) begin
    if (!aresetn) begin
      rec.delete();
      live_cnt = 0; gseq_known = 0; vd_known = 0; ar_q.delete();
    end else begin
      // ---------------------------------------------------------------- m_axi_mem AR (fill order reference)
      if (m_ar_valid && m_ar_ready) begin ar_q.push_back(m_ar_addr & ~(ADDR_W'(L) - 1'b1)); n_ar++; end

      // ---------------------------------------------------------------- S3 event
      if (s3_valid) begin
        rec_t r;
        n_s3++;
        if (gseq_known && s3_gseq != GSEQ_W'(gseq_prev + 1'b1))
          err("O-GSEQ", $sformatf("S3 gseq %0d does not follow %0d", s3_gseq, gseq_prev));
        gseq_known = 1; gseq_prev = s3_gseq;
        if (rec.exists(s3_gseq)) err("O-GSEQ", $sformatf("S3 gseq %0d reused while its entry is still live (%s)", s3_gseq, rname(rec[s3_gseq])));
        r.live = 1; r.ord = ord_next++; r.gseq = s3_gseq; r.id = s3_id; r.is_wr = s3_is_wr; r.hit = s3_hit; r.phit = s3_phit;
        r.fill = s3_fill; r.fullw = s3_fullw; r.vd = s3_vd; r.set = s3_set; r.way = s3_way; r.line = s3_line & ~(ADDR_W'(L) - 1'b1);
        r.wbseq = s3_wbseq; r.route = s3_route; r.direct = s3_direct; r.t_s3 = $time;
        if (s3_direct && (s3_fill || s3_vd || s3_phit || (!s3_hit && !s3_fullw)))
          err("O-DIRECT", $sformatf("direct S3 entry is neither a clean hit nor a clean-victim full-line write: %s", rname(r)));
        if (!rec.exists(s3_gseq)) live_cnt++;
        rec[s3_gseq] = r;
        if (live_cnt > max_live) max_live = live_cnt;
        if (VERBOSE) $display("[%0t] ORDERCHK S3 %s route %0d direct %0b", $time, rname(r), s3_route, s3_direct);
      end

      // ---------------------------------------------------------------- grant event (after S3 of the same cycle: a direct grant is in its S3 cycle)
      if (gnt_valid) begin
        rec_t g;
        bit ok;
        ok = 1;
        n_gnt++;
        if (!rec.exists(gnt_gseq)) begin
          err("O-GSEQ", $sformatf("grant of gseq %0d (id %0h %s): no live S3 entry (granted twice, or never looked up)", gnt_gseq, gnt_id, gnt_is_wr ? "WR" : "RD"));
          ok = 0;
        end
        if (ok) begin
          g = rec[gnt_gseq];
          // payload against the S3 record
          if (g.id != gnt_id || g.is_wr != gnt_is_wr || g.fill != gnt_fill || g.vd != gnt_vd || g.set != gnt_set || g.way != gnt_way)
            err("O-GSEQ", $sformatf("grant payload differs from S3: S3 {%s}  grant {id %0h %s fill %0b vd %0b set %0d way %0d}",
                                    rname(g), gnt_id, gnt_is_wr ? "WR" : "RD", gnt_fill, gnt_vd, gnt_set, gnt_way));
          if (gnt_direct) begin n_direct++; if (!g.direct) err("O-DIRECT", $sformatf("direct grant but the S3 entry was pushed to a queue (route %0d): %s", g.route, rname(g))); end
          else if (g.direct) err("O-DIRECT", $sformatf("S3 entry went direct but the grant came from a queue (src %0d): %s", gnt_src, rname(g)));
          // scan the live older entries
          foreach (rec[i]) if (rec[i].gseq != g.gseq && rec[i].ord < g.ord) begin
            rec_t x;
            x = rec[i];
            if (x.id == g.id && x.is_wr == g.is_wr)
              err("O-ID", $sformatf("grant {%s} overtakes the older entry of the same {id,dir} {%s}", rname(g), rname(x)));
            if (slot_conflict(g, x))
              err("O-SLOT", $sformatf("grant {%s} overtakes the older entry of slot {way %0d,set %0d} {%s}", rname(g), g.way, g.set, rname(x)));
            if (g.vd && x.vd && x.set == g.set)
              err("O-VD-SET", $sformatf("dirty-victim grant {%s} overtakes the older dirty victim of the same set {%s}", rname(g), rname(x)));
            if (g.vd && x.vd)
              err("O-VD-SEQ", $sformatf("dirty-victim grant {%s} overtakes the older write-back {%s}", rname(g), rname(x)));
          end
          begin   // statistics: overtaking
            bit any_older, other_id;
            any_older = 0; other_id = 0;
            foreach (rec[i]) if (rec[i].gseq != g.gseq && rec[i].ord < g.ord) begin
              any_older = 1; if (rec[i].id != g.id || rec[i].is_wr != g.is_wr) other_id = 1;
            end
            if (any_older) n_gnt_ooo++;
            if (other_id)  n_gnt_ooo_id++;
          end
          // fills: AR order
          if (g.fill) begin
            n_fill_gnt++;
            if (ar_q.size() == 0) err("O-FILL", $sformatf("fill granted before its AR was issued on m_axi_mem: %s", rname(g)));
            else begin
              logic [ADDR_W-1:0] a;
              a = ar_q.pop_front();
              if (a != g.line) err("O-FILL", $sformatf("fill grant order != HBM AR order: granted {%s}, the next AR is for line %h", rname(g), a));
            end
          end
          // write-back sequence
          if (g.vd) begin
            if (vd_known && g.wbseq != SEQ_W'(vd_seq_prev + 1'b1))
              err("O-VD-SEQ", $sformatf("dirty-victim grant {%s} wbseq %0d does not follow the previous vd grant (wbseq %0d)", rname(g), g.wbseq, vd_seq_prev));
            vd_known = 1; vd_seq_prev = g.wbseq;
          end
          rec.delete(gnt_gseq); live_cnt--;
        end
      end
    end
  end

  // end of a test: nothing may be left over
  task automatic assert_drained(string tag = "");
    int n = 0;
    foreach (rec[i]) begin
      if (n < 4) err("O-DRAIN", $sformatf("%s S3 entry never granted: %s (S3 at %0t)", tag, rname(rec[i]), rec[i].t_s3));
      n++;
    end
    if (n > 4) err("O-DRAIN", $sformatf("%s ... %0d S3 entries never granted in all", tag, n));
    if (ar_q.size() != 0) err("O-DRAIN", $sformatf("%s %0d HBM ARs never claimed by a fill grant", tag, ar_q.size()));
  endtask
  task automatic clear_stats(); n_s3 = 0; n_gnt = 0; n_direct = 0; n_gnt_ooo = 0; n_gnt_ooo_id = 0; max_live = live_cnt; endtask

  // HBM side: AR to a line with an AW and no B yet (independent of the scheduler signals)
  cache_hbm_order_mon #(.L(L), .ADDR_W(ADDR_W)) hbm_mon_inst (
    .aclk(aclk), .aresetn(aresetn),
    .m_ar_valid(m_ar_valid), .m_ar_ready(m_ar_ready), .m_ar_addr(m_ar_addr),
    .m_aw_valid(m_aw_valid), .m_aw_ready(m_aw_ready), .m_aw_addr(m_aw_addr),
    .m_b_valid(m_b_valid), .m_b_ready(m_b_ready)
  );
endmodule


// cache_hbm_order_mon: F7 / H8 on the HBM port: "an AR to a line that has an AW issued and no B yet is an error".
// Needs only the m_axi_mem handshakes, so it can be instantiated on a v2 RTL as well (tb_cache_subsystem does).
module cache_hbm_order_mon #(
  parameter int L      = 64,
  parameter int ADDR_W = 32
) (
  input logic              aclk,
  input logic              aresetn,
  input logic              m_ar_valid,
  input logic              m_ar_ready,
  input logic [ADDR_W-1:0] m_ar_addr,
  input logic              m_aw_valid,
  input logic              m_aw_ready,
  input logic [ADDR_W-1:0] m_aw_addr,
  input logic              m_b_valid,
  input logic              m_b_ready
);
  logic [ADDR_W-1:0] aw_q [$];             // lines of the AWs without B, in AW order (B comes in AW order: AW id is constant)
  int unsigned       err_count = 0;
  longint unsigned   n_ar = 0, n_aw = 0, n_b = 0, n_ar_while_aw_open = 0;
  int                max_open = 0;
  always @(posedge aclk) begin
    if (!aresetn) aw_q.delete();
    else begin
      // order inside a cycle: AR is checked against the AWs open BEFORE this cycle's B, then B pops, then the AW is added (as tb_cache_hbm_model)
      if (m_ar_valid && m_ar_ready) begin
        logic [ADDR_W-1:0] la;
        la = m_ar_addr & ~(ADDR_W'(L) - 1'b1);
        n_ar++;
        foreach (aw_q[i]) if (aw_q[i] == la) begin
          err_count++; n_ar_while_aw_open++;
`ifdef CACHE_ORDER_CHK_TB_PKG
          tb_cache_pkg::tb_err($sformatf("ORDERCHK O-HBM: AR of line %h while its write-back AW has no B yet (%0d open AWs)", la, aw_q.size()));
`else
          $error("ORDERCHK O-HBM: AR of line %h while its write-back AW has no B yet (%0d open AWs)", la, aw_q.size());
`endif
          break;
        end
      end
      if (m_b_valid && m_b_ready) begin
        n_b++;
        if (aw_q.size() == 0) begin
          err_count++;
`ifdef CACHE_ORDER_CHK_TB_PKG
          tb_cache_pkg::tb_err("ORDERCHK O-HBM: B handshake without an open AW");
`else
          $error("ORDERCHK O-HBM: B handshake without an open AW");
`endif
        end else void'(aw_q.pop_front());
      end
      if (m_aw_valid && m_aw_ready) begin aw_q.push_back(m_aw_addr & ~(ADDR_W'(L) - 1'b1)); n_aw++; if (aw_q.size() > max_open) max_open = aw_q.size(); end
    end
  end
endmodule
