`timescale 1ns/1ps
// T1: self-checking testbench for dpa_rx_router (uarch_lane.md section 2, hooks H-A1..H-A7; spec F2 F3 F4 I9 D13).
// Written from the spec only. Port arrays are assumed UNPACKED ([N_LANES] after the name, as in the uarch tables);
// compile with +define+TB_PACKED_PORTS if the RTL declares them packed ([N_LANES-1:0]).
//
// Reference model (input side, independent of the DUT): per accepted first beat the TB picks lane = RR counter, builds the
// expected st_metadata from the observed first beat + tuser_size, and queues the packet in that lane's expected queue.
// Output monitors compare every lane beat, every metadata pulse, the global packet order (HOL / no skip) and the
// pulse timing (exactly one pulse, in the first-beat handshake cycle).
//
// Plusargs: +test=<all|rst|sizes|thru|hol|wrap|rand|rstmid>  +npkts=<N, rand test, default 10000>  +seed=<n>
//           +timeout_us=<n>
// Parameters: L (lanes), MD_DEPTH (modelled lane metadata FIFO depth), MAX_INFLIGHT (beats the router may hold: 2 skid regs).

`ifdef TB_PACKED_PORTS
  `define LANE_BIT(n)    logic [L-1:0] n
  `define LANE_VEC(w, n) logic [L-1:0][w-1:0] n
  `define LANE_MD(n)     metadata_pkg::st_metadata [L-1:0] n
`else
  `define LANE_BIT(n)    logic n [L]
  `define LANE_VEC(w, n) logic [w-1:0] n [L]
  `define LANE_MD(n)     metadata_pkg::st_metadata n [L]
`endif

module tb_dpa_rx_router;
  import metadata_pkg::*;

  parameter int L            = 2;
  parameter int MD_DEPTH     = 4;
  parameter int MAX_INFLIGHT = 2;      // ASSUMED: input skid (o + k) is the only storage
  parameter bit [1:0] TARGET_CACHE = 2'b01;

  localparam int DW = 512;
  localparam int KW = 64;

  // ---------------------------------------------------------------- clock / DUT signals
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;

  logic            s_axis_tvalid = 1'b0;
  logic [DW-1:0]   s_axis_tdata  = '0;
  logic [KW-1:0]   s_axis_tkeep  = '0;
  logic            s_axis_tlast  = 1'b0;
  logic [15:0]     s_axis_tuser_size = '0;
  logic            s_axis_tready;
  `LANE_BIT(lane_rst_done);
  `LANE_BIT(m_axis_tvalid);
  `LANE_VEC(DW, m_axis_tdata);
  `LANE_VEC(KW, m_axis_tkeep);
  `LANE_BIT(m_axis_tlast);
  `LANE_BIT(m_axis_tready);
  `LANE_MD(m_metadata);
  `LANE_BIT(m_metadata_valid);
  `LANE_BIT(m_metadata_ready);

  dpa_rx_router #(.N_LANES(L)) dut_inst (
    .aclk(aclk), .aresetn(aresetn),
    .s_axis_tvalid(s_axis_tvalid), .s_axis_tdata(s_axis_tdata), .s_axis_tkeep(s_axis_tkeep),
    .s_axis_tlast(s_axis_tlast), .s_axis_tuser_size(s_axis_tuser_size), .s_axis_tready(s_axis_tready),
    .lane_rst_done(lane_rst_done),
    .m_axis_tvalid(m_axis_tvalid), .m_axis_tdata(m_axis_tdata), .m_axis_tkeep(m_axis_tkeep),
    .m_axis_tlast(m_axis_tlast), .m_axis_tready(m_axis_tready),
    .m_metadata(m_metadata), .m_metadata_valid(m_metadata_valid), .m_metadata_ready(m_metadata_ready)
  );

  // ---------------------------------------------------------------- bookkeeping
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

  class pkt_c;
    int unsigned     seq;
    int              lane;
    int unsigned     size;
    st_metadata      md;
    logic [DW-1:0]   data[$];
    logic [KW-1:0]   keep[$];
    bit              lasts[$];
  endclass

  beat_t in_q[$];

  // knobs (set by the tests)
  int unsigned p_lane   [L];     // lane tready probability (percent)
  int unsigned p_burst  [L];     // per-mille low-burst start
  int unsigned p_md_drain;       // percent: modelled metadata FIFO drains one entry per cycle
  int unsigned p_gap;            // percent: input gap before a beat
  int unsigned gap_max;
  logic [L-1:0] lane_hold;       // force lane data tready low
  logic [L-1:0] md_drain_off;    // metadata FIFO never drains
  bit           thru_chk;
  bit           live_chk;

  task automatic set_ideal();
    for (int i = 0; i < L; i++) begin p_lane[i] = 100; p_burst[i] = 0; end
    p_md_drain = 100; p_gap = 0; gap_max = 1;
    lane_hold = '0; md_drain_off = '0;
  endtask

  task automatic set_profile(input int pf);
    for (int i = 0; i < L; i++) begin
      case (pf)
        0: begin p_lane[i] = 60 + 10 * (i % 4); p_burst[i] = 4;  end
        1: begin p_lane[i] = 25 + 15 * (i % 3); p_burst[i] = 15; end
        default: begin p_lane[i] = 95; p_burst[i] = 2; end
      endcase
    end
    case (pf)
      0: begin p_md_drain = 70; p_gap = 20; gap_max = 5;  end
      1: begin p_md_drain = 20; p_gap = 50; gap_max = 8;  end
      default: begin p_md_drain = 95; p_gap = 5; gap_max = 3; end
    endcase
    lane_hold = '0; md_drain_off = '0;
  endtask

  // ---------------------------------------------------------------- lane ready generators and metadata FIFO model
  int md_cnt [L];
  generate
    for (genvar i = 0; i < L; i++) begin : gen_lane
      logic rdy_w;
      dpa_tb_bp lane_bp_inst (
        .clk(aclk), .p_ready(p_lane[i]), .p_burst(p_burst[i]), .burst_len_max(32'd40),
        .force_low(lane_hold[i]), .ready(rdy_w));
      assign m_axis_tready[i] = rdy_w;

      logic md_rdy_q = 1'b0;
      assign m_metadata_ready[i] = md_rdy_q;
      always @(posedge aclk) begin : md_model
        int n;
        int d;
        if (!aresetn || lane_rst_done[i] !== 1'b1) begin
          md_cnt[i] = 0;
          md_rdy_q <= 1'b0;                       // wr_rst_busy
        end else begin
          d = (!md_drain_off[i] && md_cnt[i] > 0 && ($urandom_range(99) < p_md_drain)) ? 1 : 0;
          n = md_cnt[i] + ((m_metadata_valid[i] === 1'b1) ? 1 : 0) - d;
          if (n > MD_DEPTH) err($sformatf("lane %0d: metadata pulse while metadata FIFO full", i));
          md_cnt[i] = n;
          md_rdy_q <= (n < MD_DEPTH);              // registered !full: already includes this cycle's write
        end
      end

      // H-A5: AXI-Stream stability on every lane output
      a_lane_stable: assert property (@(posedge aclk) disable iff (!aresetn)
        (m_axis_tvalid[i] && !m_axis_tready[i]) |=>
          (m_axis_tvalid[i] && $stable(m_axis_tdata[i]) && $stable(m_axis_tkeep[i]) && $stable(m_axis_tlast[i])))
        else err($sformatf("lane %0d: tvalid/data/keep/last not stable while !tready", i));
    end
  endgenerate

  // ---------------------------------------------------------------- input driver
  int unsigned gap_cnt = 0;
  always @(posedge aclk) begin : drv
    beat_t b;
    if (!aresetn) begin
      s_axis_tvalid <= 1'b0;
      gap_cnt = 0;
    end else if (!s_axis_tvalid || s_axis_tready === 1'b1) begin
      if (gap_cnt > 0) begin
        gap_cnt--;
        s_axis_tvalid <= 1'b0;
        s_axis_tdata  <= {16{$urandom}};
        s_axis_tuser_size <= 16'($urandom);
      end else if (in_q.size() > 0) begin
        b = in_q.pop_front();
        s_axis_tvalid <= 1'b1;
        s_axis_tdata  <= b.data;
        s_axis_tkeep  <= b.keep;
        s_axis_tlast  <= b.last;
        s_axis_tuser_size <= b.user;
        if ($urandom_range(99) < p_gap) gap_cnt = $urandom_range(gap_max, 1);
      end else begin
        s_axis_tvalid <= 1'b0;
        s_axis_tdata  <= {16{$urandom}};
        s_axis_tuser_size <= 16'($urandom);
      end
    end
  end

  // ---------------------------------------------------------------- reference model + scoreboard
  pkt_c        q_exp [L][$];
  pkt_c        cur_in;
  int          out_beat [L];
  logic [7:0]  idx_m [L];
  int          rr_m;
  bit          in_first;
  int unsigned n_pkts_in, n_pkts_out, next_out_seq;
  int          n_in_beats, n_out_beats;
  int unsigned lane_pkts [L];
  int unsigned thru_stalls, thru_beats;
  bit          started;
  bit          rst_ok_m, done_all;
  int          live_cnt;
  bit          live_seen;

  function automatic bit all_done();
    for (int i = 0; i < L; i++) if (lane_rst_done[i] !== 1'b1) return 1'b0;
    return 1'b1;
  endfunction

  function automatic st_metadata exp_md(input logic [DW-1:0] d, input logic [15:0] sz, input logic [7:0] idx);
    st_metadata m;
    m.ip   = {d[8*26 +: 8], d[8*27 +: 8], d[8*28 +: 8], d[8*29 +: 8]};                         // IPv4 src, bytes 26..29
    m.mac  = {d[8*6 +: 8], d[8*7 +: 8], d[8*8 +: 8], d[8*9 +: 8], d[8*10 +: 8], d[8*11 +: 8]}; // eth src, bytes 6..11
    m.opcode = WRITE;
    m.index  = idx;
    m.target_address = '0;
    m.payload_size = (sz >= 16'd42) ? 22'(sz - 16'd42) : 22'd0;
    m.header_size  = (sz >= 16'd42) ? 16'd42 : sz;
    m.target_cache = TARGET_CACHE;
    m.target_core  = 2'b00;
    return m;
  endfunction

  covergroup cg_in with function sample(int unsigned sz, int ln, bit [7:0] idx);
    cp_size: coverpoint sz {
      bins s0 = {0}; bins s1 = {1}; bins lt42 = {[2:41]}; bins s42 = {42}; bins s43 = {43};
      bins mid = {[44:63]}; bins s64 = {64}; bins s65 = {65}; bins big = {[66:1499]};
      bins s1500 = {1500}; bins huge = {[1501:65535]};
    }
    cp_lane: coverpoint ln { bins lane[] = {[0:L-1]}; }
    cp_idx:  coverpoint idx { bins zero = {0}; bins max = {255}; bins other = {[1:254]}; }
    x_size_lane: cross cp_size, cp_lane;
  endgroup
  cg_in cg = new();

  covergroup cg_bp @(posedge aclk iff (aresetn && s_axis_tvalid));
    cp_in_ready: coverpoint s_axis_tready { bins low = {0}; bins high = {1}; }
    cp_gap: coverpoint (in_q.size() == 0) { bins last_beat = {1}; bins more = {0}; }
  endgroup
  cg_bp cgb = new();

  always @(posedge aclk) begin : scoreboard
    int nf;
    int n_b;
    pkt_c p;
    bit fire_i;
    bit exp_pulse;
    done_all = all_done();
    rst_ok_m <= aresetn & done_all;
    if (!aresetn) begin
      for (int i = 0; i < L; i++) begin q_exp[i].delete(); out_beat[i] = 0; idx_m[i] = 8'd0; lane_pkts[i] = 0; end
      rr_m = 0; in_first = 1'b1; n_pkts_in = 0; n_pkts_out = 0; next_out_seq = 0;
      n_in_beats = 0; n_out_beats = 0; cur_in = null; started = 1'b0;
      live_cnt = 0; live_seen = 1'b0;
    end else begin
      // H-A1: tready low until all lane resets are released (+1 cycle)
      if (s_axis_tready === 1'b1 && !rst_ok_m) err("H-A1: s_axis_tready high before all lane_rst_done (+1 cycle)");
      if ($isunknown(s_axis_tready)) err("s_axis_tready is X/Z");
      if (live_chk) begin
        if (rst_ok_m && !live_seen) begin
          live_cnt++;
          if (s_axis_tready === 1'b1) live_seen = 1'b1;
          else if (live_cnt > 3) begin err("H-A1: s_axis_tready did not rise after lane resets released"); live_seen = 1'b1; end
        end
      end
      // ---- input side
      if (thru_chk && started && s_axis_tvalid && s_axis_tready !== 1'b1) thru_stalls++;
      if (s_axis_tvalid && s_axis_tready === 1'b1) begin
        started = 1'b1;
        if (thru_chk) thru_beats++;
        if (in_first) begin
          p = new();
          p.seq = n_pkts_in++;
          p.lane = rr_m;
          p.size = s_axis_tuser_size;
          p.md = exp_md(s_axis_tdata, s_axis_tuser_size, idx_m[rr_m]);
          cg.sample(s_axis_tuser_size, rr_m, idx_m[rr_m]);
          idx_m[rr_m] = idx_m[rr_m] + 8'd1;
          lane_pkts[rr_m]++;
          q_exp[rr_m].push_back(p);
          rr_m = (rr_m == L - 1) ? 0 : rr_m + 1;
          cur_in = p;
        end
        cur_in.data.push_back(s_axis_tdata);
        cur_in.keep.push_back(s_axis_tkeep);
        cur_in.lasts.push_back(s_axis_tlast);
        in_first = s_axis_tlast;
        n_in_beats++;
      end
      // ---- output side
      nf = 0;
      for (int i = 0; i < L; i++) begin
        if (m_axis_tvalid[i] === 1'b1) nf++;
        if ($isunknown(m_axis_tvalid[i]) || $isunknown(m_metadata_valid[i])) err($sformatf("lane %0d: valid X/Z", i));
        n_b = out_beat[i];
        fire_i = (m_axis_tvalid[i] === 1'b1) && (m_axis_tready[i] === 1'b1);
        exp_pulse = fire_i && (n_b == 0);
        // H-A4: a first beat is never presented without metadata_ready
        if (m_axis_tvalid[i] === 1'b1 && n_b == 0 && m_metadata_ready[i] !== 1'b1)
          err($sformatf("H-A4: lane %0d first beat valid while metadata_ready low", i));
        if (m_metadata_valid[i] === 1'b1 && m_metadata_ready[i] !== 1'b1)
          err($sformatf("lane %0d: metadata_valid while metadata_ready low", i));
        if (m_metadata_valid[i] !== exp_pulse)
          err($sformatf("H-A2: lane %0d metadata_valid=%b expected %b (valid=%b ready=%b beat=%0d)", i,
                        m_metadata_valid[i], exp_pulse, m_axis_tvalid[i], m_axis_tready[i], n_b));
        if (fire_i) begin
          n_out_beats++;
          if (q_exp[i].size() == 0) begin
            err($sformatf("lane %0d: unexpected output beat (no packet expected)", i));
          end else begin
            p = q_exp[i][0];
            if (n_b >= p.data.size()) begin
              err($sformatf("lane %0d: output beat %0d of pkt %0d not yet accepted at the input", i, n_b, p.seq));
            end else begin
              if (m_axis_tdata[i] !== p.data[n_b])
                err($sformatf("lane %0d pkt %0d beat %0d: tdata mismatch exp=%h act=%h", i, p.seq, n_b, p.data[n_b], m_axis_tdata[i]));
              if (m_axis_tkeep[i] !== p.keep[n_b])
                err($sformatf("lane %0d pkt %0d beat %0d: tkeep mismatch exp=%h act=%h", i, p.seq, n_b, p.keep[n_b], m_axis_tkeep[i]));
              if (m_axis_tlast[i] !== p.lasts[n_b])
                err($sformatf("lane %0d pkt %0d beat %0d: tlast mismatch exp=%b act=%b", i, p.seq, n_b, p.lasts[n_b], m_axis_tlast[i]));
            end
            if (n_b == 0) begin
              if (p.seq != next_out_seq)
                err($sformatf("H-A2/H-A4: lane %0d delivered pkt %0d but pkt %0d is next in order (skip/bypass)", i, p.seq, next_out_seq));
              next_out_seq = p.seq + 1;
            end
            if (m_metadata_valid[i] === 1'b1 && m_metadata[i] !== p.md) begin
              err($sformatf("H-A3 lane %0d pkt %0d (size %0d) metadata mismatch:", i, p.seq, p.size));
              err($sformatf("   exp ip=%h mac=%h op=%h idx=%0d ta=%h pay=%0d hdr=%0d tc=%b tcore=%b", p.md.ip, p.md.mac, p.md.opcode,
                            p.md.index, p.md.target_address, p.md.payload_size, p.md.header_size, p.md.target_cache, p.md.target_core));
              err($sformatf("   act ip=%h mac=%h op=%h idx=%0d ta=%h pay=%0d hdr=%0d tc=%b tcore=%b", m_metadata[i].ip, m_metadata[i].mac,
                            m_metadata[i].opcode, m_metadata[i].index, m_metadata[i].target_address, m_metadata[i].payload_size,
                            m_metadata[i].header_size, m_metadata[i].target_cache, m_metadata[i].target_core));
            end
            if (m_axis_tlast[i] === 1'b1) begin
              void'(q_exp[i].pop_front());
              out_beat[i] = 0;
              n_pkts_out++;
            end else begin
              out_beat[i] = n_b + 1;
            end
          end
        end
      end
      if (nf > 1) err("more than one lane has tvalid in the same cycle");
      if (n_in_beats - n_out_beats > MAX_INFLIGHT)
        err($sformatf("router holds %0d beats (> %0d): tready not back-pressuring / HOL violated", n_in_beats - n_out_beats, MAX_INFLIGHT));
      if (n_in_beats < n_out_beats) err("more beats out than in");
    end
  end

  // ---------------------------------------------------------------- sequencing helpers
  task automatic push_pkt(input int unsigned len, input int unsigned size_val, input int pattern);
    int nb;
    int rem;
    beat_t x;
    nb = (len + 63) / 64;
    if (nb < 1) nb = 1;
    for (int b = 0; b < nb; b++) begin
      for (int w = 0; w < 16; w++) x.data[32*w +: 32] = $urandom;
      if (pattern == 1 && b == 0) for (int k = 0; k < 64; k++) x.data[8*k +: 8] = 8'hA0 + 8'(k);   // H-A7 distinct bytes
      x.last = (b == nb - 1);
      if (x.last) begin
        rem = (len == 0) ? 1 : (len - 64 * (nb - 1));
        x.keep = (rem >= 64) ? '1 : ((64'(1) << rem) - 64'(1));
      end else x.keep = '1;
      x.user = (b == 0) ? size_val[15:0] : 16'($urandom);   // only the first beat is specified
      in_q.push_back(x);
    end
  endtask

  function automatic int unsigned rand_len();
    int unsigned r = $urandom_range(99);
    if (r < 10)      return $urandom_range(64, 1);
    else if (r < 55) return $urandom_range(200, 1);
    else if (r < 85) return $urandom_range(1500, 1);
    else             return $urandom_range(9000, 1);
  endfunction

  task automatic do_reset(input bit stagger);
    int rel [L];
    repeat (2) @(posedge aclk);
    aresetn <= 1'b0;
    for (int i = 0; i < L; i++) lane_rst_done[i] <= 1'b0;
    repeat (5) @(posedge aclk);
    aresetn <= 1'b1;
    if (!stagger) begin
      repeat (2) @(posedge aclk);
      for (int i = 0; i < L; i++) lane_rst_done[i] <= 1'b1;
    end else begin
      for (int i = 0; i < L; i++) rel[i] = $urandom_range(30, 1);
      if (L > 1) rel[$urandom_range(L - 1)] = 31;     // one lane clearly last
      for (int c = 1; c <= 32; c++) begin
        @(posedge aclk);
        for (int i = 0; i < L; i++) if (c == rel[i]) lane_rst_done[i] <= 1'b1;
      end
    end
  endtask

  function automatic int unsigned exp_left();
    int unsigned n = 0;
    for (int i = 0; i < L; i++) n += q_exp[i].size();
    return n;
  endfunction

  task automatic wait_drain(input string name);
    int unsigned c = 0;
    int unsigned lim = 30000 + 60 * in_q.size();
    int unsigned idle = 0;
    forever begin
      @(posedge aclk);
      c++;
      if (in_q.size() == 0 && !s_axis_tvalid && n_in_beats == n_out_beats && exp_left() == 0) idle++; else idle = 0;
      if (idle >= 12) break;
      if (c > lim) begin
        err($sformatf("%s: drain timeout (in_q=%0d beats in=%0d out=%0d pending pkts=%0d)", name, in_q.size(), n_in_beats, n_out_beats, exp_left()));
        break;
      end
    end
  endtask

  task automatic end_checks(input string name);
    if (n_pkts_in != n_pkts_out) err($sformatf("%s: pkts in %0d != out %0d", name, n_pkts_in, n_pkts_out));
    $display("[%0t] %s done: pkts=%0d beats=%0d errors so far=%0d", $time, name, n_pkts_out, n_out_beats, errors);
  endtask

  string test;
  function automatic bit want(input string n);
    return (test == "all") || (test == n);
  endfunction

  // ---------------------------------------------------------------- tests
  // rst: H-A1. Staggered lane reset release with the input already presenting.
  task automatic t_rst();
    set_ideal();
    for (int i = 0; i < 30; i++) begin
      int unsigned len = rand_len() % 400 + 1;
      push_pkt(len, len, 0);
    end
    live_chk = 1'b1;
    for (int r = 0; r < 3; r++) begin
      do_reset(1'b1);
      wait_drain("rst");
      for (int i = 0; i < 12; i++) begin
        int unsigned len = rand_len() % 300 + 1;
        push_pkt(len, len, 0);
      end
    end
    live_chk = 1'b0;
    do_reset(1'b0);
    wait_drain("rst");
    end_checks("rst");
  endtask

  // sizes: H-A3, H-A7, H-A6 sizes of the uarch list, ideal and random back-pressure, two passes each (pattern bytes / random bytes).
  task automatic t_sizes();
    int unsigned sz [] = '{0, 1, 2, 41, 42, 43, 44, 63, 64, 65, 66, 127, 128, 129, 1500, 9000, 65535};
    for (int pass = 0; pass < 3; pass++) begin
      do_reset(1'b0);
      if (pass == 0) set_ideal(); else set_profile(pass - 1);
      for (int k = 0; k < sz.size(); k++) begin
        push_pkt(sz[k], sz[k], (pass == 0 || k % 2) ? 1 : 0);
        // a short packet between each, plus a size-0 tuser with a longer real packet (router must not drop)
        push_pkt(1 + $urandom_range(150), 1 + $urandom_range(150), 0);
      end
      wait_drain($sformatf("sizes pass %0d", pass));
      end_checks("sizes");
    end
  endtask

  // thru: H-A6, 1 beat/cycle sustained, back-to-back single-beat packets 1 packet/cycle.
  task automatic t_thru();
    do_reset(1'b0);
    set_ideal();
    for (int i = 0; i < 64; i++) push_pkt(1 + $urandom_range(64), 43 + $urandom_range(20), 0);       // single beat
    for (int i = 0; i < 100; i++) push_pkt($urandom_range(20 * 64, 1), 43 + $urandom_range(1000), 0);
    thru_stalls = 0; thru_beats = 0; thru_chk = 1'b1;
    wait_drain("thru");
    thru_chk = 1'b0;
    if (thru_stalls != 0) err($sformatf("H-A6: s_axis_tready low %0d cycles while valid with all lanes ready (not 1 beat/cycle)", thru_stalls));
    end_checks("thru");
  endtask

  // hol: H-A4. Lane v blocked by data tready (a) or by metadata_ready (b): router stalls, no skip, other lanes unused.
  task automatic t_hol();
    for (int mode = 0; mode < 2; mode++) begin
      for (int v = 0; v < L; v++) begin
        int unsigned npk = (MD_DEPTH + 3) * L + 4;
        int unsigned exp_out = (mode == 0) ? v : (MD_DEPTH * L + v);
        do_reset(1'b0);
        set_ideal();
        if (mode == 0) lane_hold[v] = 1'b1; else md_drain_off[v] = 1'b1;
        for (int i = 0; i < npk; i++) push_pkt(1 + $urandom_range(190), 0, 0);
        repeat (400) @(posedge aclk);
        if (n_pkts_out != exp_out)
          err($sformatf("H-A4 mode %0d lane %0d blocked: %0d packets delivered, expected exactly %0d (no skip, no bypass)", mode, v, n_pkts_out, exp_out));
        if (n_pkts_in > exp_out + MAX_INFLIGHT + 1)
          err($sformatf("H-A4: router accepted %0d packets while head-of-line lane %0d is blocked", n_pkts_in, v));
        lane_hold = '0; md_drain_off = '0;
        wait_drain("hol");
        end_checks("hol");
      end
    end
  endtask

  // wrap: index counter wraps at 256 per lane.
  task automatic t_wrap();
    do_reset(1'b0);
    set_profile(2);
    for (int i = 0; i < 260 * L + 8; i++) push_pkt(43 + $urandom_range(150), 43 + $urandom_range(150), 0);
    wait_drain("wrap");
    for (int i = 0; i < L; i++) if (lane_pkts[i] < 257) err($sformatf("wrap: lane %0d only %0d packets, index never wrapped", i, lane_pkts[i]));
    end_checks("wrap");
  endtask

  // rand: 10k random packets, three back-pressure profiles, random gaps, lengths 1..9000.
  task automatic t_rand(input int unsigned npkts);
    do_reset(1'b1);
    for (int pf = 0; pf < 3; pf++) begin
      set_profile(pf);
      for (int i = 0; i < npkts / 3; i++) begin
        int unsigned len = rand_len();
        push_pkt(len, (($urandom_range(19) == 0) ? $urandom_range(65535) : len), 0);
      end
      wait_drain($sformatf("rand profile %0d", pf));
      end_checks("rand");
    end
  endtask

  // rstmid (extra): aresetn pulsed in the middle of traffic, then clean traffic.
  task automatic t_rstmid();
    do_reset(1'b0);
    set_profile(0);
    for (int r = 0; r < 3; r++) begin
      for (int i = 0; i < 40; i++) push_pkt(100 + $urandom_range(3000), 0, 0);
      repeat ($urandom_range(700, 150)) @(posedge aclk);
      aresetn <= 1'b0;
      in_q.delete();
      repeat (3) @(posedge aclk);
      aresetn <= 1'b1;
      repeat (3) @(posedge aclk);
      for (int i = 0; i < 40; i++) push_pkt(rand_len() % 1000 + 1, 0, 0);
      wait_drain("rstmid");
      end_checks("rstmid");
    end
  endtask

  // ---------------------------------------------------------------- main
  int unsigned npkts;
  int unsigned timeout_us;
  int unsigned seed_arg;
  initial begin
    if (!$value$plusargs("test=%s", test)) test = "all";
    if (!$value$plusargs("npkts=%d", npkts)) npkts = 10000;
    if (!$value$plusargs("timeout_us=%d", timeout_us)) timeout_us = 200000;
    if (!$value$plusargs("seed=%d", seed_arg)) seed_arg = 0;
    $display("tb_dpa_rx_router: L=%0d MD_DEPTH=%0d test=%s npkts=%0d seed=%0d", L, MD_DEPTH, test, npkts, seed_arg);
    set_ideal();
    thru_chk = 1'b0; live_chk = 1'b0;
    for (int i = 0; i < L; i++) lane_rst_done[i] = 1'b0;
    repeat (3) @(posedge aclk);
    if (want("rst"))    t_rst();
    if (want("sizes"))  t_sizes();
    if (want("thru"))   t_thru();
    if (want("hol"))    t_hol();
    if (want("wrap"))   t_wrap();
    if (want("rand"))   t_rand(npkts);
    if (want("rstmid")) t_rstmid();
    repeat (20) @(posedge aclk);
    $display("coverage cg_in=%0.1f%% cg_bp=%0.1f%%", cg.get_inst_coverage(), cgb.get_inst_coverage());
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
