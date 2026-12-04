// tb_packet_reader: self-checking testbench T3 for packet_reader (uarch_pw_pr.md §2, §7 T3.1-T3.21).
// Written from the micro-architecture document, not from the RTL.
//
// DUT environment: packet_reader + kvs_dma_axi (real kvs_dma) + AXI slave memory model for the packet buffers
// (dma/tb/kvs_dma_axi_slave.sv, optional cache-like read serialisation / hit-miss latency) + pr_desc_mem
// (behavioural TX ring memory, MAX_W_TRANS = 1 write behaviour, second write master, latency knobs).
//
// The testbench plays the CE: it writes the packet buffer first, then the descriptor ({addr}, then the tag
// word last) and keeps a shadow of the ring. The reference model is built from the shadow:
//   - commands:  one per VALID good entry, in ring order, bad entries skipped (len 0, addr % L != 0, addr[31] = 0)
//   - TX stream: beats / tkeep / tlast / tuser_size / bytes of the entry, in command order
//   - status:    one per command, tag 0, OKAY unless an R error was injected on a beat of that packet
//   - desc AR:   start == fetch pointer, n <= min(FETCH_BURST, free, to ring end), >= POLL_BACKOFF cycles after a
//                not-VALID beat, restart at the not-VALID entry
//   - write-back: ring order, FREE for good, INVALID for bad/errored, addr/len unchanged, never BUSY, only after
//                the packet's status
//   - dbg_pkt_cnt / dbg_inv_cnt / dbg_err_cnt at quiescence
// T3.20 (burst read through the real axi_mux + rtl_bram) is deferred to the lane testbench.
//
// Plusargs: +test=<all|full|t1..t21|rand>  +seed=N  +timeout_cycles=N  +knobs=0|1 (0: easy, 1: random latencies)
//           +perf_n=N  +perf_strict  +perf_hit_lat=N +perf_miss_lat=N  +n_rand=N  +verbose
`timescale 1ns/1ps

module tb_packet_reader;
  import desc_pkg::*;

  // ---------------------------------------------------------------------------------------------------------
  // Parameters (override with -g in run_tb.sh)
  // ---------------------------------------------------------------------------------------------------------
  parameter int unsigned MAX_INFLIGHT      = 32;
  parameter int unsigned FETCH_BURST       = 8;
  parameter int unsigned CACHE_LINE_BYTES  = 64;
  parameter int unsigned POLL_BACKOFF      = 64;
  parameter int unsigned RING_BASE         = 'hC00;
  parameter int unsigned MAX_BURST         = CACHE_LINE_BYTES / 64;      // kvs_dma (1 at L = 64, 2 at L = 128)
  parameter int unsigned RD_CMD_Q_DEPTH    = (MAX_INFLIGHT < 32) ? 32 : MAX_INFLIGHT;
  parameter int unsigned STS_DEPTH         = 2 * RD_CMD_Q_DEPTH;
  parameter int unsigned RD_FIFO_DEPTH     = 64;

  localparam int unsigned NDESC     = desc_pkg::NUM_TX_DESC;            // 128
  localparam int unsigned RING_END  = RING_BASE + NDESC * 8;
  localparam logic [15:0] TAG_INVALID = INVALID;
  localparam logic [15:0] TAG_FREE    = FREE;
  localparam logic [15:0] TAG_VALID   = VALID;
  localparam logic [15:0] TAG_BUSY    = BUSY;

  // ---------------------------------------------------------------------------------------------------------
  // Clock, reset, bookkeeping
  // ---------------------------------------------------------------------------------------------------------
  logic clk = 1'b0;
  always #2 clk = ~clk;
  logic pr_rstn = 1'b0;
  logic kd_rstn = 1'b0;

  longint cyc = 0;
  always @(posedge clk) cyc <= cyc + 1;

  int errors = 0;
  int mut = 0;   // +mut=N: deliberately wrong reference (checker self-test)
  int seed_v = 1;
  bit verbose = 1'b0;
  string test_sel = "all";
  int tests_run = 0;

  function automatic void err_f(string s);
    errors++;
    if (errors <= 60) $display("[%0t] ERROR: %s", $time, s);
  endfunction

  // ---------------------------------------------------------------------------------------------------------
  // Signals
  // ---------------------------------------------------------------------------------------------------------
  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(64),  .AXI_ID_WIDTH(3), .AXI_USER_WIDTH(1)) desc_if ();
  AXI_BUS #(.AXI_ADDR_WIDTH(kvs_pkg::MEM_ADDR_WIDTH), .AXI_DATA_WIDTH(512), .AXI_ID_WIDTH(3), .AXI_USER_WIDTH(1)) pm_if ();

  // packet_reader <-> kvs_dma_axi
  logic         pr_cmd_valid, pr_cmd_ready;
  logic [79:0]  pr_cmd_data;
  logic         pr_sts_valid, pr_sts_ready;
  logic [7:0]   pr_sts_data;
  logic         pr_mm_valid, pr_mm_ready, pr_mm_last;
  logic [511:0] pr_mm_data;
  logic [63:0]  pr_mm_keep;

  // kvs_dma_axi side
  logic         kd_cmd_valid, kd_cmd_ready;
  logic [79:0]  kd_cmd_data;
  logic         kd_sts_valid, kd_sts_ready;
  logic [7:0]   kd_sts_data;
  logic         kd_mm_valid, kd_mm_ready, kd_mm_last;
  logic [511:0] kd_mm_data;
  logic [63:0]  kd_mm_keep;

  // TX
  logic         tx_valid, tx_ready, tx_last;
  logic [511:0] tx_data;
  logic [63:0]  tx_keep;
  logic [15:0]  tx_size;
  logic [31:0]  dbg_pkt_cnt, dbg_inv_cnt, dbg_err_cnt;

  // S2MM (only T3.16)
  logic         s2_cmd_valid = 1'b0, s2_cmd_ready;
  logic [79:0]  s2_cmd_data  = '0;
  logic         s2_valid = 1'b0, s2_ready, s2_last = 1'b0;
  logic [511:0] s2_data = '0;
  logic [63:0]  s2_keep = '0;
  logic         s2_sts_valid, s2_sts_ready = 1'b1;
  logic [7:0]   s2_sts_data;

  // T3.16 mode: TB drives the MM2S command / data channel, the packet_reader is held in reset
  bit t316 = 1'b0;
  logic         t_cmd_valid = 1'b0;
  logic [79:0]  t_cmd_data  = '0;
  logic         t_mm_ready  = 1'b1;
  assign kd_cmd_valid = t316 ? t_cmd_valid : pr_cmd_valid;
  assign kd_cmd_data  = t316 ? t_cmd_data  : pr_cmd_data;
  assign pr_cmd_ready = t316 ? 1'b0 : kd_cmd_ready;
  assign pr_mm_valid  = t316 ? 1'b0 : kd_mm_valid;
  assign pr_mm_data   = kd_mm_data;
  assign pr_mm_keep   = kd_mm_keep;
  assign pr_mm_last   = kd_mm_last;
  assign kd_mm_ready  = t316 ? t_mm_ready : pr_mm_ready;

  // status path with optional delay shim
  bit sts_shim = 1'b0;
  int sts_dly_min = 0, sts_dly_max = 0;
  logic        shim_v = 1'b0;
  logic [7:0]  shim_d = '0;
  typedef struct { longint t; logic [7:0] d; } sts_e_t;
  sts_e_t sts_q [$];
  assign pr_sts_valid = t316 ? 1'b0 : (sts_shim ? shim_v : kd_sts_valid);
  assign pr_sts_data  = sts_shim ? shim_d : kd_sts_data;
  assign kd_sts_ready = (t316 || sts_shim) ? 1'b1 : pr_sts_ready;

  always @(posedge clk) begin : sts_shim_p
    sts_e_t e;
    if (!kd_rstn || !sts_shim) begin
      sts_q.delete(); shim_v <= 1'b0;
    end else begin
      if (kd_sts_valid && kd_sts_ready) begin
        e.t = cyc + longint'($urandom_range(sts_dly_max, sts_dly_min));
        e.d = kd_sts_data;
        sts_q.push_back(e);
      end
      if (!(shim_v && !pr_sts_ready)) begin
        if (sts_q.size() > 0 && sts_q[0].t <= cyc) begin
          shim_v <= 1'b1; shim_d <= sts_q[0].d; void'(sts_q.pop_front());
        end else shim_v <= 1'b0;
      end
    end
  end

  // ---------------------------------------------------------------------------------------------------------
  // DUT
  // ---------------------------------------------------------------------------------------------------------
  packet_reader #(
    .RING_BASE        (RING_BASE),
    .POLL_BACKOFF     (POLL_BACKOFF),
    .MAX_INFLIGHT     (MAX_INFLIGHT),
    .FETCH_BURST      (FETCH_BURST),
    .CACHE_LINE_BYTES (CACHE_LINE_BYTES)
  ) packet_reader_inst (
    .clk                     (clk),
    .rstn                    (pr_rstn),
    .axim_pr_to_desc         (desc_if),
    .m_axis_mm2s_cmd_tvalid  (pr_cmd_valid),
    .m_axis_mm2s_cmd_tdata   (pr_cmd_data),
    .m_axis_mm2s_cmd_tready  (pr_cmd_ready),
    .s_axis_mm2s_sts_tvalid  (pr_sts_valid),
    .s_axis_mm2s_sts_tdata   (pr_sts_data),
    .s_axis_mm2s_sts_tready  (pr_sts_ready),
    .s_axis_mm2s_tvalid      (pr_mm_valid),
    .s_axis_mm2s_tdata       (pr_mm_data),
    .s_axis_mm2s_tkeep       (pr_mm_keep),
    .s_axis_mm2s_tlast       (pr_mm_last),
    .s_axis_mm2s_tready      (pr_mm_ready),
    .m_axis_tx_tvalid        (tx_valid),
    .m_axis_tx_tdata         (tx_data),
    .m_axis_tx_tkeep         (tx_keep),
    .m_axis_tx_tlast         (tx_last),
    .m_axis_tx_tready        (tx_ready),
    .m_axis_tx_tuser_size    (tx_size),
    .dbg_pkt_cnt             (dbg_pkt_cnt),
    .dbg_inv_cnt             (dbg_inv_cnt),
    .dbg_err_cnt             (dbg_err_cnt)
  );

  kvs_dma_axi #(
    .MAX_OUTSTANDING_RD (32),
    .MAX_OUTSTANDING_WR (32),
    .RD_FIFO_DEPTH      (RD_FIFO_DEPTH),
    .MAX_BURST          (MAX_BURST),
    .RD_CMD_Q_DEPTH     (RD_CMD_Q_DEPTH),
    .WR_CMD_Q_DEPTH     (16),
    .STS_DEPTH          (STS_DEPTH),
    .RD_AR_CREDIT       (0)
  ) kvs_dma_axi_inst (
    .axi_clk                (clk),
    .axi_resetn             (kd_rstn),
    .m_axi                  (pm_if),
    .s_axis_mm2s_cmd_tvalid (kd_cmd_valid),
    .s_axis_mm2s_cmd_tdata  (kd_cmd_data),
    .s_axis_mm2s_cmd_tready (kd_cmd_ready),
    .m_axis_mm2s_tvalid     (kd_mm_valid),
    .m_axis_mm2s_tdata      (kd_mm_data),
    .m_axis_mm2s_tkeep      (kd_mm_keep),
    .m_axis_mm2s_tlast      (kd_mm_last),
    .m_axis_mm2s_tready     (kd_mm_ready),
    .m_axis_mm2s_sts_tvalid (kd_sts_valid),
    .m_axis_mm2s_sts_tdata  (kd_sts_data),
    .m_axis_mm2s_sts_tready (kd_sts_ready),
    .s_axis_s2mm_cmd_tvalid (s2_cmd_valid),
    .s_axis_s2mm_cmd_tdata  (s2_cmd_data),
    .s_axis_s2mm_cmd_tready (s2_cmd_ready),
    .s_axis_s2mm_tvalid     (s2_valid),
    .s_axis_s2mm_tdata      (s2_data),
    .s_axis_s2mm_tkeep      (s2_keep),
    .s_axis_s2mm_tlast      (s2_last),
    .s_axis_s2mm_tready     (s2_ready),
    .m_axis_s2mm_sts_tvalid (s2_sts_valid),
    .m_axis_s2mm_sts_tdata  (s2_sts_data),
    .m_axis_s2mm_sts_tready (s2_sts_ready)
  );

  // descriptor memory
  pr_desc_mem desc_mem_inst (.aclk(clk), .aresetn(pr_rstn), .s_axi(desc_if));

  // packet buffer memory (reused kvs_dma_axi_slave), R error injection shim on rresp
  logic         sl_arready, sl_awready, sl_wready, sl_rvalid, sl_rlast, sl_bvalid;
  logic [511:0] sl_rdata;
  logic [1:0]   sl_rresp, sl_bresp;
  logic [1:0]   ovr_resp;
  logic         ovr_en;
  assign pm_if.ar_ready = sl_arready;
  assign pm_if.aw_ready = sl_awready;
  assign pm_if.w_ready  = sl_wready;
  assign pm_if.r_valid  = sl_rvalid;
  assign pm_if.r_last   = sl_rlast;
  assign pm_if.r_data   = sl_rdata;
  assign pm_if.r_resp   = ovr_en ? ovr_resp : sl_rresp;
  assign pm_if.r_id     = '0;
  assign pm_if.r_user   = '0;
  assign pm_if.b_valid  = sl_bvalid;
  assign pm_if.b_resp   = sl_bresp;
  assign pm_if.b_id     = '0;
  assign pm_if.b_user   = '0;

  kvs_dma_axi_slave #(
    .MAX_BURST          (MAX_BURST),
    .MAX_OUTSTANDING_RD (32),
    .MAX_OUTSTANDING_WR (32)
  ) pm_slave_inst (
    .aclk          (clk),
    .aresetn       (kd_rstn),
    .s_axi_araddr  (pm_if.ar_addr),
    .s_axi_arburst (pm_if.ar_burst),
    .s_axi_arcache (pm_if.ar_cache),
    .s_axi_arid    ({1'b0, pm_if.ar_id}),
    .s_axi_arlen   (pm_if.ar_len),
    .s_axi_arprot  (pm_if.ar_prot),
    .s_axi_arsize  (pm_if.ar_size),
    .s_axi_aruser  ({3'b000, pm_if.ar_user}),
    .s_axi_arvalid (pm_if.ar_valid),
    .s_axi_arready (sl_arready),
    .s_axi_rdata   (sl_rdata),
    .s_axi_rresp   (sl_rresp),
    .s_axi_rlast   (sl_rlast),
    .s_axi_rvalid  (sl_rvalid),
    .s_axi_rready  (pm_if.r_ready),
    .s_axi_awaddr  (pm_if.aw_addr),
    .s_axi_awburst (pm_if.aw_burst),
    .s_axi_awcache (pm_if.aw_cache),
    .s_axi_awid    ({1'b0, pm_if.aw_id}),
    .s_axi_awlen   (pm_if.aw_len),
    .s_axi_awprot  (pm_if.aw_prot),
    .s_axi_awsize  (pm_if.aw_size),
    .s_axi_awuser  ({3'b000, pm_if.aw_user}),
    .s_axi_awvalid (pm_if.aw_valid),
    .s_axi_awready (sl_awready),
    .s_axi_wdata   (pm_if.w_data),
    .s_axi_wstrb   (pm_if.w_strb),
    .s_axi_wlast   (pm_if.w_last),
    .s_axi_wvalid  (pm_if.w_valid),
    .s_axi_wready  (sl_wready),
    .s_axi_bresp   (sl_bresp),
    .s_axi_bvalid  (sl_bvalid),
    .s_axi_bready  (pm_if.b_ready)
  );

  // R error injection by beat address (one shot): which address does the beat at the head of R carry
  logic [1:0] err_map [logic [31:0]];
  typedef struct { logic [31:0] addr; int len; } ar_t;
  ar_t pm_ar_q [$];
  int  pm_r_beat = 0;
  longint r_stall_cyc = 0;        // cycles with R valid and rready low (read FIFO full)

  always @(posedge clk) begin : pm_err_shim
    logic [31:0] a;
    if (!kd_rstn) begin
      pm_ar_q.delete(); pm_r_beat = 0; ovr_en <= 1'b0; ovr_resp <= '0;
    end else begin
      if (pm_if.r_valid && pm_if.r_ready) begin
        a = pm_ar_q[0].addr + 64 * pm_r_beat;
        if (err_map.exists(a)) err_map.delete(a);
        if (pm_if.r_last) begin void'(pm_ar_q.pop_front()); pm_r_beat = 0; end
        else pm_r_beat++;
      end
      if (pm_if.r_valid && !pm_if.r_ready) r_stall_cyc++;
      if (pm_if.ar_valid && pm_if.ar_ready) pm_ar_q.push_back('{pm_if.ar_addr, int'(pm_if.ar_len)});
      if (pm_ar_q.size() > 0) begin
        a = pm_ar_q[0].addr + 64 * pm_r_beat;
        ovr_en   <= err_map.exists(a);
        ovr_resp <= err_map.exists(a) ? err_map[a] : 2'b00;
      end else begin
        ovr_en <= 1'b0;
      end
    end
  end

  // cache-like read model: latency by line state, one burst at a time (set cm_en)
  bit cm_en = 1'b0;
  bit cm_all_hit = 1'b0;
  int cm_hit_lat = 5, cm_miss_lat = 105;
  bit cm_lines [longint unsigned];
  always @(negedge clk) begin : cache_model
    longint unsigned ln;
    if (cm_en && pm_if.ar_valid) begin
      ln = longint'(pm_if.ar_addr) / CACHE_LINE_BYTES;
      if (cm_all_hit || cm_lines.exists(ln)) begin
        pm_slave_inst.rd_lat_min = cm_hit_lat; pm_slave_inst.rd_lat_max = cm_hit_lat;
      end else begin
        pm_slave_inst.rd_lat_min = cm_miss_lat; pm_slave_inst.rd_lat_max = cm_miss_lat;
      end
    end
  end
  always @(posedge clk) begin
    if (cm_en && pm_if.ar_valid && pm_if.ar_ready)
      cm_lines[longint'(pm_if.ar_addr) / CACHE_LINE_BYTES] = 1'b1;
  end

  // TX ready driver
  int tx_rdy_pct = 100;
  bit tx_stall = 1'b0;
  always @(posedge clk) tx_ready <= !tx_stall && ($urandom_range(99) < tx_rdy_pct);

  // ---------------------------------------------------------------------------------------------------------
  // Reference model state
  // ---------------------------------------------------------------------------------------------------------
  class ent_c;
    int          abs;
    bit [31:0]   addr;
    int          len;
    bit          bad, err, tlast_done, sts_done, wb_done;
    bit [1:0]    err_resp;
    int          err_beat;
    byte unsigned data[];
  endclass

  ent_c         ent [NDESC];
  logic [15:0]  sh_tag [NDESC];
  ent_c         cmdq [$];                // commands in issue order

  int           cmd_abs, tx_k, tx_beat, sts_k, wb_abs;
  int           wb_good, wb_bad, wb_err, b_err_seen;
  int           aw_pend;
  int           fch_abs_exp, ar_n, ar_start_idx, r_beat_n, r_stop_k, stop_idx;
  bit           ar_out, r_stopped, stop_pending, first_ar;
  longint       stop_time, last_aw_t;
  longint       ar_cnt_m, tx_beats_m, tx_pkts_m, sts_cnt_m, cmd_cnt_m, aw_cnt_m, w_cnt_m;
  int           max_infl_bb, max_cmd_out, min_aw_gap, aw_gap_n;
  longint       aw_gap_sum;
  longint       tlast_t [$];
  ent_c         cur;
  bit           cur_v;

  function automatic int ring_idx(logic [31:0] a);
    return int'((a - RING_BASE) >> 3);
  endfunction

  function automatic bit is_bad(logic [31:0] a, int len);
    return (len == 0) || ((a % CACHE_LINE_BYTES) != 0) || !a[31];
  endfunction

  function automatic logic [63:0] keep_exp(int len, int beat);
    int nb = (len + 63) / 64;
    int rem = len % 64;
    if (beat == nb - 1 && rem != 0) return (64'(1) << rem) - 64'(1);
    return '1;
  endfunction

  // coverage
  covergroup cg_pkt with function sample(int len, bit err, bit stalled);
    cp_len: coverpoint len {
      bins one = {1}; bins lt64 = {[2:63]}; bins b64 = {64}; bins b65 = {65}; bins mid = {[66:127]};
      bins b128 = {128}; bins up = {[129:1500]}; bins big = {[1501:65535]};
    }
    cp_err: coverpoint err;
    cp_bp:  coverpoint stalled;
    x_len_err: cross cp_len, cp_err;
  endgroup
  covergroup cg_ar with function sample(int n, bit stopped, int infl);
    cp_n: coverpoint n { bins n[] = {[1:16]}; }
    cp_stop: coverpoint stopped;
    cp_infl: coverpoint infl { bins lo = {[0:7]}; bins mid = {[8:23]}; bins hi = {[24:31]}; bins full = {32}; }
  endgroup
  covergroup cg_wb with function sample(bit bad, bit err);
    cp_bad: coverpoint bad;
    cp_err: coverpoint err;
    x: cross cp_bad, cp_err { ignore_bins both = binsof(cp_bad) intersect {1} && binsof(cp_err) intersect {1}; }
  endgroup
  cg_pkt cg_pkt_i = new();
  cg_ar  cg_ar_i  = new();
  cg_wb  cg_wb_i  = new();

  // ---------------------------------------------------------------------------------------------------------
  // Monitors / scoreboard (sample pre-edge values)
  // ---------------------------------------------------------------------------------------------------------
  always @(posedge clk) begin : scoreboard
    ent_c e;
    int   idx, nb, k;
    logic [79:0]  exp_cmd;
    logic [63:0]  ke;
    logic [63:0]  w_exp;
    logic [15:0]  tg;
    bit           cmp_data;
    if (!pr_rstn) begin
      cmd_abs = 0; tx_k = 0; tx_beat = 0; sts_k = 0; wb_abs = 0; wb_good = 0; wb_bad = 0; wb_err = 0;
      b_err_seen = 0; aw_pend = 0; fch_abs_exp = 0; ar_out = 0; r_stopped = 0; stop_pending = 0;
      first_ar = 1; r_beat_n = 0; cur_v = 0; cur = null;
      ar_cnt_m = 0; tx_beats_m = 0; tx_pkts_m = 0; sts_cnt_m = 0; cmd_cnt_m = 0; aw_cnt_m = 0; w_cnt_m = 0;
      max_infl_bb = 0; max_cmd_out = 0; min_aw_gap = 1000000; aw_gap_n = 0; aw_gap_sum = 0; last_aw_t = -100;
      cmdq.delete(); tlast_t.delete();
    end else begin
      // bad entries at the command head carry no command: skip them as soon as they are posted
      e = ent[cmd_abs % NDESC];
      while (e != null && e.abs == cmd_abs && e.bad) begin cmd_abs++; e = ent[cmd_abs % NDESC]; end
      // ---------------- descriptor R ----------------
      if (desc_if.r_valid && desc_if.r_ready) begin
        if (!ar_out) err_f("desc R beat without an outstanding AR");
        else begin
          if (!r_stopped && (desc_if.r_resp != 2'b00 || desc_if.r_data[15:0] != TAG_VALID)) begin
            r_stopped = 1; r_stop_k = r_beat_n;
          end
          if (desc_if.r_last) begin
            if (r_beat_n != ar_n - 1) err_f($sformatf("desc rlast on beat %0d, burst has %0d", r_beat_n, ar_n));
            fch_abs_exp += r_stopped ? r_stop_k : ar_n;
            stop_pending = r_stopped;
            if (r_stopped) begin stop_time = cyc; stop_idx = fch_abs_exp % NDESC; end
            ar_out = 0; r_beat_n = 0; r_stopped = 0;
          end else r_beat_n++;
        end
      end
      // ---------------- descriptor AR ----------------
      if (desc_if.ar_valid && desc_if.ar_ready) begin
        idx = ring_idx(desc_if.ar_addr);
        ar_n = int'(desc_if.ar_len) + 1;
        if (ar_out) err_f("second desc AR before the previous burst returned its last beat (F_R)");
        if (idx != fch_abs_exp % NDESC)
          err_f($sformatf("desc AR start idx %0d != fetch pointer %0d", idx, fch_abs_exp % NDESC));
        if (stop_pending && (cyc - stop_time) < POLL_BACKOFF + ((mut == 4) ? 40 : 0))
          err_f($sformatf("A5: re-read %0d cycles after a not-VALID beat (< %0d)", cyc - stop_time, POLL_BACKOFF));
        if (stop_pending && ar_n != 1) err_f($sformatf("re-poll after a not-VALID stop fetched %0d entries, spec: 1", ar_n));
        if (ar_n > FETCH_BURST) err_f($sformatf("A: burst of %0d beats > FETCH_BURST", ar_n));
        if (idx + ar_n > NDESC) err_f($sformatf("T3.17: burst idx %0d n %0d crosses the ring end", idx, ar_n));
        if ((fch_abs_exp - wb_abs) + ar_n > int'(MAX_INFLIGHT))
          err_f($sformatf("A7/T3.17: AR n=%0d with %0d entries in flight (> %0d)", ar_n, fch_abs_exp - wb_abs, MAX_INFLIGHT));
        if ((fch_abs_exp - wb_abs) + ar_n > max_infl_bb) max_infl_bb = (fch_abs_exp - wb_abs) + ar_n;
        cg_ar_i.sample(ar_n, stop_pending, fch_abs_exp - wb_abs);
        ar_out = 1; r_beat_n = 0; r_stopped = 0; ar_cnt_m++; first_ar = 0;
      end
      // ---------------- descriptor AW (before status of this cycle) ----------------
      if (desc_if.aw_valid && aw_pend != 0) err_f("A2: AW presented while the previous write has not completed its W beat");
      if (desc_if.aw_valid && desc_if.aw_ready) begin
        idx = ring_idx(desc_if.aw_addr);
        e = ent[wb_abs % NDESC];
        if (idx != wb_abs % NDESC)
          err_f($sformatf("A8: write-back aw idx %0d, ring order expects %0d", idx, wb_abs % NDESC));
        if (e == null || e.abs != wb_abs) err_f($sformatf("write-back AW for ring pos %0d without a VALID entry", wb_abs));
        else begin
          if (!e.bad && !e.sts_done) err_f($sformatf("A2: AW for entry %0d before its MM2S status", wb_abs));
          if (!e.bad && !e.tlast_done) err_f($sformatf("AW for entry %0d before its packet finished", wb_abs));
        end
        aw_pend = 1; aw_cnt_m++;
        if (cyc - last_aw_t < min_aw_gap) min_aw_gap = int'(cyc - last_aw_t);
        if (cyc - last_aw_t < 100) begin aw_gap_sum += cyc - last_aw_t; aw_gap_n++; end
        if (cyc - last_aw_t < 2) err_f("AW spacing < 2 cycles (A2)");
        last_aw_t = cyc;
      end
      // ---------------- descriptor W ----------------
      if (desc_if.w_valid && aw_pend == 0 && !(desc_if.aw_valid && desc_if.aw_ready))
        err_f("A2: W beat without a preceding AW");
      if (desc_if.w_valid && desc_if.w_data[15:0] == TAG_BUSY) err_f("A9: BUSY tag written by the packet_reader");
      if (desc_if.w_valid && desc_if.w_ready) begin
        w_cnt_m++;
        e = ent[wb_abs % NDESC];
        if (aw_pend == 0 && !(desc_if.aw_valid && desc_if.aw_ready)) begin end
        else if (e != null && e.abs == wb_abs) begin
          tg = (e.bad || e.err) ? TAG_INVALID : TAG_FREE;
          if (mut == 1) tg = (tg == TAG_FREE) ? TAG_INVALID : TAG_FREE;
          w_exp = {e.addr, 16'(e.len), tg};
          if (desc_if.w_data !== w_exp)
            err_f($sformatf("write-back of entry %0d: got %h expected %h (addr %h len %0d tag %0d)",
                            wb_abs, desc_if.w_data, w_exp, e.addr, e.len, tg));
          if (desc_if.w_strb !== 8'hFF || desc_if.w_last !== 1'b1) err_f("W strb/last wrong");
          e.wb_done = 1;
          sh_tag[wb_abs % NDESC] = tg;
          if (e.bad) wb_bad++; else if (e.err) wb_err++; else wb_good++;
          cg_wb_i.sample(e.bad, e.err);
        end
        aw_pend = 0; wb_abs++;
      end
      if (desc_if.b_valid && desc_if.b_ready && desc_if.b_resp != 2'b00) b_err_seen++;

      // ---------------- command ----------------
      if (pr_cmd_valid && pr_cmd_ready) begin
        e = ent[cmd_abs % NDESC];
        if (e == null || e.abs != cmd_abs) err_f($sformatf("command without a VALID good entry at ring pos %0d", cmd_abs));
        else begin
          exp_cmd = '0;
          exp_cmd[22:0] = 23'(e.len); exp_cmd[23] = 1'b1; exp_cmd[30] = 1'b1; exp_cmd[32 +: 32] = e.addr;
          if (pr_cmd_data !== exp_cmd)
            err_f($sformatf("cmd for entry %0d: got %h expected %h", cmd_abs, pr_cmd_data, exp_cmd));
          cmdq.push_back(e);
          cmd_abs++;
        end
        cmd_cnt_m++;
        if (cmdq.size() - (wb_good + wb_err) > max_cmd_out) max_cmd_out = cmdq.size() - (wb_good + wb_err);
      end

      // ---------------- TX stream ----------------
      if (tx_valid && !cur_v) begin
        if (tx_k < cmdq.size()) begin cur = cmdq[tx_k]; cur_v = 1; end
        else begin err_f("A4: TX data with no command issued"); cur = null; cur_v = 1; end
      end
      if (tx_valid && cur != null && tx_size !== 16'(cur.len))
        err_f($sformatf("tuser_size %0d != packet length %0d (cmd %0d beat %0d)", tx_size, cur.len, tx_k, tx_beat));
      if (tx_valid && tx_ready) begin
        tx_beats_m++;
        if (cur != null) begin
          nb = (cur.len + 63) / 64;
          ke = keep_exp(cur.len, tx_beat);
          if (mut == 2) ke[0] = ~ke[0];
          if (tx_keep !== ke) err_f($sformatf("pkt %0d beat %0d tkeep %h expected %h", tx_k, tx_beat, tx_keep, ke));
          if (tx_last !== (tx_beat == nb - 1))
            err_f($sformatf("pkt %0d beat %0d tlast=%b expected %b (nb=%0d)", tx_k, tx_beat, tx_last, (tx_beat == nb - 1), nb));
          if (!(cur.err && cur.err_beat == tx_beat)) begin
            for (int b = 0; b < 64; b++)
              if (ke[b] && 64*tx_beat + b < cur.len && tx_data[8*b +: 8] !== (cur.data[64*tx_beat + b] ^ ((mut == 3) ? 8'h01 : 8'h00))) begin
                err_f($sformatf("pkt %0d beat %0d byte %0d: got %h expected %h", tx_k, tx_beat, b, tx_data[8*b +: 8], cur.data[64*tx_beat + b]));
                break;
              end
          end
        end
        if (tx_last || (cur != null && tx_beat == (cur.len + 63) / 64 - 1)) begin
          if (cur != null) begin
            cur.tlast_done = 1;
            if (verbose) $display("[%0t] TX pkt %0d len %0d done", $time, tx_k, cur.len);
            cg_pkt_i.sample(cur.len, cur.err, tx_stall);
          end
          tx_k++; tx_beat = 0; cur_v = 0; tx_pkts_m++; tlast_t.push_back(cyc);
        end else tx_beat++;
      end

      // ---------------- MM2S status ----------------
      if (pr_sts_valid && pr_sts_ready) begin
        sts_cnt_m++;
        if (sts_k >= cmdq.size()) err_f("A6: status with no command outstanding");
        else begin
          e = cmdq[sts_k];
          if (!e.tlast_done) err_f($sformatf("A6: status %0d before its packet's tlast", sts_k));
          if (pr_sts_data[3:0] != 4'd0) err_f($sformatf("status tag %0d != 0", pr_sts_data[3:0]));
          if (pr_sts_data[7] !== !e.err)
            err_f($sformatf("status %0d okay=%b, expected %b", sts_k, pr_sts_data[7], !e.err));
          e.sts_done = 1;
        end
        sts_k++;
      end
    end
  end

  // ---------------------------------------------------------------------------------------------------------
  // Protocol assertions
  // ---------------------------------------------------------------------------------------------------------
  default clocking cb @(posedge clk); endclocking

  // desc AR / AW / W stability (A1)
  a_ar_stab: assert property (disable iff (!pr_rstn)
    desc_if.ar_valid && !desc_if.ar_ready |=> desc_if.ar_valid && $stable(desc_if.ar_addr) && $stable(desc_if.ar_len))
    else err_f("A1: desc AR not stable until ready");
  a_aw_stab: assert property (disable iff (!pr_rstn)
    desc_if.aw_valid && !desc_if.aw_ready |=> desc_if.aw_valid && $stable(desc_if.aw_addr) && $stable(desc_if.aw_len))
    else err_f("A1: desc AW not stable until ready");
  a_w_stab: assert property (disable iff (!pr_rstn)
    desc_if.w_valid && !desc_if.w_ready |=> desc_if.w_valid && $stable(desc_if.w_data) && $stable(desc_if.w_strb) && $stable(desc_if.w_last))
    else err_f("A1: desc W not stable until ready");
  // A2: W the cycle right after the AW handshake, never two W in a row, B ready always
  a_w_after_aw: assert property (disable iff (!pr_rstn)
    desc_if.aw_valid && desc_if.aw_ready |=> desc_if.w_valid)
    else err_f("A2: W not presented the cycle after the AW handshake");
  a_w_once: assert property (disable iff (!pr_rstn)
    desc_if.w_valid && desc_if.w_ready |=> !desc_if.w_valid)
    else err_f("A2: back-to-back W without AW");
  a_b_ready: assert property (disable iff (!pr_rstn) desc_if.b_ready)
    else err_f("b_ready not 1");
  a_r_ready_def: assert property (disable iff (!pr_rstn) !desc_if.ar_valid || desc_if.ar_len < FETCH_BURST)
    else err_f("AR len");
  // constant fields
  a_ar_fields: assert property (disable iff (!pr_rstn)
    desc_if.ar_valid |-> desc_if.ar_size == 3'd3 && desc_if.ar_burst == 2'b01 && desc_if.ar_id == '0 &&
                         desc_if.ar_addr >= RING_BASE && desc_if.ar_addr < RING_END && desc_if.ar_addr[2:0] == 3'd0)
    else err_f("desc AR size/burst/id/range");
  a_aw_fields: assert property (disable iff (!pr_rstn)
    desc_if.aw_valid |-> desc_if.aw_len == '0 && desc_if.aw_size == 3'd3 && desc_if.aw_burst == 2'b01 && desc_if.aw_id == '0 &&
                         desc_if.aw_addr >= RING_BASE && desc_if.aw_addr < RING_END && desc_if.aw_addr[2:0] == 3'd0)
    else err_f("desc AW len/size/burst/id/range");
  // MM2S command (A1)
  a_cmd_stab: assert property (disable iff (!pr_rstn)
    pr_cmd_valid && !pr_cmd_ready |=> pr_cmd_valid && $stable(pr_cmd_data))
    else err_f("A1: MM2S cmd not stable until ready");
  // status always accepted (T3.11)
  a_sts_ready: assert property (disable iff (!pr_rstn) pr_sts_ready)
    else err_f("T3.11: sts_tready low");
  // TX AXI-Stream
  a_tx_stab: assert property (disable iff (!pr_rstn)
    tx_valid && !tx_ready |=> tx_valid && $stable(tx_data) && $stable(tx_keep) && $stable(tx_last) && $stable(tx_size))
    else err_f("AXIS: TX not stable until ready");
  a_tx_keep: assert property (disable iff (!pr_rstn)
    tx_valid |-> (tx_last ? (tx_keep != '0 && ((tx_keep & (tx_keep + 64'd1)) == '0)) : (tx_keep == '1)))
    else err_f("AXIS: illegal tkeep");
  // pass-through
  a_tx_pass: assert property (disable iff (!pr_rstn)
    !t316 |-> tx_valid == kd_mm_valid && pr_mm_ready == tx_ready)
    else err_f("TX not a pass-through of MM2S");
  // outputs low in reset: PR-registered valids from the second reset cycle (uarch §2.9); the TX valid is a
  // pass-through of kvs_dma, which needs one more cycle (ASSUMED, kvs_dma output registers)
  a_rst_low: assert property (disable iff (cyc < 8) (!pr_rstn && $past(!pr_rstn)) |->
    !pr_cmd_valid && !desc_if.ar_valid && !desc_if.aw_valid && !desc_if.w_valid)
    else err_f($sformatf("T3.13: PR output valid high in reset: cmd %b ar %b aw %b w %b", pr_cmd_valid, desc_if.ar_valid, desc_if.aw_valid, desc_if.w_valid));
  a_rst_tx: assert property (disable iff (cyc < 8) (!pr_rstn && $past(!pr_rstn) && $past(!pr_rstn, 2)) |-> !tx_valid)
    else err_f("T3.13: tx_valid high in reset");
  // ID ties on the cache side (I3)
  a_pm_ids: assert property (disable iff (!kd_rstn)
    (!pm_if.ar_valid || pm_if.ar_id == '0) && (!pm_if.aw_valid || pm_if.aw_id == '0))
    else err_f("I3: kvs_dma_axi ID != 0");
  // no X on control outputs
  a_no_x: assert property (disable iff (!pr_rstn)
    !$isunknown({tx_valid, pr_cmd_valid, desc_if.ar_valid, desc_if.aw_valid, desc_if.w_valid, pr_sts_ready, pr_mm_ready}))
    else err_f("X on control output");

  // ---------------------------------------------------------------------------------------------------------
  // CE model: ring posting and helpers
  // ---------------------------------------------------------------------------------------------------------
  int unsigned post_abs;
  longint unsigned buf_ptr;
  bit knob_rand = 1'b1;
  int hit_lat_pa = 5, miss_lat_pa = 105;
  bit perf_strict = 1'b0;
  int perf_n = 200;
  int n_rand = 2;
  int timeout_cycles = 30000000;

  task automatic wait_cycles(int n);
    repeat (n) @(posedge clk);
  endtask

  function automatic bit [31:0] alloc_buf(int len);
    int unsigned sz = ((len + CACHE_LINE_BYTES - 1) / CACHE_LINE_BYTES + 1 + $urandom_range(2)) * CACHE_LINE_BYTES;
    bit [31:0] a = buf_ptr[31:0];
    buf_ptr += sz;
    if (buf_ptr > 64'hFFF0_0000) buf_ptr = 64'h8000_0000;
    return a;
  endfunction

  // CE writes buffer, then the entry (address word, then the tag word last).
  task automatic post_at(int abs, bit [31:0] addr, int len);
    ent_c e = new();
    int idx = abs % NDESC;
    int tmo = 0;
    while (sh_tag[idx] == TAG_VALID || sh_tag[idx] == TAG_BUSY) begin
      @(posedge clk);
      if (++tmo > 200000) begin err_f($sformatf("post_at: ring slot %0d never freed", idx)); return; end
    end
    e.abs = abs; e.addr = addr; e.len = len; e.bad = is_bad(addr, len);
    e.data = new[len];
    for (int i = 0; i < len; i++) begin
      byte unsigned v = byte'($urandom);
      e.data[i] = v;
      pm_slave_inst.wr_byte(longint'(addr) + i, v);
    end
    desc_mem_inst.wr32(RING_BASE + idx * 8 + 4, addr);
    desc_mem_inst.wr32(RING_BASE + idx * 8,     {16'(len), TAG_VALID});
    ent[idx] = e;
    sh_tag[idx] = TAG_VALID;
    if (verbose) $display("[%0t] POST abs %0d addr %h len %0d bad %b", $time, abs, addr, len, e.bad);
  endtask

  task automatic post_seq(int len, bit [31:0] addr = 32'h0);
    bit [31:0] a = (addr == 32'h0) ? alloc_buf(len) : addr;
    post_at(post_abs, a, len);
    post_abs++;
  endtask

  // raw tag word (T3.3, T3.15): entry state without a packet
  task automatic set_raw_tag(int abs, bit [15:0] tag);
    int idx = abs % NDESC;
    desc_mem_inst.wr32(RING_BASE + idx * 8, {16'h0, tag});
    sh_tag[idx] = tag;
    ent[idx] = null;
  endtask

  task automatic inject_err(ent_c e, int beat, bit [1:0] resp);
    err_map[e.addr + 64 * beat] = resp;
    e.err = 1; e.err_beat = beat; e.err_resp = resp;
  endtask

  // ---------------------------------------------------------------------------------------------------------
  // Knobs and reset
  // ---------------------------------------------------------------------------------------------------------
  task automatic knobs_easy();
    tx_rdy_pct = 100; tx_stall = 0;
    sts_shim = 0; sts_dly_min = 0; sts_dly_max = 0;
    cm_en = 0; cm_all_hit = 0;
    pm_slave_inst.rd_lat_min = 0; pm_slave_inst.rd_lat_max = 0; pm_slave_inst.r_gap_pct = 0;
    pm_slave_inst.ar_ready_pct = 100; pm_slave_inst.slv_max_rd = 64; pm_slave_inst.wr_lat_min = 0; pm_slave_inst.wr_lat_max = 0;
    pm_slave_inst.aw_ready_pct = 100; pm_slave_inst.w_ready_pct = 100;
    desc_mem_inst.rd_lat_min = 0; desc_mem_inst.rd_lat_max = 0; desc_mem_inst.wr_lat_min = 0; desc_mem_inst.wr_lat_max = 0;
    desc_mem_inst.r_gap_pct = 0; desc_mem_inst.ar_ready_pct = 100; desc_mem_inst.aw_ready_pct = 100;
    desc_mem_inst.w_ready_pct = 100; desc_mem_inst.other_pct = 0; desc_mem_inst.hold_b = 0; desc_mem_inst.max_b_out = 64;
  endtask

  task automatic knobs_rand();
    knobs_easy();
    tx_rdy_pct = 30 + $urandom_range(70);
    if ($urandom_range(2) == 0) begin sts_shim = 1; sts_dly_min = 0; sts_dly_max = $urandom_range(12); end
    pm_slave_inst.rd_lat_min = $urandom_range(3); pm_slave_inst.rd_lat_max = pm_slave_inst.rd_lat_min + $urandom_range(8);
    pm_slave_inst.r_gap_pct = $urandom_range(30);
    pm_slave_inst.ar_ready_pct = 60 + $urandom_range(40);
    if ($urandom_range(1)) pm_slave_inst.slv_max_rd = 1;
    desc_mem_inst.rd_lat_min = $urandom_range(3); desc_mem_inst.rd_lat_max = desc_mem_inst.rd_lat_min + $urandom_range(10);
    desc_mem_inst.wr_lat_min = $urandom_range(3); desc_mem_inst.wr_lat_max = desc_mem_inst.wr_lat_min + $urandom_range(20);
    desc_mem_inst.r_gap_pct = $urandom_range(30);
    desc_mem_inst.ar_ready_pct = 60 + $urandom_range(40);
    desc_mem_inst.aw_ready_pct = 60 + $urandom_range(40);
    desc_mem_inst.w_ready_pct = 60 + $urandom_range(40);
    desc_mem_inst.other_pct = ($urandom_range(2) == 0) ? 20 : 0;
  endtask

  task automatic rst_assert();
    pr_rstn = 1'b0; kd_rstn = 1'b0;
    repeat (10) @(posedge clk);
    desc_mem_inst.clear();
    pm_slave_inst.clear_mem();
    err_map.delete();
    cm_lines.delete();
    for (int i = 0; i < NDESC; i++) begin ent[i] = null; sh_tag[i] = TAG_INVALID; end
    post_abs = 0;
  endtask

  task automatic rst_release();
    @(posedge clk); #1;
    pr_rstn = 1'b1; kd_rstn = 1'b1;
    repeat (2) @(posedge clk);
  endtask

  task automatic begin_test(string name, bit hold = 0, bit easy = 0);
    $display("---- %s (seed %0d) ----", name, seed_v);
    tests_run++;
    t316 = 0;
    rst_assert();
    if (easy || !knob_rand) knobs_easy(); else knobs_rand();
    if (!hold) rst_release();
  endtask

  // wait until n ring entries have been written back
  task automatic drain_to(int target, int tmo = 400000);
    int t = 0;
    while (wb_abs < target) begin
      @(posedge clk);
      if (++t > tmo) begin err_f($sformatf("drain timeout: wb_abs=%0d target=%0d cmds=%0d pkts=%0d", wb_abs, target, cmdq.size(), tx_pkts_m)); return; end
    end
  endtask

  task automatic check_quiet(string name, int exp_extra_err = 0);
    int t = 0;
    // let B responses and counters settle
    while ((desc_mem_inst.b_out != 0 || aw_pend != 0) && t < 2000) begin @(posedge clk); t++; end
    wait_cycles(30);
    if (aw_pend != 0 || desc_mem_inst.b_out != 0) err_f($sformatf("%s: write still outstanding (aw_pend %0d b_out %0d)", name, aw_pend, desc_mem_inst.b_out));
    if (aw_cnt_m != w_cnt_m) err_f($sformatf("%s: AW count %0d != W count %0d", name, aw_cnt_m, w_cnt_m));
    if (sts_cnt_m != cmd_cnt_m) err_f($sformatf("T3.11 %s: %0d statuses for %0d commands", name, sts_cnt_m, cmd_cnt_m));
    if (tx_beat != 0 || cur_v) err_f($sformatf("%s: TX packet incomplete at quiescence", name));
    if (tx_pkts_m != cmd_cnt_m) err_f($sformatf("%s: %0d TX packets for %0d commands", name, tx_pkts_m, cmd_cnt_m));
    if (dbg_pkt_cnt !== 32'(wb_good)) err_f($sformatf("%s: dbg_pkt_cnt %0d expected %0d", name, dbg_pkt_cnt, wb_good));
    if (dbg_inv_cnt !== 32'(wb_bad))  err_f($sformatf("%s: dbg_inv_cnt %0d expected %0d", name, dbg_inv_cnt, wb_bad));
    if (dbg_err_cnt !== 32'(wb_err + b_err_seen))
      err_f($sformatf("%s: dbg_err_cnt %0d expected %0d (+B errors %0d)", name, dbg_err_cnt, wb_err + b_err_seen, b_err_seen));
    if (desc_mem_inst.errors != 0 || pm_slave_inst.errors != 0)
      err_f($sformatf("%s: memory model errors (desc %0d, pm %0d)", name, desc_mem_inst.errors, pm_slave_inst.errors));
    desc_mem_inst.errors = 0; pm_slave_inst.errors = 0;
  endtask

  // entry content in desc memory (what firmware would read)
  function automatic bit [15:0] mem_tag(int abs);
    return desc_mem_inst.rd64(RING_BASE + (abs % NDESC) * 8)[15:0];
  endfunction

  task automatic end_test(string name);
    int e0 = errors;
    $display("---- %s done: errors so far %0d, cmds %0d, pkts %0d, wb %0d ----", name, errors, cmd_cnt_m, tx_pkts_m, wb_abs);
  endtask

  // ---------------------------------------------------------------------------------------------------------
  // Tests
  // ---------------------------------------------------------------------------------------------------------
  function automatic bit want(string n, bit perf = 0);
    if (test_sel == n) return 1;
    if (test_sel == "full") return 1;
    if (test_sel == "all") return !perf;
    return 0;
  endfunction

  task automatic t1();   // T3.1
    begin_test("T3.1 one entry", 0, 1);
    post_at(0, 32'h8000_0000, 64); post_abs = 1;
    drain_to(1); check_quiet("T3.1");
    if (mem_tag(0) !== TAG_FREE) err_f("T3.1: entry not FREE");
    if (desc_mem_inst.rd64(RING_BASE)[63:16] !== {32'h8000_0000, 16'd64}) err_f("T3.1: addr/len changed");
    if (tx_beats_m != 1 || wb_abs != 1) err_f("T3.1: beat/cmp_ptr count");
    end_test("T3.1");
  endtask

  task automatic t2();   // T3.2
    int lens[$] = '{1, 63, 65, 100, 128, 1500, 4096, 9000, 65535, 64, 127, 129, 192, 193};
    begin_test("T3.2 lengths");
    foreach (lens[i]) post_seq(lens[i]);
    drain_to(lens.size()); check_quiet("T3.2");
    end_test("T3.2");
  endtask

  task automatic t3();   // T3.3
    longint t0;
    longint ar0;
    begin_test("T3.3 not-VALID heads", 0, 1);
    // INVALID (zero memory), then FREE, then BUSY at the head: >= 64 cycles between ARs
    ar0 = ar_cnt_m; wait_cycles(1000);
    if (ar_cnt_m - ar0 > 15) err_f($sformatf("T3.3 INVALID head: %0d ARs in 1000 cycles", ar_cnt_m - ar0));
    if (ar_cnt_m - ar0 < 3)  err_f($sformatf("T3.3 INVALID head: only %0d ARs (polling stopped?)", ar_cnt_m - ar0));
    set_raw_tag(0, TAG_FREE);
    ar0 = ar_cnt_m; wait_cycles(1000);
    if (ar_cnt_m - ar0 > 15) err_f($sformatf("T3.3 FREE head: %0d ARs in 1000 cycles", ar_cnt_m - ar0));
    set_raw_tag(0, TAG_BUSY);
    ar0 = ar_cnt_m; wait_cycles(1000);
    if (ar_cnt_m - ar0 > 15) err_f($sformatf("T3.3 BUSY head: %0d ARs in 1000 cycles", ar_cnt_m - ar0));
    if (cmd_cnt_m != 0 || tx_beats_m != 0) err_f("T3.3: traffic for a non-VALID head");
    // a later VALID is sent within one poll period (F8): poll period + margin for desc/cache latency
    sh_tag[0] = TAG_FREE;   // firmware re-arms the stuck entry
    t0 = cyc;
    post_at(0, 32'h8000_0000, 100); post_abs = 1;
    while (tx_beats_m == 0 && cyc - t0 < 2000) @(posedge clk);
    if (tx_beats_m == 0) err_f("T3.3: VALID entry not sent");
    else if (cyc - t0 > POLL_BACKOFF + 120) err_f($sformatf("T3.3: VALID sent after %0d cycles (> poll period)", cyc - t0));
    else $display("T3.3: VALID entry to first beat: %0d cycles", cyc - t0);
    drain_to(1); check_quiet("T3.3");
    end_test("T3.3");
  endtask

  task automatic t4();   // T3.4 and T3.17 (window full)
    longint ar0;
    begin_test("T3.4 100 VALID entries before start", 1);
    for (int i = 0; i < 100; i++) post_seq(64 * (1 + (i % 3)));
    rst_release();
    drain_to(100); check_quiet("T3.4");
    if (max_infl_bb > int'(MAX_INFLIGHT)) err_f("T3.4: inflight above the window");
    // window forced full: TX stalled with 100 entries posted
    begin_test("T3.4b window full under TX stall", 1, 1);
    for (int i = 0; i < 100; i++) post_seq(64);
    tx_stall = 1;
    rst_release();
    wait_cycles(3000);
    if (max_cmd_out != int'(MAX_INFLIGHT)) err_f($sformatf("T3.4: commands outstanding reached %0d, expected exactly %0d", max_cmd_out, MAX_INFLIGHT));
    ar0 = ar_cnt_m; wait_cycles(1000);
    if (ar_cnt_m != ar0) err_f($sformatf("T3.17: %0d desc ARs while the window is full", ar_cnt_m - ar0));
    tx_stall = 0;
    drain_to(100); check_quiet("T3.4b");
    if (max_cmd_out != int'(MAX_INFLIGHT)) err_f("T3.4: window exceeded after release");
    end_test("T3.4");
  endtask

  task automatic t5();   // T3.5 ring wrap
    begin_test("T3.5 ring wrap 300 entries");
    fork
      begin
        for (int i = 0; i < 300; i++) begin
          post_seq(1 + $urandom_range(300));
          if ($urandom_range(7) == 0) wait_cycles($urandom_range(100));
        end
      end
    join_none
    drain_to(300, 3000000); check_quiet("T3.5");
    if (fch_abs_exp < 300) err_f("T3.5: fetch pointer did not wrap");
    end_test("T3.5");
  endtask

  task automatic t6();   // T3.6 bad entries
    int pat_n = 0;
    begin_test("T3.6 bad entries", 1);
    for (int rep = 0; rep < 3; rep++) begin
      post_seq(64 + rep);
      post_seq(0, alloc_buf(64));                      // len 0
      post_seq(100);
      post_seq(64, alloc_buf(64) + 4);                 // misaligned
      post_seq(64);
      post_seq(64, 32'h4000_0000 + 64 * rep);          // bit 31 = 0
      post_seq(1500);                                  // good, len not a multiple of L
      post_seq(64, alloc_buf(64) + 64);                // 64-aligned (bad iff L > 64)
      post_seq(200);
      post_seq(0, 32'h0);                              // another len 0 (addr from alloc)
    end
    // bad entry behind a running 1500 B packet with TX stalled for a while
    post_seq(1500); post_seq(0, alloc_buf(64)); post_seq(64);
    rst_release();
    drain_to(post_abs); check_quiet("T3.6");
    if (wb_bad == 0) err_f("T3.6: no bad entry seen");
    end_test("T3.6");
  endtask

  task automatic t7();   // T3.7 desc write protocol
    begin_test("T3.7 desc write protocol", 1, 1);
    desc_mem_inst.wr_lat_min = 40; desc_mem_inst.wr_lat_max = 40;
    desc_mem_inst.other_pct = 30; desc_mem_inst.other_hold = 3;
    desc_mem_inst.aw_ready_pct = 80;
    // 120 bad entries: done at allocation, written back as fast as the protocol allows
    for (int i = 0; i < 120; i++) post_seq(0, alloc_buf(64));
    rst_release();
    drain_to(120);
    $display("T3.7: AW gap min %0d, avg %0.2f over %0d AWs, b_out_max %0d, other-master writes %0d",
             min_aw_gap, (aw_gap_n > 0) ? real'(aw_gap_sum) / real'(aw_gap_n) : 0.0, aw_cnt_m, desc_mem_inst.b_out_max, desc_mem_inst.other_cnt);
    if (desc_mem_inst.b_out_max < 8) err_f($sformatf("T3.7: only %0d B outstanding, write-backs not pipelined", desc_mem_inst.b_out_max));
    check_quiet("T3.7");
    // easy second run without contention: sustained rate 1 AW per 2 cycles
    begin_test("T3.7b AW rate", 1, 1);
    desc_mem_inst.wr_lat_min = 40; desc_mem_inst.wr_lat_max = 40;
    for (int i = 0; i < 120; i++) post_seq(0, alloc_buf(64));
    rst_release();
    drain_to(120);
    if (min_aw_gap < 2) err_f("T3.7: AW gap below 2");
    check_quiet("T3.7b");
    end_test("T3.7");
  endtask

  task automatic t8();   // T3.8 TX back-pressure
    longint r0;
    begin_test("T3.8a random 20% ready");
    tx_rdy_pct = 20;
    for (int i = 0; i < 60; i++) post_seq(1 + $urandom_range(400));
    drain_to(60); check_quiet("T3.8a");
    begin_test("T3.8b 3000-cycle stall, 32 queued", 1, 1);
    for (int i = 0; i < 40; i++) post_seq(256);
    tx_stall = 1;
    rst_release();
    r0 = r_stall_cyc;
    wait_cycles(3000);
    if (r_stall_cyc - r0 < 100 && int'(MAX_INFLIGHT) * 4 > int'(RD_FIFO_DEPTH)) err_f("T3.8: R channel never back-pressured (read FIFO did not fill)");
    if (wb_abs > 0) err_f("T3.8: write-back although the first packet cannot finish");
    tx_stall = 0;
    drain_to(40); check_quiet("T3.8b");
    end_test("T3.8");
  endtask

  task automatic t9();   // T3.9 R errors
    ent_c victims[$];
    begin_test("T3.9a SLVERR on beat 2 of packet 1 of 5", 1);
    for (int i = 0; i < 5; i++) post_seq(256);
    inject_err(ent[1], 2, 2'b10);
    rst_release();
    drain_to(5); check_quiet("T3.9a");
    if (mem_tag(1) !== TAG_INVALID || mem_tag(0) !== TAG_FREE || mem_tag(2) !== TAG_FREE) err_f("T3.9a: tags");
    begin_test("T3.9b DECERR on first beat of packet 0", 1);
    for (int i = 0; i < 5; i++) post_seq(256);
    inject_err(ent[0], 0, 2'b11);
    rst_release();
    drain_to(5); check_quiet("T3.9b");
    begin_test("T3.9c error on a single-beat packet and on the last beat", 1);
    for (int i = 0; i < 6; i++) post_seq((i % 2) ? 64 : 200);
    inject_err(ent[1], 0, 2'b10);
    inject_err(ent[2], 3, 2'b10);
    inject_err(ent[5], 0, 2'b11);
    rst_release();
    drain_to(6); check_quiet("T3.9c");
    begin_test("T3.9d desc write B error (dbg_err_cnt)", 1, 1);
    desc_mem_inst.b_err_count = 2;
    for (int i = 0; i < 5; i++) post_seq(64);
    rst_release();
    drain_to(5); check_quiet("T3.9d");
    end_test("T3.9");
  endtask

  task automatic t10();  // T3.10 / T3.11 status delay
    begin_test("T3.10 status delayed", 1, 1);
    sts_shim = 1; sts_dly_min = 10; sts_dly_max = 10;
    for (int i = 0; i < 60; i++) post_seq((i % 3 == 0) ? 64 : 1 + $urandom_range(300));
    rst_release();
    drain_to(60); check_quiet("T3.10");
    begin_test("T3.10b status delay random 0..12, 1-beat packets", 1, 1);
    sts_shim = 1; sts_dly_min = 0; sts_dly_max = 12;
    for (int i = 0; i < 100; i++) post_seq(1 + $urandom_range(63));
    rst_release();
    drain_to(100); check_quiet("T3.10b");
    end_test("T3.10");
  endtask

  task automatic t11();  // T3.11: sts_tready checked by assertion everywhere; here with the TX stall
    begin_test("T3.11 status always accepted", 1, 1);
    for (int i = 0; i < 40; i++) post_seq(64);
    tx_stall = 1;
    rst_release();
    wait_cycles(1500);
    tx_stall = 0;
    drain_to(40); check_quiet("T3.11");
    end_test("T3.11");
  endtask

  // perf: steady state cycles per packet
  task automatic perf_run(int dlat, int len, bit hit, int n);
    real cpp, nom, ratio;
    int beats = (len + 63) / 64;
    int lines = (len + CACHE_LINE_BYTES - 1) / CACHE_LINE_BYTES;
    int k0 = (n > 40) ? 20 : 2;
    begin_test($sformatf("T3.12 lat %0d len %0d %s", dlat, len, hit ? "hit" : "miss"), 0, 1);
    desc_mem_inst.rd_lat_min = dlat; desc_mem_inst.rd_lat_max = dlat;
    desc_mem_inst.wr_lat_min = dlat; desc_mem_inst.wr_lat_max = dlat;
    cm_en = 1; cm_all_hit = hit; cm_hit_lat = hit_lat_pa; cm_miss_lat = miss_lat_pa;
    pm_slave_inst.slv_max_rd = 1;
    fork
      for (int i = 0; i < n; i++) post_seq(len);
    join_none
    drain_to(n, 20000000); check_quiet("T3.12");
    cpp = real'(tlast_t[n-1] - tlast_t[k0]) / real'(n - 1 - k0);
    nom = hit ? ((beats * 7 > 8) ? beats * 7.0 : 8.0) : (beats * 7.0 + lines * 100.0 + ((beats * 7 > 8) ? 0 : 1.0));
    if (!hit && beats == 1) nom = 108.0;
    ratio = cpp / nom;
    $display("PERF lat=%0d len=%0d %s L=%0d MI=%0d FB=%0d: %0.1f cycles/packet (spec estimate %0.0f, ratio %0.2f)",
             dlat, len, hit ? "hit " : "miss", CACHE_LINE_BYTES, MAX_INFLIGHT, FETCH_BURST, cpp, nom, ratio);
    if (perf_strict && (ratio < 0.8 || ratio > 1.2)) err_f($sformatf("T3.12: %0.1f cycles/packet outside +-20%% of %0.0f", cpp, nom));
  endtask

  task automatic t12();
    int lats[3] = '{2, 8, 30};
    foreach (lats[i]) begin
      perf_run(lats[i], 64,   1, perf_n);
      perf_run(lats[i], 64,   0, perf_n);
      perf_run(lats[i], 1500, 1, perf_n);
      perf_run(lats[i], 1500, 0, perf_n);
    end
  endtask

  task automatic t13();  // T3.13 reset
    int tmo;
    // mid-idle
    begin_test("T3.13a reset mid-idle", 0, 1);
    wait_cycles(300);
    rst_assert(); rst_release();
    wait_cycles(300);
    if (cmd_cnt_m != 0) err_f("T3.13: command without a VALID entry after reset");
    if (dbg_pkt_cnt !== 0 || dbg_inv_cnt !== 0 || dbg_err_cnt !== 0) err_f("T3.13: counters not 0 after reset");
    // mid-burst: reset while a descriptor burst is returning
    begin_test("T3.13b reset mid-burst", 0, 1);
    desc_mem_inst.rd_lat_min = 20; desc_mem_inst.rd_lat_max = 20; desc_mem_inst.r_gap_pct = 50;
    for (int i = 0; i < 8; i++) post_seq(64);
    tmo = 0;
    while (!(ar_out && (FETCH_BURST == 1 || r_beat_n >= 1)) && tmo < 20000) begin @(posedge clk); tmo++; end
    if (tmo >= 20000) err_f("T3.13b: no descriptor burst in progress to reset into");
    rst_assert(); knobs_easy(); rst_release();
    wait_cycles(300);
    if (cmd_cnt_m != 0 || tx_beats_m != 0) err_f("T3.13: traffic for a cleared ring after reset");
    // new traffic from entry 0
    for (int i = 0; i < 6; i++) post_seq(100);
    drain_to(6); check_quiet("T3.13b");
    // mid-packet: reset with a packet half sent
    begin_test("T3.13c reset mid-packet", 0, 1);
    post_seq(1500); post_seq(300);
    tx_rdy_pct = 30;
    tmo = 0;
    while (tx_beats_m < 3 && tmo < 20000) begin @(posedge clk); tmo++; end
    if (tmo >= 20000) err_f("T3.13c: packet never started");
    rst_assert(); knobs_easy(); rst_release();
    wait_cycles(300);
    if (cmd_cnt_m != 0 || tx_beats_m != 0) err_f("T3.13: stale traffic after reset");
    for (int i = 0; i < 6; i++) post_seq(130);
    drain_to(6); check_quiet("T3.13c");
    end_test("T3.13");
  endtask

  task automatic t14();  // T3.14 desc preset with VALID garbage (documents §2.9)
    begin_test("T3.14a stale VALID entries at reset release (reader sends them)", 1, 1);
    post_seq(64); post_seq(200);
    rst_release();
    drain_to(2); check_quiet("T3.14a");
    begin_test("T3.14b desc memory cleared before release: nothing sent", 1, 1);
    post_seq(64);
    desc_mem_inst.clear(); ent[0] = null; sh_tag[0] = TAG_INVALID;
    rst_release();
    wait_cycles(1000);
    if (cmd_cnt_m != 0 || tx_beats_m != 0) err_f("T3.14: traffic from a cleared ring");
    end_test("T3.14");
  endtask

  task automatic t15();  // T3.15 not-VALID mid-burst
    longint ar0;
    begin_test("T3.15 FREE entry inside a burst", 1, 1);
    for (int i = 0; i < 5; i++) post_seq(64 + 16 * i);
    set_raw_tag(5, TAG_FREE);
    post_at(6, alloc_buf(100), 100);
    post_at(7, alloc_buf(100), 100);
    rst_release();
    wait_cycles(1500);
    if (tx_pkts_m != 5) err_f($sformatf("T3.15: %0d packets before entry 5 is armed, expected 5", tx_pkts_m));
    post_at(5, alloc_buf(150), 150);
    drain_to(8); check_quiet("T3.15");
    if (tx_pkts_m != 8) err_f("T3.15: not 8 packets in total");
    end_test("T3.15");
  endtask

  // T3.16: kvs_dma_axi alone, 300 B write then read through the 3-bit-ID AXI_BUS
  task automatic t16();
    byte unsigned wr[300];
    bit [511:0] d;
    int rbeat = 0, bytes = 0;
    bit [31:0] a = 32'h8001_0000;
    int tmo;
    begin_test("T3.16 kvs_dma_axi alone", 1, 1);
    t316 = 1;
    kd_rstn = 1'b1; pr_rstn = 1'b0;
    repeat (4) @(posedge clk);
    foreach (wr[i]) wr[i] = byte'($urandom);
    // S2MM command and data
    @(posedge clk); #1;
    s2_cmd_data = '0; s2_cmd_data[22:0] = 23'd300; s2_cmd_data[23] = 1'b1; s2_cmd_data[30] = 1'b1; s2_cmd_data[32 +: 32] = a;
    s2_cmd_valid = 1'b1;
    @(posedge clk); while (!s2_cmd_ready) @(posedge clk); #1; s2_cmd_valid = 1'b0;
    for (int b = 0; b < 5; b++) begin
      d = '0;
      for (int i = 0; i < 64; i++) if (64*b + i < 300) d[8*i +: 8] = wr[64*b + i];
      s2_data = d; s2_valid = 1'b1; s2_last = (b == 4);
      s2_keep = (b == 4) ? ((64'(1) << 44) - 1) : '1;
      @(posedge clk); while (!s2_ready) @(posedge clk); #1;
      s2_valid = 1'b0; s2_last = 1'b0;
    end
    tmo = 0;
    while (!s2_sts_valid && tmo < 2000) begin @(posedge clk); tmo++; end
    if (!s2_sts_valid) err_f("T3.16: no S2MM status");
    else if (s2_sts_data[7] !== 1'b1 || s2_sts_data[3:0] !== 4'd0) err_f($sformatf("T3.16: S2MM status %h", s2_sts_data));
    wait_cycles(5);
    for (int i = 0; i < 300; i++)
      if (pm_slave_inst.rd_byte(longint'(a) + i) !== wr[i]) begin err_f($sformatf("T3.16: memory byte %0d", i)); break; end
    // MM2S read back
    @(posedge clk); #1;
    t_cmd_data = '0; t_cmd_data[22:0] = 23'd300; t_cmd_data[23] = 1'b1; t_cmd_data[30] = 1'b1; t_cmd_data[32 +: 32] = a;
    t_cmd_valid = 1'b1;
    @(posedge clk); while (!kd_cmd_ready) @(posedge clk); #1; t_cmd_valid = 1'b0;
    tmo = 0;
    while (rbeat < 5 && tmo < 4000) begin
      @(posedge clk); tmo++;
      if (kd_mm_valid && kd_mm_ready) begin
        for (int i = 0; i < 64; i++)
          if (kd_mm_keep[i]) begin
            if (64*rbeat + i >= 300 || kd_mm_data[8*i +: 8] !== wr[64*rbeat + i]) err_f($sformatf("T3.16: read beat %0d byte %0d", rbeat, i));
            bytes++;
          end
        if (kd_mm_last !== (rbeat == 4)) err_f("T3.16: tlast position");
        rbeat++;
      end
    end
    if (rbeat != 5 || bytes != 300) err_f($sformatf("T3.16: read %0d beats %0d bytes", rbeat, bytes));
    tmo = 0;
    while (!kd_sts_valid && tmo < 2000) begin @(posedge clk); tmo++; end
    if (!kd_sts_valid) err_f("T3.16: no MM2S status");
    else if (kd_sts_data[7] !== 1'b1) err_f("T3.16: MM2S status error");
    wait_cycles(20);
    if (pm_slave_inst.errors != 0) err_f("T3.16: pm slave errors"); 
    pm_slave_inst.errors = 0;
    t316 = 0;
    end_test("T3.16");
  endtask

  task automatic t18();  // T3.18 tuser_size
    int lens[$] = '{1, 64, 65, 2, 128, 3, 63, 1500, 129, 4, 192, 5, 100, 6, 7, 200, 8, 9, 256, 10, 11, 1, 1, 1, 12, 130, 13, 300, 14, 15, 16, 17};
    begin_test("T3.18 tuser_size, 32 back-to-back", 1, 1);
    foreach (lens[i]) post_seq(lens[i]);
    rst_release();
    drain_to(lens.size()); check_quiet("T3.18");
    end_test("T3.18");
  endtask

  task automatic trand();  // random mixture
    int n = 400;
    int n_err = 0;
    ent_c e;
    int base;
    for (int r = 0; r < n_rand; r++) begin
      begin_test($sformatf("RAND round %0d", r));
      base = post_abs;
      fork
        begin
          for (int i = 0; i < n; i++) begin
            int c = $urandom_range(99);
            int a_len = ($urandom_range(3) == 0) ? 1 + $urandom_range(64) : 1 + $urandom_range(600);
            if (c < 8)       post_seq(0, alloc_buf(64));
            else if (c < 12) post_seq(64, alloc_buf(64) + 4);
            else if (c < 15) post_seq(64, 32'h2000_0000 + 64 * i);
            else begin
              post_seq(a_len);
              if ($urandom_range(19) == 0) begin
                e = ent[(post_abs - 1) % NDESC];
                inject_err(e, $urandom_range((a_len - 1) / 64), ($urandom_range(1)) ? 2'b10 : 2'b11);
              end
            end
            if ($urandom_range(9) == 0) wait_cycles($urandom_range(150));
          end
        end
      join_none
      drain_to(n, 3000000); check_quiet("RAND");
    end
  endtask

  // ---------------------------------------------------------------------------------------------------------
  // Main
  // ---------------------------------------------------------------------------------------------------------
  initial begin : main
    string s;
    int v;
    if ($value$plusargs("test=%s", s)) test_sel = s;
    if ($value$plusargs("seed=%d", v)) seed_v = v;
    if ($value$plusargs("timeout_cycles=%d", v)) timeout_cycles = v;
    if ($value$plusargs("knobs=%d", v)) knob_rand = (v != 0);
    if ($value$plusargs("perf_n=%d", v)) perf_n = v;
    if ($value$plusargs("perf_hit_lat=%d", v)) hit_lat_pa = v;
    if ($value$plusargs("perf_miss_lat=%d", v)) miss_lat_pa = v;
    if ($value$plusargs("n_rand=%d", v)) n_rand = v;
    if ($test$plusargs("perf_strict")) perf_strict = 1;
    if ($test$plusargs("verbose")) verbose = 1;
    if ($value$plusargs("mut=%d", v)) mut = v;
    buf_ptr = 64'h8000_0000;
    $display("tb_packet_reader: test=%s seed=%0d MAX_INFLIGHT=%0d FETCH_BURST=%0d CACHE_LINE_BYTES=%0d MAX_BURST=%0d knobs=%s",
             test_sel, seed_v, MAX_INFLIGHT, FETCH_BURST, CACHE_LINE_BYTES, MAX_BURST, knob_rand ? "random" : "easy");
    for (int i = 0; i < NDESC; i++) begin ent[i] = null; sh_tag[i] = TAG_INVALID; end
    knobs_easy();
    wait_cycles(5);
    if (want("t1"))  t1();
    if (want("t2"))  t2();
    if (want("t3"))  t3();
    if (want("t4") || want("t17")) t4();
    if (want("t5"))  t5();
    if (want("t6"))  t6();
    if (want("t7"))  t7();
    if (want("t8"))  t8();
    if (want("t9"))  t9();
    if (want("t10")) t10();
    if (want("t11")) t11();
    if (want("t12", 1)) t12();
    if (want("t13")) t13();
    if (want("t14")) t14();
    if (want("t15")) t15();
    if (want("t16")) t16();
    if (want("t18")) t18();
    if (want("rand")) trand();
    if (test_sel == "t20" || test_sel == "full" || test_sel == "all")
      $display("T3.20: skipped here (burst read through the real axi_mux + rtl_bram belongs to the lane testbench)");
    wait_cycles(20);
    $display("tests run: %0d, covergroups pkt %0.1f%% ar %0.1f%% wb %0.1f%%", tests_run,
             cg_pkt_i.get_inst_coverage(), cg_ar_i.get_inst_coverage(), cg_wb_i.get_inst_coverage());
    if (tests_run == 0) begin
      $display("TEST FAILED: no test selected (%s), errors=%0d", test_sel, errors + 1);
    end else if (errors == 0) begin
      $display("TEST PASSED errors=0");
    end else begin
      $display("TEST FAILED errors=%0d", errors);
    end
    $finish;
  end

  initial begin : watchdog
    wait (cyc > timeout_cycles);
    $display("TEST FAILED: timeout after %0d cycles, errors=%0d", cyc, errors + 1);
    $finish;
  end

endmodule
