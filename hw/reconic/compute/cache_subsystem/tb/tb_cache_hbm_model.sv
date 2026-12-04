`timescale 1ns/1ps
//==============================================================================================
// tb_cache_hbm_model: AXI4 slave model of the HBM side of the cache (m_axi_mem of cache_axi_wrapper), for tb_cache_subsystem.
//  - storage: 64 B words in an associative array (initial content = pat_word(address), so reads of never-written lines are checkable)
//  - AR: configurable ready probability, per-AR latency (rd_lat_min..rd_lat_max cycles), R beats in AR order (all cache ARs share one
//    ID, so in-order per ID is the only order the real HBM path gives), R beat probability r_pct, optional SLVERR injection
//  - AW/W: W accepted with or without a prior AW (w_needs_aw = 0/1), W data applied to the storage when AW and the whole W burst are
//    present, B after b_dly_min..b_dly_max cycles (in order), B ready is the DUT's bready
//  - outstanding tracking (ar_out, max_ar_out_seen, pend_wb per line), event logs (cycle + address) for ARs, AWs, Bs
//  - checks (tb_err): AR/AW line aligned, len = L/64-1, size 6, INCR, ids 4'b0010 / 4'b0001; W strobes all ones, WLAST position;
//    AR of a line while a write-back of the same line is not acknowledged (B not yet handshaken); W valid must follow an AW within
//    16 idle cycles (the cache issues AW only with the whole line buffered)
// Error injection (inj_err_pct) is off by default.
//==============================================================================================
module tb_cache_hbm_model #(
  parameter int L    = 64,
  parameter int ID_W = 4
) (
  input logic clk,
  input logic rstn,
  AXI_BUS.Slave s
);
  import tb_cache_pkg::*;

  localparam int BPL = L / 64;
  localparam int OB  = $clog2(L);

  // ---------------------------------------------------------------- knobs (set by the test bench)
  int rd_lat_min   = 20;     // cycles from AR accept to the first R beat being eligible
  int rd_lat_max   = 20;     // random extra latency is rd_lat_min .. rd_lat_max
  int b_dly_min    = 2;      // cycles from the last W beat to B being eligible
  int b_dly_max    = 2;
  int ar_rdy_pct   = 100;    // ready probabilities (percent per cycle)
  int aw_rdy_pct   = 100;
  int w_rdy_pct    = 100;
  int r_pct        = 100;    // R beat present probability
  int b_pct        = 100;
  int max_ar_out   = 1024;   // accept limit (ready low above)
  int max_aw_out   = 1024;
  bit w_needs_aw   = 0;      // 1: W ready only while an AW without complete W exists (like the lane HBM model)
  int inj_err_pct  = 0;      // percent of R bursts / B responses answered with SLVERR (off by default)
  bit chk_en       = 1;

  // ---------------------------------------------------------------- storage
  logic [511:0] hmem [longint unsigned];
  function automatic logic [511:0] get_word(longint unsigned k);
    return hmem.exists(k) ? hmem[k] : pat_word(k);
  endfunction

  // ---------------------------------------------------------------- counters / logs
  typedef struct { longint unsigned cyc; longint unsigned addr; time t; } ev_t;
  ev_t ar_log[$], aw_log[$], b_log[$];     // b_log.addr = address of the AW the B belongs to
  longint unsigned n_ar = 0, n_aw = 0, n_w = 0, n_r = 0, n_b = 0, n_err_inj = 0;
  int ar_out = 0, max_ar_out_seen = 0;
  int aw_pend = 0, max_aw_pend_seen = 0;   // AW accepted, B not yet handshaken
  int pend_wb [longint unsigned];          // line key -> write-backs accepted and not acknowledged
  longint unsigned cyc = 0;
  always @(posedge clk) cyc <= cyc + 1;
  function automatic void clr_max(); max_ar_out_seen = ar_out; max_aw_pend_seen = aw_pend; endfunction

  // ---------------------------------------------------------------- read side
  typedef struct { logic [ID_W-1:0] id; longint unsigned addr; int len; longint unsigned ready_at; bit err; } rd_t;
  rd_t rdq[$];
  bit r_act; rd_t r_cur; int r_beat;
  logic ar_rdy_q;
  assign s.ar_ready = ar_rdy_q;

  // ---------------------------------------------------------------- write side
  typedef struct { logic [ID_W-1:0] id; longint unsigned addr; int len; } aw_t;
  typedef struct { logic [ID_W-1:0] id; longint unsigned addr; longint unsigned ready_at; bit err; } b_t;
  typedef struct { logic [511:0] d; logic [63:0] st; bit last; } wb_t;
  aw_t awq[$]; b_t bq[$]; wb_t wq[$];
  logic aw_rdy_q, w_rdy_q;
  int w_credit_q = 0;                      // AW accepted minus W bursts completed (registered)
  longint unsigned n_wlast = 0;
  assign s.aw_ready = aw_rdy_q;
  assign s.w_ready  = w_rdy_q && (!w_needs_aw || w_credit_q > 0) && (wq.size() < 64);

  function automatic bit idle();
    return (ar_out == 0) && (aw_pend == 0) && (rdq.size() == 0) && (awq.size() == 0) && (bq.size() == 0) && (wq.size() == 0);
  endfunction
  longint unsigned b_cur_addr = 0;           // address of the AW whose B is on the channel (B is in order, one at a time)

  // W-follows-AW check state
  longint unsigned n_aw_off = 0, n_w_start = 0;
  bit aw_v_q = 0, w_inburst = 0;
  int w_idle_cnt = 0;

  function automatic int rnd_range(int lo, int hi);
    if (hi <= lo) return lo;
    return lo + $urandom_range(hi - lo);
  endfunction

  always @(posedge clk) begin
    if (!rstn) begin
      rdq.delete(); awq.delete(); bq.delete(); wq.delete(); pend_wb.delete();
      r_act = 0; ar_rdy_q <= 0; aw_rdy_q <= 0; w_rdy_q <= 0; w_credit_q <= 0;
      s.r_valid <= 0; s.r_last <= 0; s.r_id <= '0; s.r_data <= '0; s.r_resp <= '0; s.r_user <= '0;
      s.b_valid <= 0; s.b_id <= '0; s.b_resp <= '0; s.b_user <= '0;
      ar_out = 0; aw_pend = 0; n_aw_off = 0; n_w_start = 0; n_wlast = 0; aw_v_q <= 0; w_inburst = 0; w_idle_cnt = 0;
    end else begin
      // ---------------- AR
      ar_rdy_q <= (($urandom_range(99) < ar_rdy_pct) && ar_out < max_ar_out);
      if (s.ar_valid && s.ar_ready) begin
        automatic rd_t e;
        automatic longint unsigned line = longint'(s.ar_addr) >> OB;
        e.id = s.ar_id; e.addr = s.ar_addr; e.len = s.ar_len;
        e.ready_at = cyc + rnd_range(rd_lat_min, rd_lat_max);
        e.err = (inj_err_pct > 0) && ($urandom_range(99) < inj_err_pct);
        rdq.push_back(e);
        n_ar++; ar_out++;
        if (ar_out > max_ar_out_seen) max_ar_out_seen = ar_out;
        begin ev_t ev; ev.cyc = cyc; ev.addr = s.ar_addr; ev.t = $time; ar_log.push_back(ev); end
        if (chk_en) begin
          if (s.ar_addr[OB-1:0] != '0) tb_err($sformatf("HBM AR addr %h not line (%0d B) aligned", s.ar_addr, L));
          if (s.ar_len != 8'(BPL-1)) tb_err($sformatf("HBM AR addr %h len=%0d, expected %0d", s.ar_addr, s.ar_len, BPL-1));
          if (s.ar_size != 3'd6) tb_err($sformatf("HBM AR addr %h size=%0d, expected 6", s.ar_addr, s.ar_size));
          if (s.ar_burst != 2'b01) tb_err($sformatf("HBM AR addr %h burst=%0d, expected INCR", s.ar_addr, s.ar_burst));
          if (s.ar_id != 4'b0010) tb_err($sformatf("HBM AR addr %h id=%b, expected 0010", s.ar_addr, s.ar_id));
          // fill of a line whose write-back has not been acknowledged by B (checked before this cycle's B is processed)
          if (pend_wb.exists(line) && pend_wb[line] > 0)
            tb_err($sformatf("HBM AR of line %h while its write-back is not acknowledged (%0d pending): stale fill risk", s.ar_addr, pend_wb[line]));
        end
      end
      // ---------------- R drive
      if (s.r_valid && s.r_ready) begin
        s.r_valid <= 0; s.r_last <= 0; n_r++;
        r_beat++;
        if (r_beat > r_cur.len) begin r_act = 0; ar_out--; end
      end
      if (!r_act && rdq.size() > 0 && rdq[0].ready_at <= cyc) begin
        r_cur = rdq[0]; rdq.delete(0); r_act = 1; r_beat = 0;
      end
      if (r_act && (!s.r_valid || s.r_ready) && ($urandom_range(99) < r_pct)) begin
        s.r_valid <= 1; s.r_id <= r_cur.id; s.r_data <= get_word((r_cur.addr >> 6) + r_beat);
        s.r_resp <= r_cur.err ? 2'b10 : 2'b00; s.r_last <= (r_beat == r_cur.len); s.r_user <= '0;
        if (r_cur.err && r_beat == 0) n_err_inj++;
      end
      // ---------------- AW / W
      aw_rdy_q <= (($urandom_range(99) < aw_rdy_pct) && aw_pend < max_aw_out);
      w_rdy_q  <= ($urandom_range(99) < w_rdy_pct);
      if (s.aw_valid && s.aw_ready) begin
        automatic aw_t a; automatic longint unsigned line = longint'(s.aw_addr) >> OB;
        a.id = s.aw_id; a.addr = s.aw_addr; a.len = s.aw_len;
        awq.push_back(a); n_aw++; aw_pend++;
        if (aw_pend > max_aw_pend_seen) max_aw_pend_seen = aw_pend;
        pend_wb[line] = pend_wb.exists(line) ? pend_wb[line] + 1 : 1;
        begin ev_t ev; ev.cyc = cyc; ev.addr = s.aw_addr; ev.t = $time; aw_log.push_back(ev); end
        if (chk_en) begin
          if (s.aw_addr[OB-1:0] != '0) tb_err($sformatf("HBM AW addr %h not line (%0d B) aligned", s.aw_addr, L));
          if (s.aw_len != 8'(BPL-1)) tb_err($sformatf("HBM AW addr %h len=%0d, expected %0d", s.aw_addr, s.aw_len, BPL-1));
          if (s.aw_size != 3'd6) tb_err($sformatf("HBM AW addr %h size=%0d, expected 6", s.aw_addr, s.aw_size));
          if (s.aw_burst != 2'b01) tb_err($sformatf("HBM AW addr %h burst=%0d, expected INCR", s.aw_addr, s.aw_burst));
          if (s.aw_id != 4'b0001) tb_err($sformatf("HBM AW addr %h id=%b, expected 0001", s.aw_addr, s.aw_id));
        end
      end
      if (s.w_valid && s.w_ready) begin
        automatic wb_t w;
        w.d = s.w_data; w.st = s.w_strb; w.last = s.w_last;
        wq.push_back(w); n_w++;
        if (chk_en && s.w_strb !== {64{1'b1}}) tb_err($sformatf("HBM W strobe %h, expected all ones", s.w_strb));
        if (s.w_last) n_wlast++;
      end
      // commit: AW present and its whole W burst present
      while (awq.size() > 0 && wq.size() >= awq[0].len + 1) begin
        automatic aw_t a = awq[0];
        automatic b_t b;
        for (int i = 0; i <= a.len; i++) begin
          if (chk_en) begin
            if (i == a.len && !wq[i].last) tb_err($sformatf("HBM W: WLAST missing at beat %0d (AW %h)", i, a.addr));
            if (i <  a.len &&  wq[i].last) tb_err($sformatf("HBM W: early WLAST at beat %0d of %0d (AW %h)", i, a.len + 1, a.addr));
          end
          hmem[(a.addr >> 6) + i] = wq[i].d;
        end
        for (int i = 0; i <= a.len; i++) void'(wq.pop_front());
        b.id = a.id; b.addr = a.addr; b.ready_at = cyc + rnd_range(b_dly_min, b_dly_max);
        b.err = (inj_err_pct > 0) && ($urandom_range(99) < inj_err_pct);
        bq.push_back(b); void'(awq.pop_front());
      end
      w_credit_q <= int'(n_aw) - int'(n_wlast);
      // ---------------- B
      if (s.b_valid && s.b_ready) begin
        s.b_valid <= 0; n_b++; aw_pend--;
        // the B just acknowledged belongs to the oldest write (in order)
        begin
          automatic ev_t ev; automatic longint unsigned line = longint'(b_cur_addr) >> OB;
          ev.cyc = cyc; ev.addr = b_cur_addr; ev.t = $time; b_log.push_back(ev);
          if (pend_wb.exists(line)) begin pend_wb[line] = pend_wb[line] - 1; if (pend_wb[line] == 0) pend_wb.delete(line); end
        end
      end
      if ((!s.b_valid || s.b_ready) && bq.size() > 0 && bq[0].ready_at <= cyc && ($urandom_range(99) < b_pct)) begin
        s.b_valid <= 1; s.b_id <= bq[0].id; s.b_resp <= bq[0].err ? 2'b10 : 2'b00; s.b_user <= '0;
        b_cur_addr = bq[0].addr; if (bq[0].err) n_err_inj++;
        bq.delete(0);
      end
      // ---------------- W follows AW
      begin
        automatic bit awv_new = s.aw_valid && !aw_v_q;
        if (awv_new) n_aw_off++;
        aw_v_q <= s.aw_valid && !(s.aw_ready);   // valid held: not a new AW next cycle
        if (s.w_valid && !w_inburst) begin n_w_start++; w_inburst = 1; end
        if (s.w_valid && s.w_ready && s.w_last) w_inburst = 0;
        if (!s.w_valid && n_aw_off > n_w_start) w_idle_cnt++; else w_idle_cnt = 0;
        if (chk_en && w_idle_cnt == 16)
          tb_err($sformatf("HBM: W data did not follow an AW within 16 cycles (AWs offered %0d, W bursts started %0d)", n_aw_off, n_w_start));
      end
    end
  end
endmodule
