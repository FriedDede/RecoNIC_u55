`timescale 1ns/1ps
// T2: self-checking testbench for dpa_tx_arbiter (uarch_lane.md section 3, hooks H-B1..H-B6; spec F5).
// Written from the spec only. Port arrays assumed UNPACKED ([N_LANES] after the name); compile with +define+TB_PACKED_PORTS
// if the RTL declares them packed.
//
// Reference model (cycle accurate, per spec 3.2, driven by the OBSERVED lane tvalid/tready/tlast): locked/sel/rr state machine,
// grant = first requesting lane from rr (frozen at the first cycle a packet is PRESENTED, not accepted), per-packet RR.
//   - the DUT may assert tready only for the selected lane (and only with a request when unlocked)
//   - every accepted lane beat is queued with its lane tuser_size; the output must reproduce that stream beat-exactly
//     (no interleave, no loss, tuser_size passthrough on every beat)
//   - fairness: a lane that presents at a grant event and is not granted waits at most N-1 grants
//   - throughput: a lane beat that is presented may only be refused when the output slice holds MAX_INFLIGHT beats
// Plusargs: +test=<all|conc|fair|single|stall|rand|rstmid> +npkts=<N total for rand, default 6000> +seed=<n> +timeout_us=<n>
// Parameters: L, MAX_INFLIGHT (beats the output skid may hold, ASSUMED 2).

`ifdef TB_PACKED_PORTS
  `define LANE_BIT(n)    logic [L-1:0] n
  `define LANE_VEC(w, n) logic [L-1:0][w-1:0] n
`else
  `define LANE_BIT(n)    logic n [L]
  `define LANE_VEC(w, n) logic [w-1:0] n [L]
`endif

module tb_dpa_tx_arbiter;
  parameter int L            = 3;
  parameter int MAX_INFLIGHT = 2;
  localparam int DW = 512;
  localparam int KW = 64;

  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;

  `LANE_BIT(s_axis_tvalid);
  `LANE_BIT(s_axis_tlast);
  `LANE_VEC(DW, s_axis_tdata);
  `LANE_VEC(KW, s_axis_tkeep);
  `LANE_VEC(16, s_axis_tuser_size);
  `LANE_BIT(s_axis_tready);
  logic            m_axis_tvalid;
  logic            m_axis_tlast;
  logic            m_axis_tready;
  logic [DW-1:0]   m_axis_tdata;
  logic [KW-1:0]   m_axis_tkeep;
  logic [15:0]     m_axis_tuser_size;

  dpa_tx_arbiter #(.N_LANES(L)) dut_inst (
    .aclk(aclk), .aresetn(aresetn),
    .s_axis_tvalid(s_axis_tvalid), .s_axis_tlast(s_axis_tlast), .s_axis_tdata(s_axis_tdata),
    .s_axis_tkeep(s_axis_tkeep), .s_axis_tuser_size(s_axis_tuser_size), .s_axis_tready(s_axis_tready),
    .m_axis_tvalid(m_axis_tvalid), .m_axis_tlast(m_axis_tlast), .m_axis_tready(m_axis_tready),
    .m_axis_tdata(m_axis_tdata), .m_axis_tkeep(m_axis_tkeep), .m_axis_tuser_size(m_axis_tuser_size)
  );

  int unsigned errors = 0;
  task automatic err(input string s);
    errors++;
    if (errors <= 40) $display("[%0t] ERROR: %s", $time, s);
  endtask

  typedef struct {
    logic [DW-1:0] data;
    logic [KW-1:0] keep;
    logic          last;
    logic [15:0]   user;
  } beat_t;

  typedef struct {
    beat_t       b;
    int          lane;
    int unsigned pid;
  } ebeat_t;

  beat_t  lane_q [L][$];
  ebeat_t exp_q [$];

  // knobs
  int unsigned p_gap   [L];      // percent gap before a lane beat (also inside packets)
  int unsigned gap_max;
  int unsigned p_out;            // output tready percent
  int unsigned p_out_burst;      // per-mille
  logic        out_hold;
  bit          bubble_chk;
  bit          single_chk;

  task automatic set_ideal();
    for (int i = 0; i < L; i++) p_gap[i] = 0;
    gap_max = 1; p_out = 100; p_out_burst = 0; out_hold = 1'b0;
  endtask

  task automatic set_profile(input int pf);
    for (int i = 0; i < L; i++) p_gap[i] = (pf == 0) ? 10 + 15 * (i % 3) : (pf == 1) ? 40 : 3;
    gap_max = (pf == 1) ? 12 : 4;
    p_out = (pf == 0) ? 70 : (pf == 1) ? 30 : 95;
    p_out_burst = (pf == 1) ? 15 : 4;
    out_hold = 1'b0;
  endtask

  // ---------------------------------------------------------------- output ready + protocol assertion
  dpa_tb_bp out_bp_inst (.clk(aclk), .p_ready(p_out), .p_burst(p_out_burst), .burst_len_max(32'd40),
                         .force_low(out_hold), .ready(m_axis_tready));

  a_out_stable: assert property (@(posedge aclk) disable iff (!aresetn)
    (m_axis_tvalid && !m_axis_tready) |=>
      (m_axis_tvalid && $stable(m_axis_tdata) && $stable(m_axis_tkeep) && $stable(m_axis_tlast) && $stable(m_axis_tuser_size)))
    else err("H-B4: m_axis valid/data/keep/last/tuser_size not stable while !tready");

  // ---------------------------------------------------------------- lane drivers
  generate
    for (genvar i = 0; i < L; i++) begin : gen_src
      logic          v_q = 1'b0;
      logic [DW-1:0] d_q = '0;
      logic [KW-1:0] k_q = '0;
      logic          l_q = 1'b0;
      logic [15:0]   u_q = '0;
      assign s_axis_tvalid[i]     = v_q;
      assign s_axis_tdata[i]      = d_q;
      assign s_axis_tkeep[i]      = k_q;
      assign s_axis_tlast[i]      = l_q;
      assign s_axis_tuser_size[i] = u_q;
      int unsigned gcnt = 0;
      always @(posedge aclk) begin : drv
        beat_t b;
        if (!aresetn) begin
          v_q <= 1'b0;
          gcnt = 0;
        end else if (!v_q || s_axis_tready[i] === 1'b1) begin
          if (gcnt > 0) begin
            gcnt--;
            v_q <= 1'b0;
            d_q <= {16{$urandom}};
            u_q <= 16'($urandom);
          end else if (lane_q[i].size() > 0) begin
            b = lane_q[i].pop_front();
            v_q <= 1'b1; d_q <= b.data; k_q <= b.keep; l_q <= b.last; u_q <= b.user;
            if ($urandom_range(99) < p_gap[i]) gcnt = $urandom_range(gap_max, 1);
          end else begin
            v_q <= 1'b0;
            d_q <= {16{$urandom}};
            u_q <= 16'($urandom);
          end
        end
      end
    end
  endgenerate

  // ---------------------------------------------------------------- reference model + scoreboard
  bit          locked_m;
  int          sel_m, rr_m;
  int unsigned pid_cnt, lane_pid [L];
  int unsigned wait_cnt [L];
  int unsigned grants [L];
  int unsigned acc_beats, out_beats, n_pkts_out;
  bit          out_prev_last;
  int unsigned out_prev_pid;
  bit          out_started;
  int unsigned bubbles, stalls;
  logic [L-1:0] req_vec;

  covergroup cg_arb @(posedge aclk iff (aresetn));
    cp_nvalid: coverpoint $countones(req_vec) { bins none = {0}; bins one = {1}; bins many = {[2:L]}; }
    cp_out: coverpoint m_axis_tready { bins low = {0}; bins high = {1}; }
    cp_lock: coverpoint locked_m { bins free = {0}; bins locked = {1}; }
    x: cross cp_nvalid, cp_out, cp_lock;
  endgroup
  cg_arb cga = new();

  always @(posedge aclk) begin : scoreboard
    int cur;
    bit core_vld;
    bit fire;
    int nv;
    ebeat_t e;
    beat_t  ob;
    for (int i = 0; i < L; i++) req_vec[i] = (s_axis_tvalid[i] === 1'b1);
    if (!aresetn) begin
      locked_m = 1'b0; sel_m = 0; rr_m = 0; pid_cnt = 0;
      for (int i = 0; i < L; i++) begin lane_pid[i] = 0; wait_cnt[i] = 0; grants[i] = 0; end
      exp_q.delete(); acc_beats = 0; out_beats = 0; n_pkts_out = 0;
      out_prev_last = 1'b1; out_prev_pid = 0; out_started = 1'b0;
    end else begin
      // ---- model of the arbiter core
      cur = sel_m; core_vld = 1'b0;
      if (locked_m) begin
        core_vld = req_vec[sel_m];
      end else begin
        for (int k = 0; k < L; k++) begin
          int j;
          j = (rr_m + k) % L;
          if (!core_vld && req_vec[j]) begin core_vld = 1'b1; cur = j; end
        end
      end
      for (int i = 0; i < L; i++) begin
        if ($isunknown(s_axis_tready[i])) err($sformatf("lane %0d: tready X/Z", i));
        if (s_axis_tready[i] === 1'b1) begin
          if (i != cur) err($sformatf("tready asserted on lane %0d but selected lane is %0d (locked=%0b)", i, cur, locked_m));
          else if (!locked_m && !core_vld) err($sformatf("lane %0d tready without a request while unlocked", i));
        end
      end
      fire = core_vld && (s_axis_tready[cur] === 1'b1);
      if (single_chk && core_vld && !fire) stalls++;
      if (core_vld && !fire && (acc_beats - out_beats) < MAX_INFLIGHT)
        err($sformatf("lane %0d presented but refused while only %0d beats are in the output slice", cur, acc_beats - out_beats));
      // grant event (unlocked, request present)
      if (core_vld && !locked_m) begin
        grants[cur]++;
        for (int i = 0; i < L; i++) begin
          if (i == cur) wait_cnt[i] = 0;
          else if (req_vec[i]) begin
            wait_cnt[i]++;
            if (wait_cnt[i] >= L) err($sformatf("fairness: lane %0d presented through %0d grants without being granted", i, wait_cnt[i]));
          end else wait_cnt[i] = 0;
        end
      end
      if (fire) begin
        e.b.data = s_axis_tdata[cur]; e.b.keep = s_axis_tkeep[cur]; e.b.last = s_axis_tlast[cur]; e.b.user = s_axis_tuser_size[cur];
        e.lane = cur;
        e.pid  = (cur << 24) | lane_pid[cur];
        exp_q.push_back(e);
        acc_beats++;
        if (s_axis_tlast[cur] === 1'b1) lane_pid[cur]++;
      end
      if (core_vld) begin
        if (!locked_m) rr_m = (cur == L - 1) ? 0 : cur + 1;
        if (fire && s_axis_tlast[cur] === 1'b1) locked_m = 1'b0;
        else begin locked_m = 1'b1; sel_m = cur; end
      end
      // ---- output monitor
      if ($isunknown(m_axis_tvalid)) err("m_axis_tvalid X/Z");
      if (exp_q.size() == 0 && m_axis_tvalid !== 1'b1) out_started = 1'b0;   // pipeline empty: startup latency is not a bubble
      if (bubble_chk && out_started && &req_vec && m_axis_tvalid !== 1'b1) bubbles++;
      if (m_axis_tvalid === 1'b1 && m_axis_tready === 1'b1) begin
        out_started = 1'b1;
        out_beats++;
        if (exp_q.size() == 0) begin
          err("output beat with no accepted input beat");
        end else begin
          e = exp_q.pop_front();
          if (m_axis_tdata !== e.b.data)
            err($sformatf("beat %0d (lane %0d pid %h): tdata mismatch exp=%h act=%h", out_beats, e.lane, e.pid, e.b.data, m_axis_tdata));
          if (m_axis_tkeep !== e.b.keep)
            err($sformatf("beat %0d (lane %0d): tkeep mismatch exp=%h act=%h", out_beats, e.lane, e.b.keep, m_axis_tkeep));
          if (m_axis_tlast !== e.b.last)
            err($sformatf("beat %0d (lane %0d): tlast mismatch exp=%b act=%b", out_beats, e.lane, e.b.last, m_axis_tlast));
          if (m_axis_tuser_size !== e.b.user)
            err($sformatf("H-B2 beat %0d (lane %0d): tuser_size mismatch exp=%h act=%h", out_beats, e.lane, e.b.user, m_axis_tuser_size));
          if (!out_prev_last && e.pid != out_prev_pid)
            err($sformatf("H-B3: beats of two packets interleaved at the output (lane %0d inside packet %h)", e.lane, out_prev_pid));
          out_prev_last = e.b.last; out_prev_pid = e.pid;
          if (e.b.last) n_pkts_out++;
        end
      end
    end
  end

  // ---------------------------------------------------------------- helpers
  task automatic push_lane(input int ln, input int nb, input logic [15:0] user, input bit patt = 1'b0);
    beat_t x;
    for (int b = 0; b < nb; b++) begin
      for (int w = 0; w < 16; w++) x.data[32*w +: 32] = $urandom;
      if (patt) x.data[31:0] = {8'(ln), 8'(b), 16'(nb)};
      x.last = (b == nb - 1);
      x.keep = (x.last && $urandom_range(1)) ? ((64'(1) << $urandom_range(63, 1)) - 64'(1)) : '1;
      x.user = user;
      lane_q[ln].push_back(x);
    end
  endtask

  function automatic int unsigned q_left();
    int unsigned n = 0;
    for (int i = 0; i < L; i++) n += lane_q[i].size();
    return n;
  endfunction

  function automatic bit any_valid();
    for (int i = 0; i < L; i++) if (s_axis_tvalid[i] === 1'b1) return 1'b1;
    return 1'b0;
  endfunction

  task automatic do_reset();
    repeat (2) @(posedge aclk);
    aresetn <= 1'b0;
    repeat (4) @(posedge aclk);
    aresetn <= 1'b1;
    repeat (2) @(posedge aclk);
  endtask

  task automatic wait_drain(input string name);
    int unsigned c = 0;
    int unsigned idle = 0;
    int unsigned lim = 30000 + 80 * q_left();
    forever begin
      @(posedge aclk);
      c++;
      if (q_left() == 0 && !any_valid() && exp_q.size() == 0 && m_axis_tvalid !== 1'b1) idle++; else idle = 0;
      if (idle >= 12) break;
      if (c > lim) begin
        err($sformatf("%s: drain timeout (queued=%0d exp=%0d)", name, q_left(), exp_q.size()));
        break;
      end
    end
    $display("[%0t] %s done: out pkts=%0d beats=%0d errors so far=%0d", $time, name, n_pkts_out, out_beats, errors);
  endtask

  task automatic check_balance(input string name);
    int unsigned mn = 32'hFFFFFFFF, mx = 0;
    for (int i = 0; i < L; i++) begin if (grants[i] < mn) mn = grants[i]; if (grants[i] > mx) mx = grants[i]; end
    $display("[%0t] %s grants per lane: min=%0d max=%0d", $time, name, mn, mx);
  endtask

  string test;
  function automatic bit want(input string n);
    return (test == "all") || (test == n);
  endfunction

  // ---------------------------------------------------------------- tests
  // conc: H-B1/H-B6. All lanes present concurrently, no gaps, ideal output; whole packets, RR order, throughput.
  task automatic t_conc();
    do_reset(); set_ideal();
    for (int ln = 0; ln < L; ln++)
      for (int p = 0; p < 30; p++) push_lane(ln, 1 + $urandom_range(7), 16'($urandom), 1'b1);
    bubble_chk = 1'b1; bubbles = 0;
    wait_drain("conc");
    bubble_chk = 1'b0;
    if (bubbles != 0) err($sformatf("H-B1: %0d output bubbles while all lanes present (expected 1 beat/cycle, no gap between packets)", bubbles));
    check_balance("conc");
  endtask

  // fair: saturation, random output ready; the fairness rule is checked on every grant event.
  task automatic t_fair();
    do_reset(); set_profile(2);
    for (int ln = 0; ln < L; ln++)
      for (int p = 0; p < 80; p++) push_lane(ln, 1 + $urandom_range(5), 16'($urandom));
    wait_drain("fair");
    check_balance("fair");
    for (int i = 1; i < L; i++) if (grants[i] != grants[0]) err($sformatf("fair: lane %0d got %0d packets vs lane 0 %0d with equal load", i, grants[i], grants[0]));
  endtask

  // single: H-B5. Single-beat packets back to back from one lane at 1 per cycle (each lane in turn), then all lanes.
  task automatic t_single();
    do_reset(); set_ideal();
    for (int ln = 0; ln < L; ln++) begin
      for (int p = 0; p < 200; p++) push_lane(ln, 1, 16'($urandom));
      single_chk = 1'b1; stalls = 0;
      wait_drain($sformatf("single lane %0d", ln));
      single_chk = 1'b0;
      if (stalls != 0) err($sformatf("H-B5: lane %0d refused %0d presented beats at full output ready (not 1 packet/cycle)", ln, stalls));
    end
    for (int ln = 0; ln < L; ln++)
      for (int p = 0; p < 100; p++) push_lane(ln, 1, 16'($urandom));
    bubble_chk = 1'b1; bubbles = 0;
    wait_drain("single all");
    bubble_chk = 1'b0;
    if (bubbles != 0) err($sformatf("H-B5: %0d output bubbles with all lanes sending single-beat packets", bubbles));
  endtask

  // stall: H-B4. Output held; lane L-1 is presenting (grant frozen) when higher priority lanes raise tvalid.
  task automatic t_stall();
    do_reset(); set_ideal();
    for (int rep = 0; rep < 3; rep++) begin
      out_hold = 1'b1;
      if (L > 1) begin
        // single-beat packets fill the output slice, the third one is presented and stalled with its grant frozen
        for (int p = 0; p < 3; p++) push_lane(L - 1, 1, 16'(16'hA000 + p));
        push_lane(L - 1, 4, 16'hBEEF);
        repeat (6) @(posedge aclk);
        for (int ln = 0; ln < L - 1; ln++) begin push_lane(ln, 1 + ln, 16'(16'h1000 + ln)); push_lane(ln, 2, 16'(16'h2000 + ln)); end
        repeat (30) @(posedge aclk);
        out_hold = 1'b0;
        wait_drain("stall multi");
      end
      // single lane: long packet stalled mid-packet, then released
      out_hold = 1'b1;
      push_lane(0, 12, 16'h7777);
      repeat (25) @(posedge aclk);
      out_hold = 1'b0;
      wait_drain("stall one");
    end
  endtask

  // rand: H-B3/H-B2/H-B6. Random tvalid gaps inside packets, random output tready, packets of 1..40 beats.
  task automatic t_rand(input int unsigned npkts);
    do_reset();
    for (int pf = 0; pf < 3; pf++) begin
      set_profile(pf);
      for (int ln = 0; ln < L; ln++)
        for (int p = 0; p < npkts / 3 / L; p++) begin
          int unsigned r = $urandom_range(9);
          push_lane(ln, (r < 3) ? 1 : 1 + $urandom_range(39), (r == 0) ? 16'hFFFF : (r == 1) ? 16'h0000 : 16'($urandom));
        end
      wait_drain($sformatf("rand profile %0d", pf));
      check_balance("rand");
    end
  endtask

  // rstmid (extra): reset in the middle of traffic; everything in flight is discarded, then clean traffic.
  task automatic t_rstmid();
    do_reset(); set_profile(0);
    for (int r = 0; r < 3; r++) begin
      for (int ln = 0; ln < L; ln++) for (int p = 0; p < 20; p++) push_lane(ln, 1 + $urandom_range(39), 16'($urandom));
      repeat ($urandom_range(300, 60)) @(posedge aclk);
      aresetn <= 1'b0;
      for (int ln = 0; ln < L; ln++) lane_q[ln].delete();
      repeat (3) @(posedge aclk);
      aresetn <= 1'b1;
      repeat (3) @(posedge aclk);
      for (int ln = 0; ln < L; ln++) for (int p = 0; p < 20; p++) push_lane(ln, 1 + $urandom_range(9), 16'($urandom));
      wait_drain("rstmid");
    end
  endtask

  int unsigned npkts;
  int unsigned timeout_us;
  int unsigned seed_arg;
  initial begin
    if (!$value$plusargs("test=%s", test)) test = "all";
    if (!$value$plusargs("npkts=%d", npkts)) npkts = 6000;
    if (!$value$plusargs("timeout_us=%d", timeout_us)) timeout_us = 200000;
    if (!$value$plusargs("seed=%d", seed_arg)) seed_arg = 0;
    $display("tb_dpa_tx_arbiter: L=%0d test=%s npkts=%0d seed=%0d", L, test, npkts, seed_arg);
    set_ideal();
    bubble_chk = 1'b0; single_chk = 1'b0; bubbles = 0; stalls = 0;
    repeat (3) @(posedge aclk);
    if (want("conc"))   t_conc();
    if (want("fair"))   t_fair();
    if (want("single")) t_single();
    if (want("stall"))  t_stall();
    if (want("rand"))   t_rand(npkts);
    if (want("rstmid")) t_rstmid();
    repeat (20) @(posedge aclk);
    $display("coverage cg_arb=%0.1f%%", cga.get_inst_coverage());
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
