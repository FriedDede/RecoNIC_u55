// kvs_dma_axi_slave: AXI4 slave model with a byte-addressed reference memory,
// for the kvs_dma block testbench (spec V1). Simulation only.
//
// - Sparse memory (associative array). Unwritten bytes read as pat(addr), a
//   function of the address and `salt`, so every read returns non-trivial data.
// - Single ID, in-order R and B responses.
// - Random arready/awready/wready, random AR->first R and AW->B latency,
//   random gaps between R beats, a limit on the bursts the slave accepts,
//   SLVERR/DECERR injection per burst (on one random beat for R) and EXOKAY on
//   non-error beats.
// - Checks every AR/AW (size 6, INCR, id 0, cache 0011, prot 0, user 0,
//   64B-aligned address, len+1 <= MAX_BURST, no 4 KB crossing), W never before
//   its AW (arch D1), wlast exactly on the burst's last beat, and the
//   outstanding counts against MAX_OUTSTANDING_RD/WR (F11, F12).
// - W beats may arrive before their AW handshake (AXI4 A3.3.1): they are queued
//   and paired with the accepted AWs in order. Checked: a W burst never starts
//   before AWVALID of its burst has been seen (same cycle allowed).
// - aw_waits_w = 1: AWREADY for a burst only after the first W beat of that
//   burst has been seen (legal slave behaviour; a master that holds W until the
//   AW handshake deadlocks against it).
//
// Configuration variables are set hierarchically by the testbench.
`timescale 1ns/1ps

module kvs_dma_axi_slave #(
  parameter int MAX_BURST          = 64,
  parameter int MAX_OUTSTANDING_RD = 16,
  parameter int MAX_OUTSTANDING_WR = 16
) (
  input  logic         aclk,
  input  logic         aresetn,
  // AR
  input  logic [kvs_pkg::MEM_ADDR_WIDTH-1:0] s_axi_araddr,
  input  logic [1:0]   s_axi_arburst,
  input  logic [3:0]   s_axi_arcache,
  input  logic [3:0]   s_axi_arid,
  input  logic [7:0]   s_axi_arlen,
  input  logic [2:0]   s_axi_arprot,
  input  logic [2:0]   s_axi_arsize,
  input  logic [3:0]   s_axi_aruser,
  input  logic         s_axi_arvalid,
  output logic         s_axi_arready,
  // R
  output logic [511:0] s_axi_rdata,
  output logic [1:0]   s_axi_rresp,
  output logic         s_axi_rlast,
  output logic         s_axi_rvalid,
  input  logic         s_axi_rready,
  // AW
  input  logic [kvs_pkg::MEM_ADDR_WIDTH-1:0] s_axi_awaddr,
  input  logic [1:0]   s_axi_awburst,
  input  logic [3:0]   s_axi_awcache,
  input  logic [3:0]   s_axi_awid,
  input  logic [7:0]   s_axi_awlen,
  input  logic [2:0]   s_axi_awprot,
  input  logic [2:0]   s_axi_awsize,
  input  logic [3:0]   s_axi_awuser,
  input  logic         s_axi_awvalid,
  output logic         s_axi_awready,
  // W
  input  logic [511:0] s_axi_wdata,
  input  logic [63:0]  s_axi_wstrb,
  input  logic         s_axi_wlast,
  input  logic         s_axi_wvalid,
  output logic         s_axi_wready,
  // B
  output logic [1:0]   s_axi_bresp,
  output logic         s_axi_bvalid,
  input  logic         s_axi_bready
);

  // ---------------------------------------------------------------------------
  // Configuration (testbench writes these)
  // ---------------------------------------------------------------------------
  int          ar_ready_pct = 100;
  int          aw_ready_pct = 100;
  int          w_ready_pct  = 100;
  int          rd_lat_min   = 0;     // AR hs -> first R beat may be presented (cycles)
  int          rd_lat_max   = 0;
  int          wr_lat_min   = 0;     // AW hs -> B may be presented (and after the last W)
  int          wr_lat_max   = 0;
  int          r_gap_pct    = 0;     // probability of an idle cycle before an R beat
  int          slv_max_rd   = 64;    // bursts the slave accepts before dropping arready
  int          slv_max_wr   = 64;
  int          rd_err_pct   = 0;     // per burst
  int          wr_err_pct   = 0;     // per burst
  int          exokay_pct   = 0;     // non-error beats/bursts answered with EXOKAY
  bit          hold_r       = 1'b0;  // present no new R beat
  bit          hold_b       = 1'b0;  // present no new B
  bit          aw_waits_w   = 1'b0;  // AWREADY only after the burst's first W beat
  byte unsigned salt        = 8'h5A;
  bit          verbose      = 1'b0;

  // ---------------------------------------------------------------------------
  // Statistics
  // ---------------------------------------------------------------------------
  int     errors;
  int     rd_out, wr_out, rd_out_max, wr_out_max;
  longint ar_cnt, aw_cnt, r_cnt, w_cnt, b_cnt;
  longint rd_err_bursts, wr_err_bursts;

  // ---------------------------------------------------------------------------
  // Reference memory
  // ---------------------------------------------------------------------------
  byte unsigned mem [longint unsigned];

  function automatic byte unsigned pat(longint unsigned a);
    return byte'(a ^ (a >> 8) ^ (a >> 16) ^ (a >> 24) ^ (a >> 32)) ^ byte'(a * 37) ^ salt;
  endfunction

  function automatic byte unsigned rd_byte(longint unsigned a);
    if (mem.exists(a)) return mem[a];
    return pat(a);
  endfunction

  function automatic void wr_byte(longint unsigned a, byte unsigned v);
    mem[a] = v;
  endfunction

  function automatic void clear_mem();
    mem.delete();
  endfunction

  function automatic void clear_stats();
    rd_out_max = rd_out;
    wr_out_max = wr_out;
    ar_cnt = 0; aw_cnt = 0; r_cnt = 0; w_cnt = 0; b_cnt = 0;
    rd_err_bursts = 0; wr_err_bursts = 0;
  endfunction

  function automatic void slv_err(string s);
    errors++;
    if (errors <= 100) $display("[%0t] SLV ERROR: %s", $time, s);
  endfunction

  // ---------------------------------------------------------------------------
  // Queues
  // ---------------------------------------------------------------------------
  typedef struct {
    longint unsigned addr;
    int              len;       // beats - 1
    longint          t_rdy;     // first cycle the first beat may be presented
    int              err_beat;  // -1: no error
    logic [1:0]      err_resp;
  } rburst_t;

  typedef struct {
    longint unsigned addr;
    int              len;
    longint          t_rdy;     // AW hs + latency
    logic [1:0]      resp;
  } wburst_t;

  typedef struct {
    longint     t_rdy;
    logic [1:0] resp;
  } bresp_t;

  rburst_t rq[$];      // accepted AR, head = burst being returned
  wburst_t wq[$];      // accepted AW waiting for W, head = burst being written
  bresp_t  bq[$];      // B to return, head = presented / next
  int      r_next;     // next beat of rq[0] to present
  int      w_beat;     // next beat of wq[0]

  typedef struct {
    logic [511:0] data;
    logic [63:0]  strb;
    logic         last;
  } wbeat_t;
  wbeat_t  wpend[$];          // W beats received, not yet paired with an accepted AW
  longint  aw_valid_seen;     // AW bursts whose AWVALID has been seen (presentations)
  longint  aw_hs_seen;        // AW handshakes
  longint  w_started;         // W bursts whose first beat has been received
  bit      w_in_burst;        // the last W beat had no wlast
  bit      aw_pend_prev;      // awvalid && !awready in the previous cycle
  longint  cyc;

  function automatic void chk_ax(string ch, logic [kvs_pkg::MEM_ADDR_WIDTH-1:0] addr, logic [7:0] len, logic [2:0] size,
                                 logic [1:0] burst, logic [3:0] id, logic [3:0] cache,
                                 logic [2:0] prot, logic [3:0] user);
    if ($isunknown({addr, len, size, burst, id, cache, prot, user}))
      slv_err($sformatf("%s has X/Z: addr=%h len=%h", ch, addr, len));
    if (size !== 3'b110)   slv_err($sformatf("%s addr=%h: size=%0d, expected 6 (I6)", ch, addr, size));
    if (burst !== 2'b01)   slv_err($sformatf("%s addr=%h: burst=%0d, expected INCR (I6)", ch, addr, burst));
    if (id !== 4'd0)       slv_err($sformatf("%s addr=%h: id=%0d, expected 0 (A6)", ch, addr, id));
    if (cache !== 4'b0011) slv_err($sformatf("%s addr=%h: cache=%b, expected 0011 (I6)", ch, addr, cache));
    if (prot !== 3'd0)     slv_err($sformatf("%s addr=%h: prot=%0d, expected 0 (I6)", ch, addr, prot));
    if (user !== 4'd0)     slv_err($sformatf("%s addr=%h: user=%0d, expected 0 (I6)", ch, addr, user));
    if (addr[5:0] !== 6'd0) slv_err($sformatf("%s addr=%h not 64B aligned (A1)", ch, addr));
    if (int'(len) + 1 > MAX_BURST)
      slv_err($sformatf("%s addr=%h: len+1=%0d > MAX_BURST=%0d (F3)", ch, addr, int'(len) + 1, MAX_BURST));
    if (int'(addr[11:6]) + int'(len) > 63)
      slv_err($sformatf("%s addr=%h len+1=%0d crosses 4 KB (F3)", ch, addr, int'(len) + 1));
  endfunction

  function automatic logic [1:0] pick_err();
    return ($urandom_range(1) == 0) ? 2'b10 : 2'b11;
  endfunction

  function automatic logic [1:0] okay_resp();
    return ($urandom_range(99) < exokay_pct) ? 2'b01 : 2'b00;
  endfunction

  // ---------------------------------------------------------------------------
  // Cycle model
  // ---------------------------------------------------------------------------
  always @(posedge aclk) begin : model
    rburst_t         rb;
    wburst_t         wb;
    bresp_t          bb;
    bit              r_busy, b_busy, exp_last;
    longint unsigned a;
    logic [511:0]    d;
    wbeat_t          wbt;

    if (!aresetn) begin
      rq.delete();
      wq.delete();
      bq.delete();
      r_next        = 0;
      w_beat        = 0;
      wpend.delete();
      aw_valid_seen = 0;
      aw_hs_seen    = 0;
      w_started     = 0;
      w_in_burst    = 1'b0;
      aw_pend_prev  = 1'b0;
      rd_out        = 0;
      wr_out        = 0;
      s_axi_arready <= 1'b0;
      s_axi_awready <= 1'b0;
      s_axi_wready  <= 1'b0;
      s_axi_rvalid  <= 1'b0;
      s_axi_bvalid  <= 1'b0;
      s_axi_rlast   <= 1'b0;
    end else begin
      // ---------------- R handshake (retire before accepting new AR) ----------
      if (s_axi_rvalid && s_axi_rready) begin
        r_cnt++;
        if (rq.size() == 0) begin
          slv_err("R handshake with no burst (model bug)");
        end else if (s_axi_rlast) begin
          void'(rq.pop_front());
          r_next = 0;
          rd_out--;
        end else begin
          r_next++;
        end
      end
      // ---------------- AR ----------------------------------------------------
      if (s_axi_arvalid && s_axi_arready) begin
        chk_ax("AR", s_axi_araddr, s_axi_arlen, s_axi_arsize, s_axi_arburst, s_axi_arid,
               s_axi_arcache, s_axi_arprot, s_axi_aruser);
        if (rd_out >= MAX_OUTSTANDING_RD)
          slv_err($sformatf("AR addr=%h: %0d read bursts already outstanding, MAX_OUTSTANDING_RD=%0d (F11)",
                            s_axi_araddr, rd_out, MAX_OUTSTANDING_RD));
        rd_out++;
        if (rd_out > rd_out_max) rd_out_max = rd_out;
        ar_cnt++;
        rb.addr  = longint'(s_axi_araddr);
        rb.len   = int'(s_axi_arlen);
        rb.t_rdy = cyc + longint'($urandom_range(rd_lat_max, rd_lat_min));
        if ($urandom_range(99) < rd_err_pct) begin
          rb.err_beat = $urandom_range(rb.len, 0);
          rb.err_resp = pick_err();
          rd_err_bursts++;
        end else begin
          rb.err_beat = -1;
          rb.err_resp = 2'b00;
        end
        rq.push_back(rb);
        if (verbose) $display("[%0t] SLV AR addr=%h len=%0d", $time, s_axi_araddr, s_axi_arlen);
      end
      // ---------------- B handshake -------------------------------------------
      if (s_axi_bvalid && s_axi_bready) begin
        b_cnt++;
        if (bq.size() == 0) slv_err("B handshake with no response (model bug)");
        else void'(bq.pop_front());
        wr_out--;
      end
      // ---------------- AW ----------------------------------------------------
      if (s_axi_awvalid && s_axi_awready) begin
        chk_ax("AW", s_axi_awaddr, s_axi_awlen, s_axi_awsize, s_axi_awburst, s_axi_awid,
               s_axi_awcache, s_axi_awprot, s_axi_awuser);
        if (wr_out >= MAX_OUTSTANDING_WR)
          slv_err($sformatf("AW addr=%h: %0d write bursts already outstanding, MAX_OUTSTANDING_WR=%0d (F12)",
                            s_axi_awaddr, wr_out, MAX_OUTSTANDING_WR));
        wr_out++;
        if (wr_out > wr_out_max) wr_out_max = wr_out;
        aw_cnt++;
        wb.addr  = longint'(s_axi_awaddr);
        wb.len   = int'(s_axi_awlen);
        wb.t_rdy = cyc + longint'($urandom_range(wr_lat_max, wr_lat_min));
        if ($urandom_range(99) < wr_err_pct) begin
          wb.resp = pick_err();
          wr_err_bursts++;
        end else begin
          wb.resp = okay_resp();
        end
        wq.push_back(wb);
        if (verbose) $display("[%0t] SLV AW addr=%h len=%0d", $time, s_axi_awaddr, s_axi_awlen);
      end
      // ---------------- AWVALID presentations (for the W-before-AWVALID check) --
      if (s_axi_awvalid && !aw_pend_prev) aw_valid_seen++;
      aw_pend_prev = s_axi_awvalid && !s_axi_awready;
      if (s_axi_awvalid && s_axi_awready) aw_hs_seen++;
      // ---------------- W: queue, may come before the AW handshake ------------
      if (s_axi_wvalid && s_axi_wready) begin
        w_cnt++;
        if ($isunknown(s_axi_wstrb) || $isunknown(s_axi_wlast))
          slv_err($sformatf("W beat with X in wstrb/wlast: %h %b", s_axi_wstrb, s_axi_wlast));
        if (!w_in_burst) begin
          w_started++;
          if (w_started > aw_valid_seen)
            slv_err($sformatf("W burst %0d starts before AWVALID of its burst (only %0d AW presented)",
                              w_started, aw_valid_seen));
        end
        w_in_burst = (s_axi_wlast !== 1'b1);
        wbt.data = s_axi_wdata;
        wbt.strb = s_axi_wstrb;
        wbt.last = s_axi_wlast;
        wpend.push_back(wbt);
      end
      // ---------------- pair queued W beats with accepted AWs, in order -------
      while (wq.size() > 0 && wpend.size() > 0) begin
        wbt = wpend.pop_front();
        a = wq[0].addr + 64 * longint'(w_beat);
        for (int i = 0; i < 64; i++)
          if (wbt.strb[i] === 1'b1) mem[a + i] = wbt.data[8*i +: 8];
        exp_last = (w_beat == wq[0].len);
        if (wbt.last !== exp_last)
          slv_err($sformatf("wlast=%0d on beat %0d of burst addr=%h len+1=%0d", wbt.last, w_beat,
                            wq[0].addr, wq[0].len + 1));
        if (exp_last) begin
          bb.t_rdy = (wq[0].t_rdy > cyc) ? wq[0].t_rdy : cyc;
          bb.resp  = wq[0].resp;
          bq.push_back(bb);
          void'(wq.pop_front());
          w_beat = 0;
        end else begin
          w_beat++;
        end
      end

      // ---------------- next-cycle outputs -------------------------------------
      r_busy = s_axi_rvalid && !s_axi_rready;
      if (!r_busy) begin
        if (rq.size() > 0 && !hold_r && rq[0].t_rdy <= cyc && ($urandom_range(99) >= r_gap_pct)) begin
          a = rq[0].addr + 64 * longint'(r_next);
          for (int i = 0; i < 64; i++) d[8*i +: 8] = rd_byte(a + i);
          s_axi_rvalid <= 1'b1;
          s_axi_rdata  <= d;
          s_axi_rresp  <= (r_next == rq[0].err_beat) ? rq[0].err_resp : okay_resp();
          s_axi_rlast  <= (r_next == rq[0].len);
        end else begin
          s_axi_rvalid <= 1'b0;
        end
      end

      b_busy = s_axi_bvalid && !s_axi_bready;
      if (!b_busy) begin
        if (bq.size() > 0 && !hold_b && bq[0].t_rdy <= cyc) begin
          s_axi_bvalid <= 1'b1;
          s_axi_bresp  <= bq[0].resp;
        end else begin
          s_axi_bvalid <= 1'b0;
        end
      end

      s_axi_arready <= ($urandom_range(99) < ar_ready_pct) && (rd_out < slv_max_rd);
      // aw_waits_w: the next AW to accept is burst aw_hs_seen+1; its first W beat must be in
      s_axi_awready <= ($urandom_range(99) < aw_ready_pct) && (wr_out < slv_max_wr) &&
                       (!aw_waits_w || (w_started > aw_hs_seen));
      s_axi_wready  <= ($urandom_range(99) < w_ready_pct);
    end
    cyc++;
  end

  initial begin
    errors = 0; rd_out = 0; wr_out = 0; rd_out_max = 0; wr_out_max = 0; cyc = 0;
    aw_valid_seen = 0; aw_hs_seen = 0; w_started = 0; w_in_burst = 1'b0; aw_pend_prev = 1'b0;
    s_axi_rdata = '0; s_axi_rresp = '0; s_axi_bresp = '0;
  end

endmodule
