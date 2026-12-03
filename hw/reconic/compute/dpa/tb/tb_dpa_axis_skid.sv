`timescale 1ns/1ps
// Self-checking testbench for dpa_axis_skid (uarch_lane.md section 1 test hooks): no beat lost/duplicated/reordered,
// m_tvalid/data stable while !m_tready, 1 beat/cycle sustained with continuous m_tready, absorbs exactly one extra beat on stall
// (s_tready == occupancy < 2), random stall stress.
// Plusargs: +test=<all|ideal|stall|rand> +nbeats=<N> +timeout_us=<n>
module tb_dpa_axis_skid;
  parameter int DATA_W = 512;
  parameter int KEEP_W = 64;
  parameter int USER_W = 22;
  localparam int BW = DATA_W + KEEP_W + 1 + USER_W;

  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;

  logic               s_axis_tvalid = 1'b0;
  logic [DATA_W-1:0]  s_axis_tdata  = '0;
  logic [KEEP_W-1:0]  s_axis_tkeep  = '0;
  logic               s_axis_tlast  = 1'b0;
  logic [USER_W-1:0]  s_axis_tuser  = '0;
  logic               s_axis_tready;
  logic               m_axis_tvalid;
  logic [DATA_W-1:0]  m_axis_tdata;
  logic [KEEP_W-1:0]  m_axis_tkeep;
  logic               m_axis_tlast;
  logic [USER_W-1:0]  m_axis_tuser;
  logic               m_axis_tready;

  dpa_axis_skid #(.DATA_W(DATA_W), .KEEP_W(KEEP_W), .USER_W(USER_W)) dut_inst (
    .aclk(aclk), .aresetn(aresetn),
    .s_axis_tvalid(s_axis_tvalid), .s_axis_tdata(s_axis_tdata), .s_axis_tkeep(s_axis_tkeep),
    .s_axis_tlast(s_axis_tlast), .s_axis_tuser(s_axis_tuser), .s_axis_tready(s_axis_tready),
    .m_axis_tvalid(m_axis_tvalid), .m_axis_tdata(m_axis_tdata), .m_axis_tkeep(m_axis_tkeep),
    .m_axis_tlast(m_axis_tlast), .m_axis_tuser(m_axis_tuser), .m_axis_tready(m_axis_tready)
  );

  int unsigned errors = 0;
  task automatic err(input string s);
    errors++;
    if (errors <= 40) $display("[%0t] ERROR: %s", $time, s);
  endtask

  int unsigned p_in, p_out, p_burst;
  logic out_hold;
  dpa_tb_bp out_bp_inst (.clk(aclk), .p_ready(p_out), .p_burst(p_burst), .burst_len_max(32'd30), .force_low(out_hold), .ready(m_axis_tready));

  a_stable: assert property (@(posedge aclk) disable iff (!aresetn)
    (m_axis_tvalid && !m_axis_tready) |=> (m_axis_tvalid && $stable(m_axis_tdata) && $stable(m_axis_tkeep) && $stable(m_axis_tlast) && $stable(m_axis_tuser)))
    else err("m_axis not stable while !m_tready");

  typedef logic [BW-1:0] word_t;
  word_t in_q [$];
  word_t exp_q [$];
  int unsigned n_in, n_out, stalls_in;
  bit ideal_chk;
  bit ideal_started;

  function automatic word_t rnd_word();
    word_t w;
    for (int k = 0; k < BW; k += 32) w[k +: 32] = $urandom;
    return w;
  endfunction

  // driver: random valid gaps, valid held until accepted
  always @(posedge aclk) begin : drv
    word_t w;
    if (!aresetn) begin
      s_axis_tvalid <= 1'b0;
    end else if (!s_axis_tvalid || s_axis_tready === 1'b1) begin
      if (in_q.size() > 0 && $urandom_range(99) < p_in) begin
        w = in_q.pop_front();
        s_axis_tvalid <= 1'b1;
        {s_axis_tdata, s_axis_tkeep, s_axis_tlast, s_axis_tuser} <= w;
      end else begin
        s_axis_tvalid <= 1'b0;
        w = rnd_word();
        {s_axis_tdata, s_axis_tkeep, s_axis_tlast, s_axis_tuser} <= w;
      end
    end
  end

  always @(posedge aclk) begin : scoreboard
    word_t w;
    if (!aresetn) begin
      exp_q.delete(); n_in = 0; n_out = 0; ideal_started = 1'b0;
    end else begin
      if (m_axis_tvalid === 1'b1 && !(n_in > n_out)) err("m_tvalid with no beat inside");
      if (n_in - n_out > 2) err("more than 2 beats held");
      // latency 1: a beat accepted into an empty slice is visible the next cycle
      if (n_in == n_out && m_axis_tvalid === 1'b1) err("m_tvalid high on empty slice");
      if (s_axis_tready !== (n_in - n_out < 2))
        err($sformatf("s_tready=%b but occupancy=%0d (expected tready = occupancy<2)", s_axis_tready, n_in - n_out));
      if (ideal_chk && ideal_started && s_axis_tvalid && s_axis_tready !== 1'b1) stalls_in++;
      if (s_axis_tvalid && s_axis_tready === 1'b1) begin
        ideal_started = 1'b1;
        exp_q.push_back({s_axis_tdata, s_axis_tkeep, s_axis_tlast, s_axis_tuser});
        n_in++;
      end
      if (m_axis_tvalid === 1'b1 && m_axis_tready === 1'b1) begin
        if (exp_q.size() == 0) err("output beat without input");
        else begin
          w = exp_q.pop_front();
          if ({m_axis_tdata, m_axis_tkeep, m_axis_tlast, m_axis_tuser} !== w)
            err($sformatf("beat %0d mismatch exp=%h act=%h", n_out, w, {m_axis_tdata, m_axis_tkeep, m_axis_tlast, m_axis_tuser}));
        end
        n_out++;
      end
    end
  end

  task automatic push(input int unsigned n);
    for (int i = 0; i < n; i++) in_q.push_back(rnd_word());
  endtask

  task automatic drain(input string name);
    int unsigned c = 0, idle = 0;
    forever begin
      @(posedge aclk);
      c++;
      if (in_q.size() == 0 && !s_axis_tvalid && exp_q.size() == 0) idle++; else idle = 0;
      if (idle > 10) break;
      if (c > 2000000) begin err($sformatf("%s: drain timeout", name)); break; end
    end
    $display("[%0t] %s done: beats in=%0d out=%0d errors=%0d", $time, name, n_in, n_out, errors);
  endtask

  task automatic do_reset();
    repeat (2) @(posedge aclk);
    aresetn <= 1'b0;
    repeat (4) @(posedge aclk);
    aresetn <= 1'b1;
    repeat (2) @(posedge aclk);
  endtask

  string test;
  int unsigned nbeats, timeout_us;
  initial begin
    if (!$value$plusargs("test=%s", test)) test = "all";
    if (!$value$plusargs("nbeats=%d", nbeats)) nbeats = 20000;
    if (!$value$plusargs("timeout_us=%d", timeout_us)) timeout_us = 100000;
    $display("tb_dpa_axis_skid: DATA_W=%0d USER_W=%0d test=%s", DATA_W, USER_W, test);
    p_in = 100; p_out = 100; p_burst = 0; out_hold = 1'b0; ideal_chk = 1'b0; stalls_in = 0;
    repeat (3) @(posedge aclk);
    if (test == "all" || test == "ideal") begin
      do_reset(); p_in = 100; p_out = 100; p_burst = 0;
      push(2000); ideal_chk = 1'b1; stalls_in = 0;
      drain("ideal");
      ideal_chk = 1'b0;
      if (stalls_in != 0) err($sformatf("ideal: s_tready low %0d cycles with continuous m_tready (not 1 beat/cycle)", stalls_in));
    end
    if (test == "all" || test == "stall") begin
      do_reset(); p_in = 100; p_out = 100;
      for (int r = 0; r < 20; r++) begin
        out_hold = 1'b1; push(6); repeat ($urandom_range(12, 1)) @(posedge aclk);
        out_hold = 1'b0; repeat ($urandom_range(6, 1)) @(posedge aclk);
      end
      out_hold = 1'b0;
      drain("stall");
    end
    if (test == "all" || test == "rand") begin
      do_reset();
      for (int pf = 0; pf < 4; pf++) begin
        p_in  = (pf == 0) ? 100 : (pf == 1) ? 50 : (pf == 2) ? 90 : 20;
        p_out = (pf == 0) ? 50 : (pf == 1) ? 50 : (pf == 2) ? 20 : 90;
        p_burst = (pf == 2) ? 20 : 3;
        push(nbeats / 4);
        drain($sformatf("rand %0d", pf));
      end
    end
    repeat (10) @(posedge aclk);
    $display("Error count: %0d", errors);
    if (errors == 0) $display("TEST PASSED"); else $display("TEST FAILED");
    $finish;
  end
  initial begin
    #(timeout_us * 1000);
    $display("[%0t] ERROR: watchdog timeout", $time);
    $display("Error count: %0d", errors + 1);
    $display("TEST FAILED");
    $finish;
  end
endmodule
