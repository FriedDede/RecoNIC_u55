// kvs_dma_tb: self-checking block testbench for kvs_dma (spec V1).
//
// Written from doc/spec.md and doc/uarch.md (§7, §10, §11, §14), not from the RTL.
// Test plan: TESTPLAN.md (this folder). Run: run_tb.sh.
//
// Plusargs:
//   +test=<name>     one test, or "all" (default). Names: see run_test().
//   +seed=<n>        printed only; the RNG seed is vsim -sv_seed (run_tb.sh passes both).
//   +n=<n>           commands per direction in the random tests (default 300).
//   +timeout_us=<n>  watchdog (default 200000 us of simulated time).
//   +perf_enforce=0|1  enforce the P3-P6 rate thresholds (default: 1 when both
//                    MAX_OUTSTANDING_* >= 16, else 0 and the rates are only reported).
//   +verbose         print every command.
//   +aw_waits_w      slave asserts AWREADY for a burst only after its first W beat, in every
//                    test (the `awwait` test sets it for itself).
//
// Verdict: the last line is "TEST PASSED" or "TEST FAILED (<n> errors)".
`timescale 1ns/1ps

module kvs_dma_tb #(
  parameter int MAX_OUTSTANDING_RD = 16,
  parameter int MAX_OUTSTANDING_WR = 16,
  parameter int RD_FIFO_DEPTH      = 64,
  parameter int MAX_BURST          = 64,
  parameter int RD_CMD_Q_DEPTH     = 16,
  parameter int WR_CMD_Q_DEPTH     = 16,
  parameter int STS_DEPTH          = 32,
  parameter int RD_AR_CREDIT       = 0
);

  // ===========================================================================
  // Constants and types
  // ===========================================================================
  localparam int L_AW = kvs_pkg::MEM_ADDR_WIDTH;           // DM byte address width: fixed 32 (kvs_pkg stub)
  localparam int L_RSVD_W = 44 - L_AW;                     // command bits above the TAG field (ignored by the DUT)
  localparam longint unsigned L_TOP = 64'd1 << L_AW;       // end of the address space
  localparam longint unsigned L_HI  = (L_AW > 34) ? 64'h8_0000_0000 : 64'h0;  // moves the tests above bit 34 when wider
  localparam longint unsigned L_REGION = L_HI + 64'h4000_0000;  // random-test address region (below 4 GB: must not alias the other tests' regions at a 32-bit address)
  localparam int WM_NORM  = 0;   // N beats, tlast on beat N
  localparam int WM_EARLY = 1;   // tlast on beat k < N (A12: rest written with wstrb 0, INTERR)
  localparam int WM_MISS  = 2;   // no tlast on beat N, `extra` beats more, tlast on the last (A12: dropped, INTERR)
  localparam int WM_EOF0  = 3;   // EOF=0 command, N beats, no tlast (D-U4: no INTERR)
  localparam int SM_KVS   = 0;   // 1 KB aligned, BTT 8..1024 step 8
  localparam int SM_SMALL = 1;   // BTT 1..64
  localparam int SM_MULTI = 2;   // BTT 1..12288, 4 KB crossings

  typedef struct {
    int pct;        // probability of ready=1 in a normal cycle
    int stall_pm;   // per mille: start a long stall
    int stall_min;
    int stall_max;
    bit force_lo;
    int cnt;
  } rdy_t;

  typedef struct {
    logic [511:0] data;
    logic [63:0]  keep;
    logic         last;
    int           seq;     // write command this beat belongs to
  } wbeat_t;

  class dma_cmd;
    int              seq;
    bit              wr;
    logic [79:0]     word;
    logic [L_AW-1:0] saddr;
    int unsigned     btt;
    bit [3:0]        tag;
    bit              eof;
    longint unsigned base;       // saddr with the low 6 bits cleared (A13)
    int              nbeats;
    int              nbursts;
    int              bsz[$];     // expected burst sizes (beats), uarch §4 / §14 R1
    bit              unal;
    bit              is_null;
    byte unsigned    data[];     // read: expected bytes; write: stream bytes (nbeats*64)
    // write only
    int              wmode;
    int              k;          // WM_EARLY: beats carried by the stream
    int              extra;      // WM_MISS: extra beats after beat N
    byte unsigned    snap[];     // memory snapshot of the check window
    longint unsigned win_lo;
    int              win_len;
    int              ws_total;
    // runtime
    bit              slv, dec;
    int              b_seen;
    int              ws_taken;
    bit              done;
    longint          hs_cyc, first_ax_cyc, last_r_cyc, last_s_cyc, b_done_cyc, sts_cyc;
    function new();
      hs_cyc = -1; first_ax_cyc = -1; last_r_cyc = -1; last_s_cyc = -1; b_done_cyc = -1; sts_cyc = -1;
    endfunction
  endclass

  // ===========================================================================
  // DUT signals (prefilter_bd_wrapper port list, I1)
  // ===========================================================================
  logic         axi_clk = 1'b0;
  logic         axi_resetn = 1'b0;

  logic [L_AW-1:0] M00_AXI_1_araddr;
  logic [1:0]   M00_AXI_1_arburst;
  logic [3:0]   M00_AXI_1_arcache;
  logic [3:0]   M00_AXI_1_arid;
  logic [7:0]   M00_AXI_1_arlen;
  logic [2:0]   M00_AXI_1_arprot;
  logic         M00_AXI_1_arready;
  logic [2:0]   M00_AXI_1_arsize;
  logic [3:0]   M00_AXI_1_aruser;
  logic         M00_AXI_1_arvalid;
  logic [L_AW-1:0] M00_AXI_1_awaddr;
  logic [1:0]   M00_AXI_1_awburst;
  logic [3:0]   M00_AXI_1_awcache;
  logic [3:0]   M00_AXI_1_awid;
  logic [7:0]   M00_AXI_1_awlen;
  logic [2:0]   M00_AXI_1_awprot;
  logic         M00_AXI_1_awready;
  logic [2:0]   M00_AXI_1_awsize;
  logic [3:0]   M00_AXI_1_awuser;
  logic         M00_AXI_1_awvalid;
  logic         M00_AXI_1_bready;
  logic [1:0]   M00_AXI_1_bresp;
  logic         M00_AXI_1_bvalid;
  logic [511:0] M00_AXI_1_rdata;
  logic         M00_AXI_1_rlast;
  logic         M00_AXI_1_rready;
  logic [1:0]   M00_AXI_1_rresp;
  logic         M00_AXI_1_rvalid;
  logic [511:0] M00_AXI_1_wdata;
  logic         M00_AXI_1_wlast;
  logic         M00_AXI_1_wready;
  logic [63:0]  M00_AXI_1_wstrb;
  logic         M00_AXI_1_wvalid;

  logic [7:0]   m_axis_dm_mm2s_status_tdata;
  logic [0:0]   m_axis_dm_mm2s_status_tkeep;
  logic         m_axis_dm_mm2s_status_tlast;
  logic         m_axis_dm_mm2s_status_tready = 1'b0;
  logic         m_axis_dm_mm2s_status_tvalid;
  logic [511:0] m_axis_dm_mm2s_tdata;
  logic [63:0]  m_axis_dm_mm2s_tkeep;
  logic         m_axis_dm_mm2s_tlast;
  logic         m_axis_dm_mm2s_tready = 1'b0;
  logic         m_axis_dm_mm2s_tvalid;
  logic [7:0]   m_axis_dm_s2mm_status_tdata;
  logic [0:0]   m_axis_dm_s2mm_status_tkeep;
  logic         m_axis_dm_s2mm_status_tlast;
  logic         m_axis_dm_s2mm_status_tready = 1'b0;
  logic         m_axis_dm_s2mm_status_tvalid;
  logic [79:0]  s_axis_dm_mm2s_cmd_tdata = '0;
  logic         s_axis_dm_mm2s_cmd_tready;
  logic         s_axis_dm_mm2s_cmd_tvalid = 1'b0;
  logic [79:0]  s_axis_dm_s2mm_cmd_tdata = '0;
  logic         s_axis_dm_s2mm_cmd_tready;
  logic         s_axis_dm_s2mm_cmd_tvalid = 1'b0;
  logic [511:0] s_axis_dm_s2mm_tdata = '0;
  logic [63:0]  s_axis_dm_s2mm_tkeep = '0;
  logic         s_axis_dm_s2mm_tlast = 1'b0;
  logic         s_axis_dm_s2mm_tready;
  logic         s_axis_dm_s2mm_tvalid = 1'b0;

  always #2 axi_clk = ~axi_clk;   // 250 MHz

  // ===========================================================================
  // DUT
  // ===========================================================================
  kvs_dma #(
    .MAX_OUTSTANDING_RD (MAX_OUTSTANDING_RD),
    .MAX_OUTSTANDING_WR (MAX_OUTSTANDING_WR),
    .RD_FIFO_DEPTH      (RD_FIFO_DEPTH),
    .MAX_BURST          (MAX_BURST),
    .RD_CMD_Q_DEPTH     (RD_CMD_Q_DEPTH),
    .WR_CMD_Q_DEPTH     (WR_CMD_Q_DEPTH),
    .STS_DEPTH          (STS_DEPTH),
    .RD_AR_CREDIT       (RD_AR_CREDIT)
  ) dut (
    .M00_AXI_1_araddr             (M00_AXI_1_araddr),
    .M00_AXI_1_arburst            (M00_AXI_1_arburst),
    .M00_AXI_1_arcache            (M00_AXI_1_arcache),
    .M00_AXI_1_arid               (M00_AXI_1_arid),
    .M00_AXI_1_arlen              (M00_AXI_1_arlen),
    .M00_AXI_1_arprot             (M00_AXI_1_arprot),
    .M00_AXI_1_arready            (M00_AXI_1_arready),
    .M00_AXI_1_arsize             (M00_AXI_1_arsize),
    .M00_AXI_1_aruser             (M00_AXI_1_aruser),
    .M00_AXI_1_arvalid            (M00_AXI_1_arvalid),
    .M00_AXI_1_awaddr             (M00_AXI_1_awaddr),
    .M00_AXI_1_awburst            (M00_AXI_1_awburst),
    .M00_AXI_1_awcache            (M00_AXI_1_awcache),
    .M00_AXI_1_awid               (M00_AXI_1_awid),
    .M00_AXI_1_awlen              (M00_AXI_1_awlen),
    .M00_AXI_1_awprot             (M00_AXI_1_awprot),
    .M00_AXI_1_awready            (M00_AXI_1_awready),
    .M00_AXI_1_awsize             (M00_AXI_1_awsize),
    .M00_AXI_1_awuser             (M00_AXI_1_awuser),
    .M00_AXI_1_awvalid            (M00_AXI_1_awvalid),
    .M00_AXI_1_bready             (M00_AXI_1_bready),
    .M00_AXI_1_bresp              (M00_AXI_1_bresp),
    .M00_AXI_1_bvalid             (M00_AXI_1_bvalid),
    .M00_AXI_1_rdata              (M00_AXI_1_rdata),
    .M00_AXI_1_rlast              (M00_AXI_1_rlast),
    .M00_AXI_1_rready             (M00_AXI_1_rready),
    .M00_AXI_1_rresp              (M00_AXI_1_rresp),
    .M00_AXI_1_rvalid             (M00_AXI_1_rvalid),
    .M00_AXI_1_wdata              (M00_AXI_1_wdata),
    .M00_AXI_1_wlast              (M00_AXI_1_wlast),
    .M00_AXI_1_wready             (M00_AXI_1_wready),
    .M00_AXI_1_wstrb              (M00_AXI_1_wstrb),
    .M00_AXI_1_wvalid             (M00_AXI_1_wvalid),
    .axi_clk                      (axi_clk),
    .axi_resetn                   (axi_resetn),
    .m_axis_dm_mm2s_status_tdata  (m_axis_dm_mm2s_status_tdata),
    .m_axis_dm_mm2s_status_tkeep  (m_axis_dm_mm2s_status_tkeep),
    .m_axis_dm_mm2s_status_tlast  (m_axis_dm_mm2s_status_tlast),
    .m_axis_dm_mm2s_status_tready (m_axis_dm_mm2s_status_tready),
    .m_axis_dm_mm2s_status_tvalid (m_axis_dm_mm2s_status_tvalid),
    .m_axis_dm_mm2s_tdata         (m_axis_dm_mm2s_tdata),
    .m_axis_dm_mm2s_tkeep         (m_axis_dm_mm2s_tkeep),
    .m_axis_dm_mm2s_tlast         (m_axis_dm_mm2s_tlast),
    .m_axis_dm_mm2s_tready        (m_axis_dm_mm2s_tready),
    .m_axis_dm_mm2s_tvalid        (m_axis_dm_mm2s_tvalid),
    .m_axis_dm_s2mm_status_tdata  (m_axis_dm_s2mm_status_tdata),
    .m_axis_dm_s2mm_status_tkeep  (m_axis_dm_s2mm_status_tkeep),
    .m_axis_dm_s2mm_status_tlast  (m_axis_dm_s2mm_status_tlast),
    .m_axis_dm_s2mm_status_tready (m_axis_dm_s2mm_status_tready),
    .m_axis_dm_s2mm_status_tvalid (m_axis_dm_s2mm_status_tvalid),
    .s_axis_dm_mm2s_cmd_tdata     (s_axis_dm_mm2s_cmd_tdata),
    .s_axis_dm_mm2s_cmd_tready    (s_axis_dm_mm2s_cmd_tready),
    .s_axis_dm_mm2s_cmd_tvalid    (s_axis_dm_mm2s_cmd_tvalid),
    .s_axis_dm_s2mm_cmd_tdata     (s_axis_dm_s2mm_cmd_tdata),
    .s_axis_dm_s2mm_cmd_tready    (s_axis_dm_s2mm_cmd_tready),
    .s_axis_dm_s2mm_cmd_tvalid    (s_axis_dm_s2mm_cmd_tvalid),
    .s_axis_dm_s2mm_tdata         (s_axis_dm_s2mm_tdata),
    .s_axis_dm_s2mm_tkeep         (s_axis_dm_s2mm_tkeep),
    .s_axis_dm_s2mm_tlast         (s_axis_dm_s2mm_tlast),
    .s_axis_dm_s2mm_tready        (s_axis_dm_s2mm_tready),
    .s_axis_dm_s2mm_tvalid        (s_axis_dm_s2mm_tvalid)
  );

  // ===========================================================================
  // AXI4 slave + reference memory
  // ===========================================================================
  kvs_dma_axi_slave #(
    .MAX_BURST          (MAX_BURST),
    .MAX_OUTSTANDING_RD (MAX_OUTSTANDING_RD),
    .MAX_OUTSTANDING_WR (MAX_OUTSTANDING_WR)
  ) slv_inst (
    .aclk          (axi_clk),
    .aresetn       (axi_resetn),
    .s_axi_araddr  (M00_AXI_1_araddr),
    .s_axi_arburst (M00_AXI_1_arburst),
    .s_axi_arcache (M00_AXI_1_arcache),
    .s_axi_arid    (M00_AXI_1_arid),
    .s_axi_arlen   (M00_AXI_1_arlen),
    .s_axi_arprot  (M00_AXI_1_arprot),
    .s_axi_arsize  (M00_AXI_1_arsize),
    .s_axi_aruser  (M00_AXI_1_aruser),
    .s_axi_arvalid (M00_AXI_1_arvalid),
    .s_axi_arready (M00_AXI_1_arready),
    .s_axi_rdata   (M00_AXI_1_rdata),
    .s_axi_rresp   (M00_AXI_1_rresp),
    .s_axi_rlast   (M00_AXI_1_rlast),
    .s_axi_rvalid  (M00_AXI_1_rvalid),
    .s_axi_rready  (M00_AXI_1_rready),
    .s_axi_awaddr  (M00_AXI_1_awaddr),
    .s_axi_awburst (M00_AXI_1_awburst),
    .s_axi_awcache (M00_AXI_1_awcache),
    .s_axi_awid    (M00_AXI_1_awid),
    .s_axi_awlen   (M00_AXI_1_awlen),
    .s_axi_awprot  (M00_AXI_1_awprot),
    .s_axi_awsize  (M00_AXI_1_awsize),
    .s_axi_awuser  (M00_AXI_1_awuser),
    .s_axi_awvalid (M00_AXI_1_awvalid),
    .s_axi_awready (M00_AXI_1_awready),
    .s_axi_wdata   (M00_AXI_1_wdata),
    .s_axi_wstrb   (M00_AXI_1_wstrb),
    .s_axi_wlast   (M00_AXI_1_wlast),
    .s_axi_wvalid  (M00_AXI_1_wvalid),
    .s_axi_wready  (M00_AXI_1_wready),
    .s_axi_bresp   (M00_AXI_1_bresp),
    .s_axi_bvalid  (M00_AXI_1_bvalid),
    .s_axi_bready  (M00_AXI_1_bready)
  );

  // ===========================================================================
  // Testbench state
  // ===========================================================================
  longint  cyc = 0;            // updated with <= so every process sees one value per edge
  int      n_err = 0;
  string   cur_test = "init";
  bit      verbose = 1'b0;
  bit      perf_enforce;
  bit      g_aw_waits_w = 1'b0;   // +aw_waits_w

  dma_cmd  rd_cmds[int], wr_cmds[int];   // by sequence number (= acceptance order)
  dma_cmd  rd_drv_q[$], wr_drv_q[$];     // waiting to be driven
  int      rd_infl[int], wr_infl[int];   // generated, status not yet received
  int      rd_gen, rd_acc, rd_done, wr_gen, wr_acc, wr_done;
  int      rd_null_acc, rd_null_done;
  // monitor cursors
  int      ar_seq, ar_off, ar_bi, r_seq, r_off, s_seq, s_off, rst_seq;
  int      aw_seq, aw_off, aw_bi, w_seq, w_off, b_seq, b_bi, wst_seq;
  longint  r_glob, s_glob;

  wbeat_t  ws_q[$];
  wbeat_t  ws_cur;
  bit      ws_pause = 1'b0;
  int      ws_gap_pct = 0;
  int      cmd_gap_pct = 0;
  rdy_t    m_rc, rs_rc, wss_rc;

  // reset tracking
  int      rst_lo_n = 0, rst_hi_n = 0, last_rst_len = 0;

  // observation flags / statistics
  longint  rready_low_cyc, rd_cmd_bp_cyc, wr_cmd_bp_cyc;
  bit      p3_on = 1'b0;
  longint  m_first, m_last, m_cnt, wb_first, wb_last, wb_cnt;
  longint  rc_first, rc_last, rc_cnt, wc_first, wc_last, wc_cnt;
  longint  ar_first, ar_last, ar_cnt, aw_first, aw_last, aw_cnt;
  int      lat_rt_min, lat_rt_max;     // rlast hs -> tlast hs (tready=1 tests)
  longint  ar_pres_cyc, aw_pres_cyc;   // first cycle of the current AR / AW presentation (P9)

  // protocol-stability history (I7)
  logic          p_arv, p_arr, p_awv, p_awr, p_wv, p_wr, p_mv, p_mr, p_rsv, p_rsr, p_wsv, p_wsr;
  logic [59:0]   p_ar_pl, p_aw_pl;
  logic [576:0]  p_w_pl, p_m_pl;
  logic [9:0]    p_rs_pl, p_ws_pl;

  // ===========================================================================
  // Coverage
  // ===========================================================================
  covergroup cg_cmd with function sample(bit wr, int unsigned btt, bit unal, bit eof, int nbursts, bit x4k, int wmode);
    option.per_instance = 1;
    cp_dir : coverpoint wr;
    cp_btt : coverpoint btt {
      bins zero      = {0};
      bins b1_63     = {[1:63]};
      bins b64       = {64};
      bins b65_127   = {[65:127]};
      bins b128_1023 = {[128:1023]};
      bins b1024     = {1024};
      bins b1k_4k    = {[1025:4095]};
      bins b4096     = {4096};
      bins big       = {[4097:8388607]};
    }
    cp_mod : coverpoint (btt % 64) iff (btt != 0) {
      bins full = {0}; bins one = {1}; bins mid = {[2:62]}; bins max = {63};
    }
    cp_unal  : coverpoint unal;
    cp_eof   : coverpoint eof;
    cp_nburst: coverpoint nbursts { bins zero = {0}; bins one = {1}; bins two = {2}; bins many = {[3:1000000]}; }
    cp_x4k   : coverpoint x4k;
    cp_wmode : coverpoint wmode iff (wr) { bins norm = {WM_NORM}; bins early = {WM_EARLY}; bins miss = {WM_MISS}; bins eof0 = {WM_EOF0}; }
    x_dir_btt   : cross cp_dir, cp_btt;
    x_dir_nb    : cross cp_dir, cp_nburst;
    x_dir_x4k   : cross cp_dir, cp_x4k;
    x_dir_unal  : cross cp_dir, cp_unal;
  endgroup

  covergroup cg_burst with function sample(bit wr, int len, bit first);
    option.per_instance = 1;
    cp_dir  : coverpoint wr;
    cp_len  : coverpoint len { bins one = {0}; bins mid = {[1:62]}; bins max = {MAX_BURST - 1}; }
    cp_first: coverpoint first;
    x_dir_len : cross cp_dir, cp_len;
  endgroup

  covergroup cg_resp with function sample(bit wr, logic [1:0] resp);
    option.per_instance = 1;
    cp_dir  : coverpoint wr;
    cp_resp : coverpoint resp { bins okay = {0}; bins exokay = {1}; bins slverr = {2}; bins decerr = {3}; }
    x_dir_resp : cross cp_dir, cp_resp;
  endgroup

  covergroup cg_cycle with function sample(bit rready, bit m_stall, bit rcmd_bp, bit wcmd_bp,
                                           bit s2mm_wait, int rdo, int wro, bit rs_stall, bit ws_stall);
    option.per_instance = 1;
    cp_rready  : coverpoint rready;
    cp_m_stall : coverpoint m_stall;
    cp_rcmd_bp : coverpoint rcmd_bp;
    cp_wcmd_bp : coverpoint wcmd_bp;
    cp_s2mm    : coverpoint s2mm_wait;
    cp_rdo     : coverpoint rdo { bins zero = {0}; bins some = {[1:63]} with (item < MAX_OUTSTANDING_RD); bins max = {MAX_OUTSTANDING_RD}; }
    cp_wro     : coverpoint wro { bins zero = {0}; bins some = {[1:63]} with (item < MAX_OUTSTANDING_WR); bins max = {MAX_OUTSTANDING_WR}; }
    cp_rs_stall: coverpoint rs_stall;
    cp_ws_stall: coverpoint ws_stall;
  endgroup

  cg_cmd   cg_cmd_i   = new();
  cg_burst cg_burst_i = new();
  cg_resp  cg_resp_i  = new();
  cg_cycle cg_cycle_i = new();

  // ===========================================================================
  // Helpers
  // ===========================================================================
  function automatic void err(string s);
    n_err++;
    if (n_err <= 300) $display("[%0t] TB ERROR (%s, cyc %0d): %s", $time, cur_test, cyc, s);
    if (n_err == 300) $display("[%0t] TB: further errors are counted but not printed", $time);
    if (n_err == 2000) begin
      $display("[%0t] TB: 2000 errors, ending the run", $time);
      verdict();
      $finish;
    end
  endfunction

  function automatic void info(string s);
    $display("[%0t] TB (%s): %s", $time, cur_test, s);
  endfunction

  function automatic logic [63:0] keep_of(int unsigned btt);
    int r;
    r = int'(btt % 64);
    if (r == 0) return '1;
    return (64'd1 << r) - 64'd1;
  endfunction

  function automatic logic [79:0] mk_word(logic [L_AW-1:0] saddr, int unsigned btt, bit [3:0] tag, bit eof,
                                          bit typ, bit [5:0] dsa, bit drr, bit [L_RSVD_W-1:0] rsvd);
    logic [22:0] b;
    b = btt[22:0];
    return {rsvd, tag, saddr, drr, eof, dsa, typ, b};
  endfunction

  // Expected bursts (uarch §4 + §14 R1): first burst ends at the next MAX_BURST
  // boundary of the beat address, later bursts are MAX_BURST long, the last is the rest.
  function automatic void split(dma_cmd c);
    longint unsigned a;
    int rem, nb;
    bit first;
    c.bsz.delete();
    a = c.base >> 6;
    rem = c.nbeats;
    first = 1'b1;
    while (rem > 0) begin
      nb = first ? MAX_BURST - int'(a % MAX_BURST) : MAX_BURST;
      if (nb > rem) nb = rem;
      c.bsz.push_back(nb);
      a += nb;
      rem -= nb;
      first = 1'b0;
    end
    c.nbursts = c.bsz.size();
  endfunction

  function automatic dma_cmd new_cmd(bit wr, logic [L_AW-1:0] saddr, int unsigned btt, bit [3:0] tag,
                                     bit eof = 1'b1, bit typ = 1'b1, bit [5:0] dsa = '0,
                                     bit drr = 1'b0, bit [L_RSVD_W-1:0] rsvd = '0);
    dma_cmd c;
    c = new();
    c.wr      = wr;
    c.saddr   = saddr;
    c.btt     = btt;
    c.tag     = tag;
    c.eof     = eof;
    c.word    = mk_word(saddr, btt, tag, eof, typ, dsa, drr, rsvd);
    c.base    = longint'(saddr) & ~64'h3F;
    c.unal    = (saddr[5:0] != 6'd0);
    c.nbeats  = int'((btt + 63) / 64);
    c.is_null = (btt == 0);
    c.wmode   = WM_NORM;
    split(c);
    return c;
  endfunction

  function automatic bit x4k(dma_cmd c);
    if (c.nbeats == 0) return 1'b0;
    return ((c.base >> 12) != ((c.base + 64 * c.nbeats - 1) >> 12));
  endfunction

  // Address-range hazards: reads may overlap reads; a write window may overlap nothing in flight.
  function automatic bit overlaps(longint unsigned lo, longint unsigned hi, bit is_wr);
    dma_cmd c;
    foreach (wr_infl[s]) begin
      c = wr_cmds[s];
      if (lo < c.win_lo + c.win_len && c.win_lo < hi) return 1'b1;
    end
    if (is_wr) begin
      foreach (rd_infl[s]) begin
        c = rd_cmds[s];
        if (c.nbeats > 0 && lo < c.base + 64 * c.nbeats && c.base < hi) return 1'b1;
      end
    end
    return 1'b0;
  endfunction

  function automatic void rd_range(dma_cmd c, output longint unsigned lo, output longint unsigned hi);
    lo = c.base;
    hi = c.base + 64 * c.nbeats;
  endfunction

  function automatic void wr_window(dma_cmd c);
    c.win_lo  = c.base - 64;
    c.win_len = 64 * ((c.nbeats > 0) ? c.nbeats : 1) + 128;
  endfunction

  // ---------------------------------------------------------------------------
  // Command generation (pushes to the drivers)
  // ---------------------------------------------------------------------------
  function automatic void push_rd(dma_cmd c);
    c.seq  = rd_gen++;
    c.data = new[c.nbeats * 64];
    for (int i = 0; i < c.nbeats * 64; i++) c.data[i] = slv_inst.rd_byte(c.base + i);
    rd_cmds[c.seq] = c;
    rd_infl[c.seq] = 1;
    rd_drv_q.push_back(c);
    cg_cmd_i.sample(1'b0, c.btt, c.unal, c.eof, c.nbursts, x4k(c), WM_NORM);
    if (verbose) info($sformatf("gen RD #%0d saddr=%h btt=%0d tag=%0d eof=%0d beats=%0d bursts=%0d",
                                c.seq, c.saddr, c.btt, c.tag, c.eof, c.nbeats, c.nbursts));
  endfunction

  function automatic void push_wr(dma_cmd c, int wmode = WM_NORM, int k = 0, int extra = 0);
    wbeat_t b;
    int     nstream;
    c.seq   = wr_gen++;
    c.wmode = c.is_null ? WM_NORM : wmode;
    c.k     = k;
    c.extra = extra;
    c.data  = new[c.nbeats * 64];
    for (int i = 0; i < c.nbeats * 64; i++) c.data[i] = byte'($urandom);
    wr_window(c);
    c.snap = new[c.win_len];
    for (int i = 0; i < c.win_len; i++) c.snap[i] = slv_inst.rd_byte(c.win_lo + i);
    // stream beats
    case (c.wmode)
      WM_EARLY: nstream = c.k;
      WM_MISS:  nstream = c.nbeats + c.extra;
      default:  nstream = c.nbeats;
    endcase
    for (int j = 0; j < nstream; j++) begin
      for (int i = 0; i < 64; i++)
        b.data[8*i +: 8] = (j < c.nbeats) ? c.data[j*64 + i] : byte'($urandom);
      b.keep = (j == c.nbeats - 1) ? keep_of(c.btt) : '1;
      case (c.wmode)
        WM_EARLY: b.last = (j == c.k - 1);
        WM_MISS:  b.last = (j == nstream - 1);
        WM_EOF0:  b.last = 1'b0;
        default:  b.last = (j == c.nbeats - 1);
      endcase
      b.seq = c.seq;
      ws_q.push_back(b);
    end
    c.ws_total = nstream;
    wr_cmds[c.seq] = c;
    wr_infl[c.seq] = 1;
    wr_drv_q.push_back(c);
    cg_cmd_i.sample(1'b1, c.btt, c.unal, c.eof, c.nbursts, x4k(c), c.wmode);
    if (verbose) info($sformatf("gen WR #%0d saddr=%h btt=%0d tag=%0d eof=%0d beats=%0d bursts=%0d mode=%0d k=%0d extra=%0d",
                                c.seq, c.saddr, c.btt, c.tag, c.eof, c.nbeats, c.nbursts, c.wmode, c.k, c.extra));
  endfunction

  // Directed helpers
  function automatic dma_cmd rd(logic [L_AW-1:0] saddr, int unsigned btt, bit [3:0] tag = 4'd0, bit eof = 1'b1);
    dma_cmd c;
    c = new_cmd(1'b0, saddr, btt, tag, eof);
    push_rd(c);
    return c;
  endfunction

  function automatic dma_cmd wr(logic [L_AW-1:0] saddr, int unsigned btt, bit [3:0] tag = 4'd0, int wmode = WM_NORM,
                                int k = 0, int extra = 0, bit eof = 1'b1);
    dma_cmd c;
    c = new_cmd(1'b1, saddr, btt, tag, eof);
    push_wr(c, wmode, k, extra);
    return c;
  endfunction

  // ===========================================================================
  // Drivers
  // ===========================================================================
  function automatic bit rdy_step(ref rdy_t c);
    if (c.force_lo) return 1'b0;
    if (c.cnt > 0) begin
      c.cnt--;
      return 1'b0;
    end
    if (c.stall_pm > 0 && $urandom_range(999) < c.stall_pm) begin
      c.cnt = $urandom_range(c.stall_max, c.stall_min);
      return 1'b0;
    end
    return ($urandom_range(99) < c.pct);
  endfunction

  always @(posedge axi_clk) cyc <= cyc + 1;

  // read command driver (valid held until handshake, data stable)
  always @(posedge axi_clk) begin : drv_rd_cmd
    bit busy;
    if (!axi_resetn) begin
      s_axis_dm_mm2s_cmd_tvalid <= 1'b0;
    end else begin
      busy = s_axis_dm_mm2s_cmd_tvalid && !s_axis_dm_mm2s_cmd_tready;
      if (s_axis_dm_mm2s_cmd_tvalid && s_axis_dm_mm2s_cmd_tready) void'(rd_drv_q.pop_front());
      if (!busy) begin
        if (rd_drv_q.size() > 0 && $urandom_range(99) >= cmd_gap_pct) begin
          s_axis_dm_mm2s_cmd_tvalid <= 1'b1;
          s_axis_dm_mm2s_cmd_tdata  <= rd_drv_q[0].word;
        end else begin
          s_axis_dm_mm2s_cmd_tvalid <= 1'b0;
        end
      end
    end
  end

  // write command driver
  always @(posedge axi_clk) begin : drv_wr_cmd
    bit busy;
    if (!axi_resetn) begin
      s_axis_dm_s2mm_cmd_tvalid <= 1'b0;
    end else begin
      busy = s_axis_dm_s2mm_cmd_tvalid && !s_axis_dm_s2mm_cmd_tready;
      if (s_axis_dm_s2mm_cmd_tvalid && s_axis_dm_s2mm_cmd_tready) void'(wr_drv_q.pop_front());
      if (!busy) begin
        if (wr_drv_q.size() > 0 && $urandom_range(99) >= cmd_gap_pct) begin
          s_axis_dm_s2mm_cmd_tvalid <= 1'b1;
          s_axis_dm_s2mm_cmd_tdata  <= wr_drv_q[0].word;
        end else begin
          s_axis_dm_s2mm_cmd_tvalid <= 1'b0;
        end
      end
    end
  end

  // write stream source: beats are queued at command generation, so data is
  // offered before the command is accepted (F15 must hold it off).
  always @(posedge axi_clk) begin : drv_ws
    bit busy;
    if (!axi_resetn) begin
      s_axis_dm_s2mm_tvalid <= 1'b0;
    end else begin
      busy = s_axis_dm_s2mm_tvalid && !s_axis_dm_s2mm_tready;
      if (s_axis_dm_s2mm_tvalid && s_axis_dm_s2mm_tready) void'(ws_q.pop_front());
      if (!busy) begin
        if (ws_q.size() > 0 && !ws_pause && $urandom_range(99) >= ws_gap_pct) begin
          s_axis_dm_s2mm_tvalid <= 1'b1;
          s_axis_dm_s2mm_tdata  <= ws_q[0].data;
          s_axis_dm_s2mm_tkeep  <= ws_q[0].keep;
          s_axis_dm_s2mm_tlast  <= ws_q[0].last;
          ws_cur                <= ws_q[0];
        end else begin
          s_axis_dm_s2mm_tvalid <= 1'b0;
        end
      end
    end
  end

  // sinks
  always @(posedge axi_clk) begin : drv_rdy
    if (!axi_resetn) begin
      m_axis_dm_mm2s_tready        <= 1'b0;
      m_axis_dm_mm2s_status_tready <= 1'b0;
      m_axis_dm_s2mm_status_tready <= 1'b0;
    end else begin
      m_axis_dm_mm2s_tready        <= rdy_step(m_rc);
      m_axis_dm_mm2s_status_tready <= rdy_step(rs_rc);
      m_axis_dm_s2mm_status_tready <= rdy_step(wss_rc);
    end
  end

  // ===========================================================================
  // Monitors / scoreboard
  // ===========================================================================
  function automatic void meas(ref longint f, ref longint l, ref longint n);
    if (n == 0) f = cyc;
    l = cyc;
    n++;
  endfunction

  function automatic void chk_rst_out(string when);
    logic [10:0] v;
    v = {M00_AXI_1_arvalid, M00_AXI_1_awvalid, M00_AXI_1_wvalid, m_axis_dm_mm2s_tvalid,
         m_axis_dm_mm2s_status_tvalid, m_axis_dm_s2mm_status_tvalid, s_axis_dm_mm2s_cmd_tready,
         s_axis_dm_s2mm_cmd_tready, s_axis_dm_s2mm_tready, M00_AXI_1_rready, M00_AXI_1_bready};
    if (v !== '0)
      err($sformatf("F17 %s: {arvalid,awvalid,wvalid,mm2s tvalid,rd sts tvalid,wr sts tvalid,rd cmd tready,wr cmd tready,s2mm tready,rready,bready} = %b, expected all 0",
                    when, v));
  endfunction

  function automatic void skip_rd_nulls(ref int seq, input int off);
    while (off == 0 && seq < rd_acc && rd_cmds[seq].nbeats == 0) seq++;
  endfunction

  function automatic void skip_wr_nulls(ref int seq, input int off);
    while (off == 0 && seq < wr_acc && wr_cmds[seq].nbeats == 0) seq++;
  endfunction

  // ---------------- read status (checked before this cycle's stream beat: A9) ----
  function automatic void mon_rd_status();
    dma_cmd     c;
    logic [7:0] exp;
    bit         ie;
    if (!(m_axis_dm_mm2s_status_tvalid && m_axis_dm_mm2s_status_tready)) return;
    if (m_axis_dm_mm2s_status_tkeep !== 1'b1 || m_axis_dm_mm2s_status_tlast !== 1'b1)
      err($sformatf("F16: read status tkeep=%b tlast=%b, expected 1/1",
                    m_axis_dm_mm2s_status_tkeep, m_axis_dm_mm2s_status_tlast));
    if (rst_seq >= rd_acc) begin
      err($sformatf("read status %h with no outstanding read command (F6)", m_axis_dm_mm2s_status_tdata));
      return;
    end
    c = rd_cmds[rst_seq];
    skip_rd_nulls(s_seq, s_off);
    if (!(s_seq > rst_seq))
      err($sformatf("A9: read status of cmd #%0d (saddr=%h btt=%0d) before its last stream beat (stream at cmd #%0d beat %0d)",
                    c.seq, c.saddr, c.btt, s_seq, s_off));
    ie  = c.unal || c.is_null;
    exp = {!(ie || c.slv || c.dec), c.slv, c.dec, ie, c.tag};
    if (m_axis_dm_mm2s_status_tdata !== exp)
      err($sformatf("F6: read status cmd #%0d (saddr=%h btt=%0d tag=%0d): got %h expected %h",
                    c.seq, c.saddr, c.btt, c.tag, m_axis_dm_mm2s_status_tdata, exp));
    c.sts_cyc = cyc;
    c.done    = 1'b1;
    c.data.delete();
    rd_infl.delete(rst_seq);
    if (c.is_null) rd_null_done++;
    rst_seq++;
    rd_done++;
  endfunction

  // ---------------- read stream ----------------------------------------------
  function automatic void mon_stream();
    dma_cmd      c;
    bit          last, el;
    logic [63:0] ek;
    int          bad;
    if (!(m_axis_dm_mm2s_tvalid && m_axis_dm_mm2s_tready)) return;
    meas(m_first, m_last, m_cnt);
    skip_rd_nulls(s_seq, s_off);
    if (s_seq >= rd_acc) begin
      err($sformatf("read stream beat with no pending read command (tlast=%b tkeep=%h)",
                    m_axis_dm_mm2s_tlast, m_axis_dm_mm2s_tkeep));
      s_glob++;
      return;
    end
    c = rd_cmds[s_seq];
    if (s_glob >= r_glob)
      err($sformatf("F5: stream beat %0d of cmd #%0d leaves before its R beat (stream beats %0d, R beats received %0d)",
                    s_off, c.seq, s_glob + 1, r_glob));
    last = (s_off == c.nbeats - 1);
    ek   = last ? keep_of(c.btt) : '1;
    el   = last && c.eof;
    if (m_axis_dm_mm2s_tkeep !== ek)
      err($sformatf("F4: cmd #%0d (saddr=%h btt=%0d) beat %0d/%0d tkeep=%h expected %h",
                    c.seq, c.saddr, c.btt, s_off, c.nbeats, m_axis_dm_mm2s_tkeep, ek));
    if (m_axis_dm_mm2s_tlast !== el)
      err($sformatf("F4/F20: cmd #%0d (saddr=%h btt=%0d eof=%0d) beat %0d/%0d tlast=%b expected %b",
                    c.seq, c.saddr, c.btt, c.eof, s_off, c.nbeats, m_axis_dm_mm2s_tlast, el));
    bad = -1;
    for (int i = 0; i < 64; i++)
      if (ek[i] && m_axis_dm_mm2s_tdata[8*i +: 8] !== c.data[s_off*64 + i]) begin
        bad = i;
        break;
      end
    if (bad >= 0)
      err($sformatf("F4: cmd #%0d (saddr=%h btt=%0d) beat %0d data mismatch at byte %0d (addr %h): got %h expected %h",
                    c.seq, c.saddr, c.btt, s_off, bad, c.base + s_off*64 + bad,
                    m_axis_dm_mm2s_tdata[8*bad +: 8], c.data[s_off*64 + bad]));
    s_glob++;
    s_off++;
    if (last) begin
      c.last_s_cyc = cyc;
      if (c.last_r_cyc >= 0) begin
        if (cyc - c.last_r_cyc < lat_rt_min) lat_rt_min = int'(cyc - c.last_r_cyc);
        if (cyc - c.last_r_cyc > lat_rt_max) lat_rt_max = int'(cyc - c.last_r_cyc);
      end
      s_seq++;
      s_off = 0;
      skip_rd_nulls(s_seq, s_off);
    end
  endfunction

  // ---------------- AR (F3) ----------------------------------------------------
  function automatic void mon_ar();
    dma_cmd          c;
    longint unsigned ea;
    int              enb;
    if (!(M00_AXI_1_arvalid && M00_AXI_1_arready)) return;
    meas(ar_first, ar_last, ar_cnt);
    cg_burst_i.sample(1'b0, int'(M00_AXI_1_arlen), ar_off == 0);
    skip_rd_nulls(ar_seq, ar_off);
    if (ar_seq >= rd_acc) begin
      err($sformatf("AR addr=%h len=%0d with no pending read command", M00_AXI_1_araddr, M00_AXI_1_arlen));
      return;
    end
    c   = rd_cmds[ar_seq];
    ea  = c.base + 64 * longint'(ar_off);
    enb = c.bsz[ar_bi];
    if (longint'(M00_AXI_1_araddr) != ea || int'(M00_AXI_1_arlen) + 1 != enb)
      err($sformatf("F3: read cmd #%0d (saddr=%h btt=%0d) burst %0d: AR addr=%h len+1=%0d, expected addr=%h len+1=%0d",
                    c.seq, c.saddr, c.btt, ar_bi, M00_AXI_1_araddr, int'(M00_AXI_1_arlen) + 1, ea, enb));
    if (ar_off == 0) c.first_ax_cyc = ar_pres_cyc;   // P9: cmd hs -> arvalid
    ar_off += enb;
    ar_bi++;
    if (ar_off >= c.nbeats) begin
      ar_seq++;
      ar_off = 0;
      ar_bi  = 0;
    end
  endfunction

  // ---------------- R ------------------------------------------------------------
  function automatic void mon_r();
    dma_cmd c;
    if (!(M00_AXI_1_rvalid && M00_AXI_1_rready)) return;
    cg_resp_i.sample(1'b0, M00_AXI_1_rresp);
    r_glob++;
    skip_rd_nulls(r_seq, r_off);
    if (r_seq >= rd_acc) begin
      err("R beat with no pending read command");
      return;
    end
    c = rd_cmds[r_seq];
    if (M00_AXI_1_rresp === 2'b10) c.slv = 1'b1;
    if (M00_AXI_1_rresp === 2'b11) c.dec = 1'b1;
    r_off++;
    if (r_off >= c.nbeats) begin
      c.last_r_cyc = cyc;
      r_seq++;
      r_off = 0;
    end
  endfunction

  // ---------------- write memory check (F8, F9, F19) -----------------------------
  function automatic void chk_mem(dma_cmd c);
    longint unsigned wl, a;
    byte unsigned    e, act;
    int              nbad;
    string           where;
    wl   = (c.wmode == WM_EARLY) ? 64 * c.k : c.btt;
    nbad = 0;
    for (int o = 0; o < c.win_len; o++) begin
      a = c.win_lo + o;
      if (a >= c.base && a < c.base + wl) begin
        e = c.data[a - c.base];
        where = "written byte";
      end else begin
        e = c.snap[o];
        where = (a < c.base) ? "canary before SADDR" : "canary after the written bytes (F9/F19)";
      end
      act = slv_inst.rd_byte(a);
      if (act !== e) begin
        nbad++;
        if (nbad <= 3)
          err($sformatf("F8/F9: write cmd #%0d (saddr=%h btt=%0d mode=%0d k=%0d) memory %h (%s): got %h expected %h",
                        c.seq, c.saddr, c.btt, c.wmode, c.k, a, where, act, e));
      end
    end
    if (nbad > 3) err($sformatf("write cmd #%0d: %0d bad bytes in total", c.seq, nbad));
  endfunction

  // ---------------- write status (checked before this cycle's B: F10) -----------
  function automatic void mon_wr_status();
    dma_cmd     c;
    logic [7:0] exp;
    bit         ie;
    if (!(m_axis_dm_s2mm_status_tvalid && m_axis_dm_s2mm_status_tready)) return;
    if (m_axis_dm_s2mm_status_tkeep !== 1'b1 || m_axis_dm_s2mm_status_tlast !== 1'b1)
      err($sformatf("F16: write status tkeep=%b tlast=%b, expected 1/1",
                    m_axis_dm_s2mm_status_tkeep, m_axis_dm_s2mm_status_tlast));
    if (wst_seq >= wr_acc) begin
      err($sformatf("write status %h with no outstanding write command", m_axis_dm_s2mm_status_tdata));
      return;
    end
    c = wr_cmds[wst_seq];
    if (c.b_seen != c.nbursts)
      err($sformatf("F10: write status of cmd #%0d (saddr=%h btt=%0d) after %0d of %0d B responses",
                    c.seq, c.saddr, c.btt, c.b_seen, c.nbursts));
    if (c.wmode == WM_MISS) begin
      if (c.ws_taken < c.nbeats)
        err($sformatf("write status of cmd #%0d before its %0d stream beats were taken (%0d)", c.seq, c.nbeats, c.ws_taken));
    end else if (c.ws_taken != c.ws_total) begin
      err($sformatf("write status of cmd #%0d with %0d of %0d stream beats taken", c.seq, c.ws_taken, c.ws_total));
    end
    ie  = c.unal || c.is_null || c.wmode == WM_EARLY || c.wmode == WM_MISS;
    exp = {!(ie || c.slv || c.dec), c.slv, c.dec, ie, c.tag};
    if (m_axis_dm_s2mm_status_tdata !== exp)
      err($sformatf("F6/F10: write status cmd #%0d (saddr=%h btt=%0d tag=%0d mode=%0d): got %h expected %h",
                    c.seq, c.saddr, c.btt, c.tag, c.wmode, m_axis_dm_s2mm_status_tdata, exp));
    chk_mem(c);
    c.sts_cyc = cyc;
    c.done    = 1'b1;
    c.data.delete();
    c.snap.delete();
    wr_infl.delete(wst_seq);
    wst_seq++;
    wr_done++;
  endfunction

  // ---------------- AW (F3) ----------------------------------------------------
  function automatic void mon_aw();
    dma_cmd          c;
    longint unsigned ea;
    int              enb;
    if (!(M00_AXI_1_awvalid && M00_AXI_1_awready)) return;
    meas(aw_first, aw_last, aw_cnt);
    cg_burst_i.sample(1'b1, int'(M00_AXI_1_awlen), aw_off == 0);
    skip_wr_nulls(aw_seq, aw_off);
    if (aw_seq >= wr_acc) begin
      err($sformatf("AW addr=%h len=%0d with no pending write command", M00_AXI_1_awaddr, M00_AXI_1_awlen));
      return;
    end
    c   = wr_cmds[aw_seq];
    ea  = c.base + 64 * longint'(aw_off);
    enb = c.bsz[aw_bi];
    if (longint'(M00_AXI_1_awaddr) != ea || int'(M00_AXI_1_awlen) + 1 != enb)
      err($sformatf("F3: write cmd #%0d (saddr=%h btt=%0d) burst %0d: AW addr=%h len+1=%0d, expected addr=%h len+1=%0d",
                    c.seq, c.saddr, c.btt, aw_bi, M00_AXI_1_awaddr, int'(M00_AXI_1_awlen) + 1, ea, enb));
    if (aw_off == 0) c.first_ax_cyc = aw_pres_cyc;   // P9: cmd hs -> awvalid
    aw_off += enb;
    aw_bi++;
    if (aw_off >= c.nbeats) begin
      aw_seq++;
      aw_off = 0;
      aw_bi  = 0;
    end
  endfunction

  // ---------------- W (F8, F9, F19) --------------------------------------------
  function automatic void mon_w();
    dma_cmd      c;
    bit          pad, last;
    logic [63:0] es;
    int          bad;
    if (!(M00_AXI_1_wvalid && M00_AXI_1_wready)) return;
    meas(wb_first, wb_last, wb_cnt);
    skip_wr_nulls(w_seq, w_off);
    if (w_seq >= wr_acc) begin
      err("W beat with no pending write command");
      return;
    end
    c    = wr_cmds[w_seq];
    pad  = (c.wmode == WM_EARLY && w_off >= c.k);
    last = (w_off == c.nbeats - 1);
    es   = pad ? '0 : (last ? keep_of(c.btt) : '1);
    if (M00_AXI_1_wstrb !== es)
      err($sformatf("F9/F19: write cmd #%0d (saddr=%h btt=%0d mode=%0d) beat %0d/%0d wstrb=%h expected %h",
                    c.seq, c.saddr, c.btt, c.wmode, w_off, c.nbeats, M00_AXI_1_wstrb, es));
    if (!pad) begin
      bad = -1;
      for (int i = 0; i < 64; i++)
        if (es[i] && M00_AXI_1_wdata[8*i +: 8] !== c.data[w_off*64 + i]) begin
          bad = i;
          break;
        end
      if (bad >= 0)
        err($sformatf("F8: write cmd #%0d beat %0d wdata byte %0d: got %h expected %h",
                      c.seq, w_off, bad, M00_AXI_1_wdata[8*bad +: 8], c.data[w_off*64 + bad]));
    end
    w_off++;
    if (last) begin
      w_seq++;
      w_off = 0;
    end
  endfunction

  // ---------------- B ------------------------------------------------------------
  function automatic void mon_b();
    dma_cmd c;
    if (!(M00_AXI_1_bvalid && M00_AXI_1_bready)) return;
    cg_resp_i.sample(1'b1, M00_AXI_1_bresp);
    skip_wr_nulls(b_seq, b_bi);
    if (b_seq >= wr_acc) begin
      err("B with no pending write command");
      return;
    end
    c = wr_cmds[b_seq];
    if (M00_AXI_1_bresp === 2'b10) c.slv = 1'b1;
    if (M00_AXI_1_bresp === 2'b11) c.dec = 1'b1;
    c.b_seen++;
    b_bi++;
    if (b_bi >= c.nbursts) begin
      c.b_done_cyc = cyc;
      b_seq++;
      b_bi = 0;
    end
  endfunction

  // ---------------- write stream intake (F15) ------------------------------------
  function automatic void mon_s2mm();
    if (!(s_axis_dm_s2mm_tvalid && s_axis_dm_s2mm_tready)) return;
    if (ws_cur.seq >= wr_acc) begin
      err($sformatf("F15: write stream beat of cmd #%0d taken, but only %0d write commands accepted",
                    ws_cur.seq, wr_acc));
      return;
    end
    wr_cmds[ws_cur.seq].ws_taken++;
  endfunction

  // ---------------- per-cycle -----------------------------------------------------
  `define TB_STABLE(NAME, V, R, PL, PV, PR, PPL) \
    if (PV && !PR) begin \
      if (V !== 1'b1) err({NAME, ": valid dropped before ready (I7)"}); \
      else if (PL !== PPL) err({NAME, ": payload changed while valid && !ready (I7)"}); \
    end \
    PV = V; PR = R; PPL = PL;

  task automatic mon_cycle();
    logic [59:0]  ar_pl, aw_pl;
    logic [576:0] w_pl, m_pl;
    logic [9:0]   rs_pl, ws_pl;
    dma_cmd       c;

    // I7: valid held until ready, payload stable (all DUT outputs with a handshake)
    ar_pl = {M00_AXI_1_araddr, M00_AXI_1_arlen, M00_AXI_1_arsize, M00_AXI_1_arburst, M00_AXI_1_arcache,
             M00_AXI_1_arprot, M00_AXI_1_aruser, M00_AXI_1_arid};
    aw_pl = {M00_AXI_1_awaddr, M00_AXI_1_awlen, M00_AXI_1_awsize, M00_AXI_1_awburst, M00_AXI_1_awcache,
             M00_AXI_1_awprot, M00_AXI_1_awuser, M00_AXI_1_awid};
    w_pl  = {M00_AXI_1_wdata, M00_AXI_1_wstrb, M00_AXI_1_wlast};
    m_pl  = {m_axis_dm_mm2s_tdata, m_axis_dm_mm2s_tkeep, m_axis_dm_mm2s_tlast};
    rs_pl = {m_axis_dm_mm2s_status_tdata, m_axis_dm_mm2s_status_tkeep, m_axis_dm_mm2s_status_tlast};
    ws_pl = {m_axis_dm_s2mm_status_tdata, m_axis_dm_s2mm_status_tkeep, m_axis_dm_s2mm_status_tlast};
    // start of an AR/AW presentation (valid not held over from an unaccepted previous cycle)
    if (M00_AXI_1_arvalid && !(p_arv && !p_arr)) ar_pres_cyc = cyc;
    if (M00_AXI_1_awvalid && !(p_awv && !p_awr)) aw_pres_cyc = cyc;
    `TB_STABLE("AR", M00_AXI_1_arvalid, M00_AXI_1_arready, ar_pl, p_arv, p_arr, p_ar_pl)
    `TB_STABLE("AW", M00_AXI_1_awvalid, M00_AXI_1_awready, aw_pl, p_awv, p_awr, p_aw_pl)
    `TB_STABLE("W", M00_AXI_1_wvalid, M00_AXI_1_wready, w_pl, p_wv, p_wr, p_w_pl)
    `TB_STABLE("m_axis_dm_mm2s", m_axis_dm_mm2s_tvalid, m_axis_dm_mm2s_tready, m_pl, p_mv, p_mr, p_m_pl)
    `TB_STABLE("mm2s status", m_axis_dm_mm2s_status_tvalid, m_axis_dm_mm2s_status_tready, rs_pl, p_rsv, p_rsr, p_rs_pl)
    `TB_STABLE("s2mm status", m_axis_dm_s2mm_status_tvalid, m_axis_dm_s2mm_status_tready, ws_pl, p_wsv, p_wsr, p_ws_pl)

    if ($isunknown({M00_AXI_1_arvalid, M00_AXI_1_awvalid, M00_AXI_1_wvalid, M00_AXI_1_rready, M00_AXI_1_bready,
                    m_axis_dm_mm2s_tvalid, m_axis_dm_mm2s_status_tvalid, m_axis_dm_s2mm_status_tvalid,
                    s_axis_dm_mm2s_cmd_tready, s_axis_dm_s2mm_cmd_tready, s_axis_dm_s2mm_tready}))
      err("X/Z on a DUT valid/ready output");

    // F13 / P3 / credit mode (rready samples the state after the previous edge)
    if (rst_hi_n > 3 && !M00_AXI_1_rready) begin
      rready_low_cyc++;
      if (RD_AR_CREDIT != 0)
        err("D9/F13: credit mode but rready is low");
      else if (r_glob - s_glob < longint'(RD_FIFO_DEPTH - (rd_null_acc - rd_null_done)))
        err($sformatf("F13: rready low with only %0d beats buffered (R beats %0d - stream beats %0d), RD_FIFO_DEPTH=%0d",
                      r_glob - s_glob, r_glob, s_glob, RD_FIFO_DEPTH));
      if (p3_on) err("P3: rready low during the ideal-slave read test");
    end

    // command handshakes (F1)
    if (s_axis_dm_mm2s_cmd_tvalid && !s_axis_dm_mm2s_cmd_tready) rd_cmd_bp_cyc++;
    if (s_axis_dm_s2mm_cmd_tvalid && !s_axis_dm_s2mm_cmd_tready) wr_cmd_bp_cyc++;
    if (s_axis_dm_mm2s_cmd_tvalid && s_axis_dm_mm2s_cmd_tready) begin
      meas(rc_first, rc_last, rc_cnt);
      if (rd_acc >= rd_gen) err("read command handshake with no command generated (TB)");
      else begin
        c = rd_cmds[rd_acc];
        if (s_axis_dm_mm2s_cmd_tdata !== c.word) err("read command word on the bus differs from the generated one (TB)");
        c.hs_cyc = cyc;
        if (c.is_null) rd_null_acc++;
        rd_acc++;
      end
    end
    if (s_axis_dm_s2mm_cmd_tvalid && s_axis_dm_s2mm_cmd_tready) begin
      meas(wc_first, wc_last, wc_cnt);
      if (wr_acc >= wr_gen) err("write command handshake with no command generated (TB)");
      else begin
        c = wr_cmds[wr_acc];
        if (s_axis_dm_s2mm_cmd_tdata !== c.word) err("write command word on the bus differs from the generated one (TB)");
        c.hs_cyc = cyc;
        wr_acc++;
      end
    end

    // read side: status before stream (A9), stream before R (F5)
    mon_rd_status();
    mon_stream();
    mon_ar();
    mon_r();
    // write side: status before B (F10)
    mon_wr_status();
    mon_aw();
    mon_w();
    mon_b();
    mon_s2mm();

    cg_cycle_i.sample(M00_AXI_1_rready, m_axis_dm_mm2s_tvalid && !m_axis_dm_mm2s_tready,
                      s_axis_dm_mm2s_cmd_tvalid && !s_axis_dm_mm2s_cmd_tready,
                      s_axis_dm_s2mm_cmd_tvalid && !s_axis_dm_s2mm_cmd_tready,
                      s_axis_dm_s2mm_tvalid && !s_axis_dm_s2mm_tready,
                      slv_inst.rd_out, slv_inst.wr_out,
                      m_axis_dm_mm2s_status_tvalid && !m_axis_dm_mm2s_status_tready,
                      m_axis_dm_s2mm_status_tvalid && !m_axis_dm_s2mm_status_tready);
  endtask

  always @(posedge axi_clk) begin : mon
    if (!axi_resetn) begin
      rst_lo_n++;
      rst_hi_n = 0;
      // §14 R8: outputs low 1 cycle after the reset falls; the state after the
      // 2nd reset edge is sampled at the 3rd.
      if (rst_lo_n >= 3) chk_rst_out("during reset");
      p_arv = 0; p_awv = 0; p_wv = 0; p_mv = 0; p_rsv = 0; p_wsv = 0;
    end else begin
      if (rst_lo_n > 0) begin
        last_rst_len = rst_lo_n;
        rst_lo_n     = 0;
      end
      rst_hi_n++;
      // uarch §11 F17: still low until 1 cycle after the first edge with reset high
      if (rst_hi_n <= 2 && last_rst_len >= 2) chk_rst_out("first cycles after reset release");
      mon_cycle();
    end
  end

  // ===========================================================================
  // Test infrastructure
  // ===========================================================================
  function automatic void tb_flush();
    rd_cmds.delete(); wr_cmds.delete(); rd_drv_q.delete(); wr_drv_q.delete();
    rd_infl.delete(); wr_infl.delete(); ws_q.delete();
    rd_gen = 0; rd_acc = 0; rd_done = 0; wr_gen = 0; wr_acc = 0; wr_done = 0;
    rd_null_acc = 0; rd_null_done = 0;
    ar_seq = 0; ar_off = 0; ar_bi = 0; r_seq = 0; r_off = 0; s_seq = 0; s_off = 0; rst_seq = 0;
    aw_seq = 0; aw_off = 0; aw_bi = 0; w_seq = 0; w_off = 0; b_seq = 0; b_bi = 0; wst_seq = 0;
    r_glob = 0; s_glob = 0;
  endfunction

  function automatic void meas_reset();
    m_first = 0; m_last = 0; m_cnt = 0; wb_first = 0; wb_last = 0; wb_cnt = 0;
    rc_first = 0; rc_last = 0; rc_cnt = 0; wc_first = 0; wc_last = 0; wc_cnt = 0;
    ar_first = 0; ar_last = 0; ar_cnt = 0; aw_first = 0; aw_last = 0; aw_cnt = 0;
    rready_low_cyc = 0; rd_cmd_bp_cyc = 0; wr_cmd_bp_cyc = 0;
    lat_rt_min = 1 << 30; lat_rt_max = -1;
  endfunction

  function automatic real rate(longint f, longint l, longint n);
    if (n == 0) return 0.0;
    return real'(n) / real'(l - f + 1);
  endfunction

  function automatic void set_rdy(ref rdy_t r, input int pct, input int stall_pm = 0,
                                  input int smin = 16, input int smax = 200);
    r.pct = pct; r.stall_pm = stall_pm; r.stall_min = smin; r.stall_max = smax; r.force_lo = 1'b0; r.cnt = 0;
  endfunction

  function automatic void cfg_ideal();
    slv_inst.ar_ready_pct = 100; slv_inst.aw_ready_pct = 100; slv_inst.w_ready_pct = 100;
    slv_inst.rd_lat_min = 0; slv_inst.rd_lat_max = 0; slv_inst.wr_lat_min = 0; slv_inst.wr_lat_max = 0;
    slv_inst.r_gap_pct = 0; slv_inst.slv_max_rd = 64; slv_inst.slv_max_wr = 64;
    slv_inst.rd_err_pct = 0; slv_inst.wr_err_pct = 0; slv_inst.exokay_pct = 0;
    slv_inst.hold_r = 1'b0; slv_inst.hold_b = 1'b0;
    slv_inst.aw_waits_w = g_aw_waits_w;
    set_rdy(m_rc, 100); set_rdy(rs_rc, 100); set_rdy(wss_rc, 100);
    cmd_gap_pct = 0; ws_gap_pct = 0; ws_pause = 1'b0;
  endfunction

  // Random slave/sink/source behaviour; lat_max bounds the AXI latencies.
  function automatic void cfg_random(int lat_max);
    int sel[3];
    sel = '{100, 70, 30};
    cfg_ideal();
    slv_inst.ar_ready_pct = sel[$urandom_range(2)];
    slv_inst.aw_ready_pct = sel[$urandom_range(2)];
    slv_inst.w_ready_pct  = sel[$urandom_range(2)];
    slv_inst.rd_lat_min   = 0;
    slv_inst.rd_lat_max   = $urandom_range(lat_max);
    slv_inst.wr_lat_min   = 0;
    slv_inst.wr_lat_max   = $urandom_range(lat_max);
    slv_inst.r_gap_pct    = $urandom_range(2) * 20;
    slv_inst.slv_max_rd   = ($urandom_range(3) == 0) ? $urandom_range(4, 1) : 64;
    slv_inst.slv_max_wr   = ($urandom_range(3) == 0) ? $urandom_range(4, 1) : 64;
    slv_inst.exokay_pct   = 10;
    set_rdy(m_rc,   sel[$urandom_range(2)], 3);
    set_rdy(rs_rc,  sel[$urandom_range(2)], 3);
    set_rdy(wss_rc, sel[$urandom_range(2)], 3);
    cmd_gap_pct = $urandom_range(2) * 30;
    ws_gap_pct  = $urandom_range(2) * 30;
    info($sformatf("cfg: ready ar/aw/w %0d/%0d/%0d%%, rd_lat 0..%0d, wr_lat 0..%0d, r_gap %0d%%, slv_max rd/wr %0d/%0d, sinks m/rs/ws %0d/%0d/%0d%%, gaps cmd/ws %0d/%0d%%",
                   slv_inst.ar_ready_pct, slv_inst.aw_ready_pct, slv_inst.w_ready_pct, slv_inst.rd_lat_max,
                   slv_inst.wr_lat_max, slv_inst.r_gap_pct, slv_inst.slv_max_rd, slv_inst.slv_max_wr,
                   m_rc.pct, rs_rc.pct, wss_rc.pct, cmd_gap_pct, ws_gap_pct));
  endfunction

  task automatic dump_state(string why);
    info($sformatf("STATE (%s): rd gen/acc/done %0d/%0d/%0d, cursors ar %0d+%0d r %0d+%0d s %0d+%0d sts %0d; wr gen/acc/done %0d/%0d/%0d, cursors aw %0d+%0d w %0d+%0d b %0d+%0d sts %0d; ws_q %0d; slave rd_out %0d wr_out %0d; R %0d stream %0d",
                   why, rd_gen, rd_acc, rd_done, ar_seq, ar_off, r_seq, r_off, s_seq, s_off, rst_seq,
                   wr_gen, wr_acc, wr_done, aw_seq, aw_off, w_seq, w_off, b_seq, b_bi, wst_seq,
                   ws_q.size(), slv_inst.rd_out, slv_inst.wr_out, r_glob, s_glob));
    info($sformatf("STATE: arvalid=%b awvalid=%b wvalid=%b rready=%b bready=%b mm2s tvalid=%b rd sts tvalid=%b wr sts tvalid=%b cmd tready rd/wr %b/%b s2mm tready=%b",
                   M00_AXI_1_arvalid, M00_AXI_1_awvalid, M00_AXI_1_wvalid, M00_AXI_1_rready, M00_AXI_1_bready,
                   m_axis_dm_mm2s_tvalid, m_axis_dm_mm2s_status_tvalid, m_axis_dm_s2mm_status_tvalid,
                   s_axis_dm_mm2s_cmd_tready, s_axis_dm_s2mm_cmd_tready, s_axis_dm_s2mm_tready));
  endtask

  function automatic bit is_idle();
    return rd_done == rd_gen && wr_done == wr_gen && ws_q.size() == 0 && !s_axis_dm_s2mm_tvalid &&
           slv_inst.rd_out == 0 && slv_inst.wr_out == 0;
  endfunction

  task automatic wait_idle(int tmo = 1000000);
    int t;
    t = 0;
    while (!is_idle()) begin
      @(posedge axi_clk);
      t++;
      if (t > tmo) begin
        err($sformatf("timeout: not idle after %0d cycles (hang); ending the run", tmo));
        dump_state("wait_idle timeout");
        verdict();
        $finish;
      end
    end
    repeat (10) @(posedge axi_clk);
  endtask

  task automatic wait_cond_rd_done(int n, int tmo, output bit ok);
    int t;
    t = 0;
    ok = 1'b1;
    while (rd_done < n) begin
      @(posedge axi_clk);
      t++;
      if (t > tmo) begin ok = 1'b0; return; end
    end
  endtask

  task automatic do_reset(int n = 8);
    if (slv_inst.rd_out != 0 || slv_inst.wr_out != 0)
      info($sformatf("NOTE: reset with AXI outstanding (rd %0d, wr %0d) after an earlier failure; the DUT may print an A16 $error",
                     slv_inst.rd_out, slv_inst.wr_out));
    @(posedge axi_clk);
    axi_resetn <= 1'b0;
    repeat (n) @(posedge axi_clk);
    tb_flush();
    axi_resetn <= 1'b1;
    repeat (4) @(posedge axi_clk);
  endtask

  // Random generator for one direction.
  task automatic rand_gen(bit is_wr, int n, int smode, longint unsigned rlo, longint unsigned rsz,
                          int gap_max, int null_pct, int mm_pct, int max_infl = 48);
    dma_cmd          c;
    longint unsigned a, lo, hi;
    int unsigned     btt;
    int              nb, tries, mode, k, extra, r;
    int              bi;
    bit              eof;
    for (int i = 0; i < n; i++) begin
      while ((is_wr ? wr_infl.num() : rd_infl.num()) >= max_infl) @(posedge axi_clk);
      tries = 0;
      forever begin
        // size
        if ($urandom_range(99) < null_pct) btt = 0;
        else case (smode)
          SM_KVS:   btt = 8 * $urandom_range(128, 1);
          SM_SMALL: btt = $urandom_range(64, 1);
          default: begin
            r = $urandom_range(99);
            if (r < 55)      btt = $urandom_range(12288, 1);
            else if (r < 75) btt = $urandom_range(256, 1);
            else if (r < 90) begin   // around multiples of the maximum burst
              bi = 64 * MAX_BURST * $urandom_range(2, 1) + $urandom_range(130) - 65;
              btt = (bi < 1) ? 1 : int'(bi);
            end
            else             btt = 64 * $urandom_range(192, 1);
            if (btt == 0) btt = 1;
            if (btt > 12288) btt = 12288;
          end
        endcase
        nb = int'((btt + 63) / 64);
        // address
        case (smode)
          SM_KVS: a = rlo + 1024 * longint'($urandom_range(int'(rsz / 1024) - 15, 1));
          default: begin
            if ($urandom_range(2) == 0)   // place near a 4 KB boundary
              a = rlo + 4096 * longint'($urandom_range(int'(rsz / 4096) - 5, 1)) - 64 * longint'($urandom_range(8, 1));
            else
              a = rlo + 64 + 64 * longint'($urandom_range(int'(rsz / 64) - 64 - nb - 2, 1));
          end
        endcase
        if (a + 64 * nb + 128 > rlo + rsz) a = rlo + 64;
        lo = a - 64;
        hi = a + 64 * ((nb > 0) ? nb : 1) + 64;
        if (!overlaps(is_wr ? lo : a, is_wr ? hi : a + 64 * nb, is_wr)) break;
        tries++;
        if (tries > 20) begin
          @(posedge axi_clk);
          tries = 0;
        end
      end
      if (is_wr) begin
        mode = WM_NORM; k = 0; extra = 0; eof = 1'b1;
        if (btt != 0 && $urandom_range(99) < mm_pct) begin
          case ($urandom_range(2))
            0: if (nb >= 2) begin mode = WM_EARLY; k = $urandom_range(nb - 1, 1); end
            1: begin mode = WM_MISS; extra = $urandom_range(3, 1); end
            default: begin mode = WM_EOF0; eof = 1'b0; end
          endcase
        end
        c = new_cmd(1'b1, L_AW'(a), btt, 4'($urandom), eof);
        push_wr(c, mode, k, extra);
      end else begin
        c = new_cmd(1'b0, L_AW'(a), btt, 4'($urandom));
        push_rd(c);
      end
      repeat ($urandom_range(gap_max)) @(posedge axi_clk);
    end
  endtask

  task automatic rand_traffic(int n, int smode, int null_pct = 0, int mm_pct = 0,
                              longint unsigned rsz = 64'h4_0000, int gap_max = 4);
    fork
      rand_gen(1'b0, n, smode, L_REGION, rsz, gap_max, null_pct, 0);
      rand_gen(1'b1, n, smode, L_REGION, rsz, gap_max, null_pct, mm_pct);
    join
  endtask

  // ===========================================================================
  // Tests
  // ===========================================================================
  int n_rand = 300;

  task automatic t_smoke();
    dma_cmd c;
    cfg_ideal();
    for (int i = 0; i < 10; i++) c = wr(L_AW'(L_HI + 64'h1_0000_0000) + 1024 * i, 64 * (i + 1) - i, 4'(i));
    wait_idle();
    for (int i = 0; i < 10; i++) c = rd(L_AW'(L_HI + 64'h1_0000_0000) + 1024 * i, 64 * (i + 1) - i, 4'(i));
    wait_idle();
  endtask

  // F2, F20, A13, tags, EOF=0, address width
  task automatic t_fields();
    dma_cmd c;
    longint unsigned b;
    cfg_random(20);
    b = L_AW'(L_HI + 64'h1_2000_0000);
    // ignored fields: TYPE=0, DSA, DRR, RSVD bits [79:70]
    c = new_cmd(1'b0, b, 200, 4'd5, 1'b1, 1'b0, 6'h2A, 1'b1, 10'h3FF); push_rd(c);
    c = new_cmd(1'b0, b + 4096, 1000, 4'd9, 1'b1, 1'b1, 6'h3F, 1'b0, 10'h155); push_rd(c);
    c = new_cmd(1'b1, b + 8192, 300, 4'd6, 1'b1, 1'b0, 6'h15, 1'b1, 10'h3FF); push_wr(c);
    c = new_cmd(1'b1, b + 12288, 64, 4'd10, 1'b1, 1'b1, 6'h01, 1'b1, 10'h2AA); push_wr(c);
    wait_idle();
    // every tag, both directions
    for (int t = 0; t < 16; t++) begin
      c = rd(b + 64 * 1024 + 256 * t, 64 + t, 4'(t));
      c = wr(b + 128 * 1024 + 256 * t, 128 - t, 4'(t));
    end
    wait_idle();
    // EOF=0 reads: no tlast on any beat; normal read right after
    c = rd(b + 32'h4_0000, 300, 4'd3, 1'b0);
    c = rd(b + 32'h4_1000, 64, 4'd4, 1'b0);
    c = rd(b + 32'h4_2000, 1, 4'd5, 1'b0);
    c = rd(b + 32'h4_3000, 5000, 4'd6, 1'b0);
    c = rd(b + 32'h4_8000, 130, 4'd7);
    wait_idle();
    // EOF=0 writes (D-U4): N beats without tlast, no INTERR; with tlast on beat N, no INTERR
    c = wr(b + 32'h5_0000, 300, 4'd1, WM_EOF0, 0, 0, 1'b0);
    c = wr(b + 32'h5_1000, 64, 4'd2, WM_NORM, 0, 0, 1'b0);
    c = wr(b + 32'h5_2000, 200, 4'd3);
    wait_idle();
    // unaligned SADDR (A13): transfer from SADDR & ~63, INTERR; the DUT prints a sim $error
    info("expect DUT $error messages for unaligned SADDR (A13) next");
    c = rd(b + 32'h6_0000 + 13, 200, 4'd11);
    c = rd(b + 32'h6_1000 + 63, 64, 4'd12);
    c = wr(b + 32'h6_2000 + 33, 100, 4'd13);
    c = wr(b + 32'h6_3000 + 1, 4096, 4'd14);
    wait_idle();
    // read back what the unaligned writes landed
    c = rd(b + 32'h6_2000, 128, 4'd1);
    c = rd(b + 32'h6_3000, 4096, 4'd2);
    // top of the address space
    c = wr(L_AW'(L_TOP - 64'h2000), 4000, 4'd15);
    wait_idle();
    c = rd(L_AW'(L_TOP - 64'h2000), 4096, 4'd15);
    c = rd(L_AW'(L_TOP - 64'h1000), 4032, 4'd8);
    wait_idle();
  endtask

  // F18 / A11
  task automatic t_btt0();
    dma_cmd c;
    longint unsigned b;
    b = L_AW'(L_HI + 64'h1_3000_0000);
    cfg_ideal();
    // null first after reset, back to back nulls, interleaved
    c = rd(b, 0, 4'd1);
    c = rd(b + 4096, 0, 4'd2);
    c = rd(b + 8192, 300, 4'd3);
    c = rd(b, 0, 4'd4);
    c = rd(b + 12288, 64, 4'd5);
    c = rd(b, 0, 4'd6);
    c = rd(b, 0, 4'd7);
    c = rd(b + 16384, 9000, 4'd8);
    c = rd(b, 0, 4'd9);
    c = wr(b + 32'h10_0000, 0, 4'd1);
    c = wr(b + 32'h10_1000, 0, 4'd2);
    c = wr(b + 32'h10_2000, 300, 4'd3);
    c = wr(b + 32'h10_3000, 0, 4'd4);
    c = wr(b + 32'h10_4000, 64, 4'd5);
    c = wr(b + 32'h10_5000, 0, 4'd6);
    c = wr(b + 32'h10_6000, 9000, 4'd7);
    c = wr(b + 32'h10_9000, 0, 4'd8);
    wait_idle();
    // same under random backpressure, 20% nulls
    cfg_random(50);
    rand_traffic(80, SM_MULTI, 20);
    wait_idle();
  endtask

  // single-beat commands, every BTT 1..64, back to back
  task automatic t_single();
    dma_cmd c;
    cfg_ideal();
    for (int i = 1; i <= 64; i++) c = wr(L_AW'(L_HI + 64'h1_4000_0000) + 256 * i, i, 4'(i));
    for (int i = 1; i <= 64; i++) c = rd(L_AW'(L_HI + 64'h1_4100_0000) + 256 * i, i, 4'(i));
    wait_idle();
    for (int i = 1; i <= 64; i++) c = rd(L_AW'(L_HI + 64'h1_4000_0000) + 256 * i, 64, 4'(i));  // read back incl. canaries
    wait_idle();
    cfg_random(30);
    rand_traffic(n_rand, SM_SMALL, 0, 0, 64'h1_0000, 0);
    wait_idle();
  endtask

  // MAX_BURST and 4 KB boundaries
  task automatic t_maxburst();
    dma_cmd c;
    int unsigned L, btts[$];
    int offs[$];
    longint unsigned a;
    int n;
    L = 64 * MAX_BURST;
    btts = '{L - 1, L, L + 1, 2 * L, 2 * L + 64, 64, 4096, 4097, 4095};
    offs = '{0, 1, MAX_BURST - 1, 63, 62, 64 - MAX_BURST / 2};
    for (int pass = 0; pass < 2; pass++) begin
      if (pass == 0) cfg_ideal(); else cfg_random(100);
      n = 0;
      foreach (btts[i])
        foreach (offs[j]) begin
          a = L_AW'(L_HI + 64'h1_5000_0000) + 64'h1_0000 * n + 64 * offs[j];
          c = wr(a, btts[i], 4'(n));
          c = rd(a + 64'h100_0000, btts[i], 4'(n));
          n++;
        end
      wait_idle();
    end
  endtask

  task automatic t_kvs();
    cfg_random(300);
    rand_traffic(n_rand, SM_KVS, 0, 0, 64'h1_0000, 8);
    wait_idle();
  endtask

  task automatic t_multi();
    cfg_random(100);
    rand_traffic(n_rand, SM_MULTI, 2, 0, 64'h4_0000, 4);
    wait_idle();
  endtask

  // F19 / A12 directed + random
  task automatic t_mismatch();
    dma_cmd c;
    longint unsigned b;
    b = L_AW'(L_HI + 64'h1_6000_0000);
    cfg_ideal();
    ws_gap_pct = 20;
    c = wr(b + 32'h0000, 300, 4'd1, WM_EARLY, 2);        // 5 beats, tlast on beat 2
    c = wr(b + 32'h1000, 200, 4'd2);                     // next data must start at the next stream beat
    c = wr(b + 32'h2000, 128, 4'd3, WM_EARLY, 1);        // 2 beats, tlast on beat 1
    c = wr(b + 32'h3000, 128, 4'd4, WM_MISS, 0, 3);      // 2 beats + 3 dropped
    c = wr(b + 32'h4000, 100, 4'd5);
    c = wr(b + 32'h5000, 64, 4'd6, WM_MISS, 0, 1);       // 1 beat + 1 dropped
    c = wr(b + 32'h6000, 5000, 4'd7, WM_EARLY, 40);      // multi-burst, early
    c = wr(b + 32'h8000, 5000, 4'd8, WM_MISS, 0, 2);     // multi-burst, missing
    c = wr(b + 32'hA000, 300, 4'd9, WM_EOF0, 0, 0, 1'b0); // EOF=0, no tlast: no INTERR
    c = wr(b + 32'hB000, 300, 4'd10, WM_EARLY, 3, 0, 1'b0); // EOF=0 with early tlast: INTERR
    c = wr(b + 32'hC000, 64, 4'd11);
    wait_idle();
    // read everything back
    for (int i = 0; i < 13; i++) c = rd(b + 32'h1000 * i, 5100, 4'(i));
    wait_idle();
    cfg_random(50);
    rand_traffic(n_rand / 2, SM_MULTI, 0, 30, 64'h4_0000, 4);
    wait_idle();
  endtask

  // F7, A10
  task automatic t_errors();
    dma_cmd c;
    cfg_ideal();
    // directed: every burst of a multi-burst command errors, and none
    slv_inst.rd_err_pct = 100; slv_inst.wr_err_pct = 100;
    c = rd(L_AW'(L_HI + 64'h1_7000_0000), 9000, 4'd1);
    c = wr(L_AW'(L_HI + 64'h1_7100_0000), 9000, 4'd2);
    wait_idle();
    slv_inst.rd_err_pct = 0; slv_inst.wr_err_pct = 0; slv_inst.exokay_pct = 100;
    c = rd(L_AW'(L_HI + 64'h1_7000_0000), 9000, 4'd3);
    c = wr(L_AW'(L_HI + 64'h1_7200_0000), 9000, 4'd4);
    wait_idle();
    cfg_random(100);
    slv_inst.rd_err_pct = 25; slv_inst.wr_err_pct = 25; slv_inst.exokay_pct = 20;
    rand_traffic(n_rand, SM_MULTI, 2, 5, 64'h4_0000, 4);
    wait_idle();
    info($sformatf("error bursts injected: rd %0d, wr %0d", slv_inst.rd_err_bursts, slv_inst.wr_err_bursts));
  endtask

  // F13: long read-stream stall fills the read buffer
  task automatic t_rd_stall();
    dma_cmd c;
    int n, bs, exp_r;
    cfg_ideal();
    slv_inst.rd_lat_max = 10;
    m_rc.force_lo = 1'b1;
    meas_reset();
    n = (2 * RD_FIFO_DEPTH) / 16 + 2;
    for (int i = 0; i < n; i++) c = rd(L_AW'(L_HI + 64'h1_8000_0000) + 1024 * i, 1024, 4'(i));
    repeat (3000) @(posedge axi_clk);
    // hybrid: R accepted until R register + FIFO hold RD_FIFO_DEPTH beats;
    // credit mode: only whole bursts that fit in the credits are issued.
    bs = (MAX_BURST < 16) ? MAX_BURST : 16;
    exp_r = (RD_AR_CREDIT != 0) ? (RD_FIFO_DEPTH / bs) * bs : RD_FIFO_DEPTH;
    if (r_glob != exp_r)
      err($sformatf("F13: with the read stream stalled the DUT took %0d R beats, expected %0d (RD_FIFO_DEPTH=%0d)",
                    r_glob, exp_r, RD_FIFO_DEPTH));
    if (RD_AR_CREDIT == 0 && rready_low_cyc == 0) err("F13: rready never went low with the read stream stalled");
    if (RD_AR_CREDIT != 0 && rready_low_cyc != 0) err("D9: rready went low in credit mode");
    info($sformatf("stall: R beats taken %0d, rready low for %0d cycles", r_glob, rready_low_cyc));
    m_rc.force_lo = 1'b0;
    set_rdy(m_rc, 50, 20, 16, 300);
    wait_idle();
    // random long stalls
    cfg_random(50);
    set_rdy(m_rc, 70, 30, 16, 400);
    rand_traffic(n_rand / 2, SM_MULTI, 2, 0, 64'h4_0000, 2);
    wait_idle();
  endtask

  // F16: status tready stall, intake stops, nothing lost
  task automatic t_sts_stall();
    dma_cmd c;
    cfg_ideal();
    meas_reset();
    rs_rc.force_lo = 1'b1;
    wss_rc.force_lo = 1'b1;
    for (int i = 0; i < 3 * STS_DEPTH; i++) begin
      c = rd(L_AW'(L_HI + 64'h1_9000_0000) + 128 * i, 64 + i % 64, 4'(i));
      c = wr(L_AW'(L_HI + 64'h1_9100_0000) + 256 * i, 64 + i % 64, 4'(i));
    end
    repeat (2000) @(posedge axi_clk);
    info($sformatf("status stalled: accepted rd %0d/%0d wr %0d/%0d, cmd tready low rd %0d wr %0d cycles",
                   rd_acc, rd_gen, wr_acc, wr_gen, rd_cmd_bp_cyc, wr_cmd_bp_cyc));
    if (rd_done != 0 || wr_done != 0) err("status handshakes while tready forced low (TB)");
    if (rd_acc == rd_gen) err("F16: read command intake did not stop with the status stream stalled");
    if (wr_acc == wr_gen) err("F16: write command intake did not stop with the status stream stalled");
    set_rdy(rs_rc, 30, 50, 16, 200);
    set_rdy(wss_rc, 30, 50, 16, 200);
    wait_idle();
    cfg_random(50);
    set_rdy(rs_rc, 40, 30, 16, 300);
    set_rdy(wss_rc, 40, 30, 16, 300);
    rand_traffic(n_rand / 2, SM_MULTI, 2, 5, 64'h4_0000, 2);
    wait_idle();
  endtask

  // F14: one direction stalled, the other completes
  task automatic t_indep();
    dma_cmd c;
    bit ok;
    longint t0, r0;
    int rd0, wr0;
    cfg_random(20);
    set_rdy(m_rc, 100); set_rdy(rs_rc, 100); set_rdy(wss_rc, 100);
    // ---- write side stalled: B held, status not taken, a write with no data ----
    // The first write is one burst so that it completes its W even with
    // MAX_OUTSTANDING_WR=1 while its B is held.
    slv_inst.slv_max_rd = 64;
    slv_inst.slv_max_wr = 64;
    slv_inst.hold_b = 1'b1;
    wss_rc.force_lo = 1'b1;
    c = wr(L_AW'(L_HI + 64'h1_A000_0000), 64 * ((MAX_BURST < 32) ? MAX_BURST : 32), 4'd1);   // data flows, B held
    t0 = cyc;
    while ((ws_q.size() != 0 || s_axis_dm_s2mm_tvalid) && cyc - t0 < 20000) @(posedge axi_clk);
    if (ws_q.size() != 0) err("F14 setup: the first write's data was not taken in 20000 cycles");
    ws_pause = 1'b1;
    c = wr(L_AW'(L_HI + 64'h1_A001_0000), 1024, 4'd2);               // no data at all
    t0 = cyc;
    for (int i = 0; i < 30; i++) c = rd(L_AW'(L_HI + 64'h1_A100_0000) + 8192 * i, 64 * $urandom_range(64, 1), 4'(i));
    wait_cond_rd_done(30, 10000, ok);
    if (!ok) err($sformatf("F14: reads blocked by the stalled write side (%0d of 30 reads done in 10000 cycles)", rd_done));
    else info($sformatf("F14: 30 reads done in %0d cycles with the write side stalled", cyc - t0));
    while (cyc - t0 < 10000) @(posedge axi_clk);
    if (wr_done != 0) err("F14 setup: a write status completed while stalled (TB)");
    slv_inst.hold_b = 1'b0;
    wss_rc.force_lo = 1'b0;
    ws_pause = 1'b0;
    wait_idle();
    // ---- read side stalled: stream and status not taken, R held ----
    m_rc.force_lo = 1'b1;
    rs_rc.force_lo = 1'b1;
    rd0 = rd_done;
    wr0 = wr_done;
    r0  = r_glob;
    c = rd(L_AW'(L_HI + 64'h1_A200_0000), 128, 4'd3);                // data lands in the FIFO, stream stalled
    t0 = cyc;
    while (r_glob < r0 + 2 && cyc - t0 < 20000) @(posedge axi_clk);
    if (r_glob < r0 + 2) err("F14 setup: the first read's R beats did not arrive in 20000 cycles");
    slv_inst.hold_r = 1'b1;
    c = rd(L_AW'(L_HI + 64'h1_A201_0000), 4096, 4'd4);               // AR outstanding, no R
    t0 = cyc;
    for (int i = 0; i < 30; i++) c = wr(L_AW'(L_HI + 64'h1_A300_0000) + 8192 * i, 64 * $urandom_range(64, 1), 4'(i));
    while (wr_done < wr0 + 30 && cyc - t0 < 10000) @(posedge axi_clk);
    if (wr_done < wr0 + 30) err($sformatf("F14: writes blocked by the stalled read side (%0d of 30 writes done)", wr_done - wr0));
    else info($sformatf("F14: 30 writes done in %0d cycles with the read side stalled", cyc - t0));
    while (cyc - t0 < 10000) @(posedge axi_clk);
    if (rd_done != rd0) err("F14 setup: a read status completed while stalled (TB)");
    m_rc.force_lo = 1'b0;
    rs_rc.force_lo = 1'b0;
    slv_inst.hold_r = 1'b0;
    wait_idle();
  endtask

  // F17: reset with data/status held in the DUT (AXI idle, A16), then traffic
  task automatic t_reset();
    dma_cmd c;
    cfg_random(30);
    rand_traffic(40, SM_MULTI, 2, 5, 64'h4_0000, 2);
    wait_idle();
    cfg_ideal();
    m_rc.force_lo = 1'b1;
    rs_rc.force_lo = 1'b1;
    wss_rc.force_lo = 1'b1;
    for (int i = 0; i < 4; i++) c = rd(L_AW'(L_HI + 64'h1_B000_0000) + 4096 * i, 64 * (i + 1), 4'(i));
    c = rd(L_AW'(L_HI + 64'h1_B000_0000), 0, 4'd9);
    for (int i = 0; i < 4; i++) c = wr(L_AW'(L_HI + 64'h1_B100_0000) + 4096 * i, 64 * (i + 1), 4'(i));
    // wait until the 10 R beats and 4 B are in (AXI idle, A16), data/statuses held in the DUT
    while (!(rd_acc == rd_gen && wr_acc == wr_gen && r_seq >= rd_gen - 1 && b_seq >= wr_gen &&
             slv_inst.rd_out == 0 && slv_inst.wr_out == 0 && ws_q.size() == 0 && !s_axis_dm_s2mm_tvalid)) begin
      @(posedge axi_clk);
      if (cyc > 200000000) break;   // unreachable guard; the wait_idle above bounds the setup
    end
    repeat (20) @(posedge axi_clk);
    if (slv_inst.rd_out != 0 || slv_inst.wr_out != 0) err("reset test setup: AXI not idle (TB)");
    info("reset with read data, read and write statuses held in the DUT (AXI idle)");
    do_reset(2);   // §14 R8 minimum
    cfg_ideal();
    repeat (300) @(posedge axi_clk);   // any stale beat/status/AR/AW is flagged by the monitors
    if (!s_axis_dm_mm2s_cmd_tready || !s_axis_dm_s2mm_cmd_tready) err("F17: command tready not high after reset");
    // second reset during idle traffic gaps, longer
    c = wr(L_AW'(L_HI + 64'h1_B200_0000), 3000, 4'd1);
    c = rd(L_AW'(L_HI + 64'h1_B300_0000), 3000, 4'd2);
    wait_idle();
    do_reset(20);
    cfg_random(50);
    rand_traffic(60, SM_MULTI, 2, 5, 64'h4_0000, 2);
    wait_idle();
  endtask

  // P1, P2, F11, F12: slow slave, outstanding reaches the limit
  task automatic t_outstanding();
    dma_cmd c;
    int exp1, exp2, n;
    cfg_ideal();
    slv_inst.aw_waits_w = 1'b0;   // the slave must accept AW freely to show the DUT limit
    slv_inst.rd_lat_min = 200; slv_inst.rd_lat_max = 300;
    slv_inst.wr_lat_min = 200; slv_inst.wr_lat_max = 300;
    // phase 1: single-beat commands
    slv_inst.clear_stats();
    n = 3 * MAX_OUTSTANDING_RD + 8;
    for (int i = 0; i < n; i++) c = rd(L_AW'(L_HI + 64'h1_C000_0000) + 64 * i, 64, 4'(i));
    n = 3 * MAX_OUTSTANDING_WR + 8;
    for (int i = 0; i < n; i++) c = wr(L_AW'(L_HI + 64'h1_C100_0000) + 192 * i, 64, 4'(i));
    wait_idle();
    exp1 = MAX_OUTSTANDING_RD;
    if (RD_AR_CREDIT != 0 && RD_FIFO_DEPTH < exp1) exp1 = RD_FIFO_DEPTH;
    if (STS_DEPTH < exp1) exp1 = STS_DEPTH;
    exp2 = (STS_DEPTH < MAX_OUTSTANDING_WR) ? STS_DEPTH : MAX_OUTSTANDING_WR;
    info($sformatf("1-beat: max outstanding rd %0d (expected %0d), wr %0d (expected %0d)",
                   slv_inst.rd_out_max, exp1, slv_inst.wr_out_max, exp2));
    if (slv_inst.rd_out_max != exp1) err($sformatf("F11/P1: max read outstanding %0d, expected %0d", slv_inst.rd_out_max, exp1));
    if (slv_inst.wr_out_max != exp2) err($sformatf("F12/P2: max write outstanding %0d, expected %0d", slv_inst.wr_out_max, exp2));
    // phase 2: two full bursts per command
    slv_inst.clear_stats();
    n = 2 * MAX_OUTSTANDING_RD + 4;
    for (int i = 0; i < n; i++) c = rd(L_AW'(L_HI + 64'h1_C200_0000) + 64 * 2 * MAX_BURST * i, 64 * 2 * MAX_BURST, 4'(i));
    n = 2 * MAX_OUTSTANDING_WR + 4;
    for (int i = 0; i < n; i++) c = wr(L_AW'(L_HI + 64'h1_C400_0000) + 64 * (2 * MAX_BURST + 2) * i, 64 * 2 * MAX_BURST, 4'(i));
    wait_idle();
    exp1 = MAX_OUTSTANDING_RD;
    if (RD_AR_CREDIT != 0 && RD_FIFO_DEPTH / MAX_BURST < exp1) exp1 = RD_FIFO_DEPTH / MAX_BURST;
    info($sformatf("2-burst: max outstanding rd %0d (expected %0d), wr %0d (expected %0d)",
                   slv_inst.rd_out_max, exp1, slv_inst.wr_out_max, MAX_OUTSTANDING_WR));
    if (slv_inst.rd_out_max != exp1) err($sformatf("F11/P1: max read outstanding %0d, expected %0d", slv_inst.rd_out_max, exp1));
    if (slv_inst.wr_out_max != MAX_OUTSTANDING_WR)
      err($sformatf("F12/P2: max write outstanding %0d, expected %0d", slv_inst.wr_out_max, MAX_OUTSTANDING_WR));
  endtask

  // P3, P4, P5, P6: ideal slave throughput
  task automatic t_perf();
    dma_cmd c;
    real r;
    // P3 + P4: 63 x 16-beat reads (1008 beats); ideal slave, also without +aw_waits_w
    cfg_ideal();
    slv_inst.aw_waits_w = 1'b0;
    meas_reset();
    repeat (20) @(posedge axi_clk);
    p3_on = 1'b1;
    for (int i = 0; i < 63; i++) c = rd(L_AW'(L_HI + 64'h1_D000_0000) + 1024 * i, 1024, 4'(i));
    wait_idle();
    p3_on = 1'b0;
    r = rate(m_first, m_last, m_cnt);
    info($sformatf("P4: %0d stream beats in %0d cycles = %.4f beats/cycle (fill: first cmd hs -> first beat %0d cycles)",
                   m_cnt, m_last - m_first + 1, r, m_first - rc_first));
    if (perf_enforce && r < 0.98) err($sformatf("P4: read stream rate %.4f < 0.98", r));
    // P5: 63 x 16-beat writes
    meas_reset();
    for (int i = 0; i < 63; i++) c = wr(L_AW'(L_HI + 64'h1_D100_0000) + 2048 * i, 1024, 4'(i));
    wait_idle();
    r = rate(wb_first, wb_last, wb_cnt);
    info($sformatf("P5: %0d W beats in %0d cycles = %.4f beats/cycle", wb_cnt, wb_last - wb_first + 1, r));
    if (perf_enforce && r < 0.98) err($sformatf("P5: W rate %.4f < 0.98", r));
    // P6: 200 single-beat commands per direction, concurrently
    meas_reset();
    for (int i = 0; i < 200; i++) begin
      c = rd(L_AW'(L_HI + 64'h1_D200_0000) + 64 * i, 64, 4'(i));
      c = wr(L_AW'(L_HI + 64'h1_D300_0000) + 192 * i, 64, 4'(i));
    end
    // (cfg_ideal above kept aw_waits_w = 0 for the whole perf test)
    wait_idle();
    info($sformatf("P6: rd cmds %.4f/cycle, wr cmds %.4f/cycle, AR %.4f/cycle, AW %.4f/cycle, stream %.4f, W %.4f",
                   rate(rc_first, rc_last, rc_cnt), rate(wc_first, wc_last, wc_cnt), rate(ar_first, ar_last, ar_cnt),
                   rate(aw_first, aw_last, aw_cnt), rate(m_first, m_last, m_cnt), rate(wb_first, wb_last, wb_cnt)));
    if (perf_enforce) begin
      if (rate(rc_first, rc_last, rc_cnt) < 0.98) err("P6: read command acceptance < 0.98/cycle");
      if (rate(wc_first, wc_last, wc_cnt) < 0.98) err("P6: write command acceptance < 0.98/cycle");
      if (rate(ar_first, ar_last, ar_cnt) < 0.98) err("P6: AR issue < 0.98/cycle");
      if (rate(aw_first, aw_last, aw_cnt) < 0.98) err("P6: AW issue < 0.98/cycle");
    end
  endtask

  // P9 latencies on an idle DUT (uarch §10: cmd->AR/AW 3, rlast->tlast 2)
  task automatic t_latency();
    dma_cmd c;
    int l_ar, l_tl, l_aw, l_rs, l_ws;
    int sizes[3];
    sizes = '{64, 1024, 4096};
    cfg_ideal();
    slv_inst.aw_waits_w = 1'b0;   // ideal slave
    foreach (sizes[i]) begin
      repeat (20) @(posedge axi_clk);
      c = rd(L_AW'(L_HI + 64'h1_E000_0000) + 64'h1_0000 * i, sizes[i], 4'(i));
      wait_idle();
      l_ar = int'(c.first_ax_cyc - c.hs_cyc);
      l_tl = int'(c.last_s_cyc - c.last_r_cyc);
      l_rs = int'(c.sts_cyc - c.last_s_cyc);
      info($sformatf("P9 read btt=%0d: cmd hs -> AR %0d cycles (uarch 3), rlast hs -> tlast %0d (uarch 2), tlast -> status %0d (uarch 1)",
                     sizes[i], l_ar, l_tl, l_rs));
      if (l_ar > 4 || l_ar < 1) err($sformatf("P9: read cmd -> AR latency %0d, limit 4", l_ar));
      if (l_tl > 4 || l_tl < 1) err($sformatf("P9/F5: rlast -> tlast latency %0d, limit 1..4", l_tl));
      if (l_rs < 1) err($sformatf("A9: read status %0d cycles after tlast", l_rs));
      repeat (20) @(posedge axi_clk);
      c = wr(L_AW'(L_HI + 64'h1_E100_0000) + 64'h1_0000 * i, sizes[i], 4'(i));
      wait_idle();
      l_aw = int'(c.first_ax_cyc - c.hs_cyc);
      l_ws = int'(c.sts_cyc - c.b_done_cyc);
      info($sformatf("P9 write btt=%0d: cmd hs -> AW %0d cycles (uarch 3), last B -> status %0d (uarch 2)", sizes[i], l_aw, l_ws));
      if (l_aw > 4 || l_aw < 1) err($sformatf("P9: write cmd -> AW latency %0d, limit 4", l_aw));
    end
  endtask

  // AXI4 A3.3.1: the slave may wait for W before AWREADY. The DMA must not hold
  // W until the AW handshake, or this deadlocks (wait_idle reports the hang).
  task automatic t_awwait();
    dma_cmd c;
    cfg_ideal();
    slv_inst.aw_waits_w = 1'b1;
    for (int i = 0; i < 8; i++) c = wr(L_AW'(L_HI + 64'h1_F000_0000) + 8192 * i, 64 * (i + 1) * 9 - i, 4'(i));
    wait_idle();
    cfg_random(100);
    slv_inst.aw_waits_w = 1'b1;
    rand_traffic(n_rand / 2, SM_KVS, 0, 0, 64'h1_0000, 4);
    wait_idle();
    cfg_random(100);
    slv_inst.aw_waits_w = 1'b1;
    rand_traffic(n_rand / 2, SM_MULTI, 2, 10, 64'h4_0000, 4);
    wait_idle();
    info($sformatf("awwait: %0d AW accepted only after their first W beat", slv_inst.aw_hs_seen));
  endtask

  // ---------------------------------------------------------------------------
  task automatic run_one(string name);
    int e0;
    e0 = n_err;
    cur_test = name;
    $display("[%0t] ==== TEST %s ====", $time, name);
    do_reset(8);
    cfg_ideal();
    meas_reset();
    slv_inst.clear_stats();
    case (name)
      "smoke":       t_smoke();
      "fields":      t_fields();
      "btt0":        t_btt0();
      "single":      t_single();
      "maxburst":    t_maxburst();
      "kvs":         t_kvs();
      "multi":       t_multi();
      "mismatch":    t_mismatch();
      "errors":      t_errors();
      "rd_stall":    t_rd_stall();
      "sts_stall":   t_sts_stall();
      "indep":       t_indep();
      "reset":       t_reset();
      "outstanding": t_outstanding();
      "perf":        t_perf();
      "latency":     t_latency();
      "awwait":      t_awwait();
      default:       err($sformatf("unknown test '%s'", name));
    endcase
    cfg_ideal();
    wait_idle();
    if (slv_inst.errors != 0) begin
      n_err += slv_inst.errors;
      slv_inst.errors = 0;
    end
    $display("[%0t] ==== END %s: %0d errors (rd cmds %0d, wr cmds %0d, max outstanding rd %0d wr %0d) ====",
             $time, name, n_err - e0, rd_done, wr_done, slv_inst.rd_out_max, slv_inst.wr_out_max);
  endtask

  function automatic void report_cov();
    $display("COVERAGE cg_cmd   %6.2f%%", cg_cmd_i.get_inst_coverage());
    $display("COVERAGE cg_burst %6.2f%%", cg_burst_i.get_inst_coverage());
    $display("COVERAGE cg_resp  %6.2f%%", cg_resp_i.get_inst_coverage());
    $display("COVERAGE cg_cycle %6.2f%%", cg_cycle_i.get_inst_coverage());
  endfunction

  function automatic void verdict();
    n_err += slv_inst.errors;
    slv_inst.errors = 0;
    report_cov();
    if (n_err == 0) $display("TEST PASSED");
    else            $display("TEST FAILED (%0d errors)", n_err);
  endfunction

  initial begin : main
    string  test;
    int     seed, pe;
    string  all_tests[$];
    all_tests = '{"latency", "smoke", "fields", "btt0", "single", "maxburst", "kvs", "multi", "mismatch",
                  "errors", "rd_stall", "sts_stall", "indep", "outstanding", "perf", "reset", "awwait"};
    $timeformat(-9, 0, " ns", 0);
    if (!$value$plusargs("test=%s", test)) test = "all";
    if (!$value$plusargs("seed=%d", seed)) seed = -1;
    if (!$value$plusargs("n=%d", n_rand)) n_rand = 300;
    verbose = $test$plusargs("verbose");
    g_aw_waits_w = $test$plusargs("aw_waits_w");
    slv_inst.verbose = $test$plusargs("verbose_slave");
    if ($value$plusargs("perf_enforce=%d", pe)) perf_enforce = (pe != 0);
    else perf_enforce = (MAX_OUTSTANDING_RD >= 16 && MAX_OUTSTANDING_WR >= 16);
    $display("kvs_dma_tb: test=%s seed=%0d n=%0d | MAX_OUTSTANDING_RD=%0d MAX_OUTSTANDING_WR=%0d RD_FIFO_DEPTH=%0d MAX_BURST=%0d RD_CMD_Q_DEPTH=%0d WR_CMD_Q_DEPTH=%0d STS_DEPTH=%0d RD_AR_CREDIT=%0d perf_enforce=%0d aw_waits_w=%0d",
             test, seed, n_rand, MAX_OUTSTANDING_RD, MAX_OUTSTANDING_WR, RD_FIFO_DEPTH, MAX_BURST,
             RD_CMD_Q_DEPTH, WR_CMD_Q_DEPTH, STS_DEPTH, RD_AR_CREDIT, perf_enforce, g_aw_waits_w);
    tb_flush();
    meas_reset();
    cfg_ideal();
    repeat (5) @(posedge axi_clk);
    if (test == "all") foreach (all_tests[i]) run_one(all_tests[i]);
    else run_one(test);
    verdict();
    $finish;
  end

  // watchdog
  initial begin : watchdog
    longint tmo_us;
    if (!$value$plusargs("timeout_us=%d", tmo_us)) tmo_us = 200000;
    #(tmo_us * 1us);
    err($sformatf("WATCHDOG: simulation still running after %0d us", tmo_us));
    dump_state("watchdog");
    verdict();
    $finish;
  end

endmodule
