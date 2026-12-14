// Performance probes + `perf` test of tb_dpa_lane (included inside the module; not a standalone file).
// Measures the cost per packet of the CE (VexRiscv) D$ flush, the D$ refills and the lane cache invalidation, with the
// coherence payload (sw/dpa/payloads/coherence_test, -DFLUSH_MODE = 0 none / 1 whole D$ / 2 single lines).
// All probes are hierarchical, read-only and active only with +perf (the existing tests are unchanged).
//
// run:  run_lane_tb.sh -t perf -F <flush_mode> -p +perf -p +sz=<bytes> -p +npkts=<n> [-p +mode=0|1|3] [-p +hbm_lat=<cycles>] [-p +nocheck]
//   +sz        packet size (all packets the same), default 512        +mode   target_cache (3 = all through the lane cache, no inval)
//   +hbm_lat   fixed HBM-model read latency in axis cycles (default 40, ready 100%); the HBM model is a TB model, not the HBM IP
//   +nocheck   no data check on TX (FLUSH_MODE=0 gives wrong data by construction)
//   +win       0: send as fast as the RX ring takes (CE saturated, backlog up to 128 packets); N: at most N packets in flight (backlog small, lane cache hits)
//   +wend      CE TX post count that closes the window (default npkts; use npkts-150 or less when the RX side must stay saturated)
//   +loop +loopfw=<hex>  loopback payload (descriptors_test) instead of the coherence payload; +txbp=<pct> TX ready probability
//   (profiling probes and report: tb_dpa_lane_prof.svh, lines 'PROF[...]')
//   +skip      packets ignored at the start of the steady-state window (default 24)
//
// Event definitions (core and axis clocks are both 250 MHz in this flow; times from $realtime):
//   TX post     : CE store of tag VALID (2) into the TX ring of the desc_mem (CE port of the desc mux)
//   VALID seen  : the CE desc-port read returns an RX ring entry with tag VALID (start of handle())
//   loop time   : TX post to the next TX post (steady state: RX ring full of VALID entries, no TX back-pressure)
//   flush stall : core cycles with io_cpu_flush_isStall = 1 (D$ flusher busy)
//   D$ refill   : dbus AR with len 3 (32 B line) from the CE in 0x8000_0000.. ; latency = AR valid first high -> R last at the core
//   refill class: stack 0x8007_0000-0x8007_FFFF | payload image/globals 0x8001_0000-0x8001_FFFF | packet buffer >= 0x8010_0000
//   hit / miss  : cache_filter S2 lookup of the D$ id (s2_hit); EC=0: no lane cache ('nc')
// CE_VEX2 (VexiiRiscv, compute_engine_vex2): the probes watch the core-side buses of vex2_cd_wrapper: ibus (I$ refills), dbus (D$ refills,
//   AR len 7 = 64 B line, and write-backs: write-back D$, so the stores themselves never reach the bus) and iobus (uncached accesses: desc_mem).
//   D$ maintenance is Zicbom (sw/dpa/platform/dpa_dcache.h): flush op = an effective cbo in the L1 (LsuL1Plugin doCbm: inval of a present
//   line or clean of a dirty one; no-op cbos are not counted), all of them single-line; flush stall = core cycles with no commit while a
//   cbo's write-backs are pending (LsuPlugin cmbTrap: later loads / fences are replayed until their B).

`ifdef CE_VEX2
  `define PF_CORE dut.compute_engine_instance.vex2_cluster_gen[0].core_gen[0].i_vex2
  `define PF_VEX  `PF_CORE.i_vex
  `define PF_IBUS `PF_CORE.axi_ibus      // I$ refills
  `define PF_DBUS `PF_CORE.axi_dbus      // D$ refills and write-backs
  `define PF_UBUS `PF_CORE.axi_iobus     // uncached loads / stores
  `define PF_CORE_CLK `PF_CORE.clk_core  // the clock the core runs on (cluster clock under SAME_CLOCK)
  localparam string      PF_CORE_NAME  = "vex2";
  localparam int         PF_DC_LB      = 6;      // D$ line: 64 B
  localparam int         PF_DC_NSET    = 128;    // D$ sets (8 KiB direct mapped)
  localparam logic [7:0] PF_REFILL_LEN = 8'd7;   // D$ refill burst: 8 x 64 bit
`else
  `define PF_CORE dut.compute_engine_instance.vex_cluster_gen[0].core_gen[0].i_vex
  `define PF_VEX  `PF_CORE.i_vex
  `define PF_IBUS `PF_CORE.axi_vex[0]    // I$ refills
  `define PF_DBUS `PF_CORE.axi_vex[1]    // D$ refills, uncached loads, write-through stores
  `define PF_UBUS `PF_CORE.axi_vex[1]
  `define PF_CORE_CLK `PF_CORE.clk_core_i
  localparam string      PF_CORE_NAME  = "vex";
  localparam int         PF_DC_LB      = 5;      // D$ line: 32 B
  localparam int         PF_DC_NSET    = 256;
  localparam logic [7:0] PF_REFILL_LEN = 8'd3;   // D$ refill burst: 4 x 64 bit
`endif
  `define PF_CLU  dut.compute_engine_instance

  // ---- AXI ID map of the lane cache input (all widths from dpa_pkg, nothing hardcoded) ----
  //   cache id (dpa_pkg::CacheIdWidth) = { cache_mux select bit, CE uncore id (dpa_pkg::ce_IdWidthToUncore) }; select 0 = CE (slave port 0), 1 = PW/PR (kvs_dma, ids 0)
  //   CE uncore id = the CE crossbar's slave-port index (the port-select bits, prepended at the MSB):
  //     CE_VEX : port 2*core + {0 I$, 1 D$}                              (VexRiscv ids are constant 0 and dropped, compute_engine_vex.sv)
  //     CE_VEX2: port 3*core + {0 I$, 1 D$, 2 io}                        (VexiiRiscv ids are constant 0 and dropped, compute_engine_vex2.sv; io never reaches the cache)
  //     CE_MINI: one port per core, I$ and D$ arbitrated inside the tile and remapped: not separable by id (decode reports every CE request as D$)
  //     snitch : port 3*core + {0 core LSU, 1 FPU LSU, 2 I$}, then the core's own id bits (dpa_pkg::ce_IdWidthCore) below the port index
  localparam int unsigned PF_CE_IDW = dpa_pkg::ce_IdWidthToUncore;
  localparam int unsigned PF_CA_IDW = dpa_pkg::CacheIdWidth;
  typedef logic [PF_CE_IDW-1:0] pf_ceid_t;
  typedef logic [PF_CA_IDW-1:0] pf_caid_t;
  // D$ of core 0 (the core the probes watch; PF_CORE = vex_cluster_gen[0].core_gen[0]) as CE uncore id and as cache input id
  localparam pf_ceid_t PF_DC_CEID = pf_ceid_t'(1);
  localparam pf_caid_t PF_DC_CAID = pf_caid_t'(PF_DC_CEID);
  // owner of a cache input id: 0 CE I$, 1 CE D$, 2 PW/PR
  function automatic int pa_owner(pf_caid_t id);
    pf_ceid_t ce = id[PF_CE_IDW-1:0];
    if (id[PF_CA_IDW-1]) return 2;
`ifdef CE_VEX
    return ce[0] ? 1 : 0;
`elsif CE_VEX2
    return (int'(ce) % 3 == 0) ? 0 : 1;
`elsif CE_MINI
    return 1;
`else
    begin
      automatic int unsigned port = int'(ce >> dpa_pkg::ce_IdWidthCore) % 3;
      return (port == 2) ? 0 : 1;
    end
`endif
  endfunction

  bit perf_en = 0;
  initial perf_en = $test$plusargs("perf");
  bit pf_ref_dbg = 0; int pf_ref_dbg_n = 0;   // +pfref: print the first refill / single-line flush events of the window
  initial pf_ref_dbg = $test$plusargs("pfref");
  bit perf_run = 0;                      // steady-state window open
  logic pw_invalid_valid_q = 0;
  logic core_clk;
  assign core_clk = `PF_CORE_CLK;
  real core_period_ns = 0, core_t_last = 0;
  always @(posedge core_clk) begin
    if (perf_en && core_t_last != 0 && ($realtime - core_t_last > 1.0) && (core_period_ns == 0 || $realtime - core_t_last < core_period_ns)) core_period_ns = $realtime - core_t_last;   // min period seen (the MMCM locks after start)
    core_t_last = $realtime;
  end

  // ---------------------------------------------------------------- accumulators (window only)
  longint unsigned pf_stall_cyc = 0, pf_stall_whole = 0, pf_stall_single = 0, pf_flush_ops = 0, pf_flush_ops_single = 0;
  longint unsigned pf_core_cyc = 0;
  longint unsigned pf_unc_rd = 0, pf_dwr = 0, pf_i_ref = 0;
  real             pf_i_ref_ns = 0;
  longint unsigned pf_inv_n = 0, pf_inv_cyc = 0, pf_pr_blk = 0, pf_ce_ar_inv = 0;
  longint unsigned pf_ref_overlap = 0;
  // refills: [hm: 0 hit, 1 miss, 2 nc][ac: 0 stack, 1 globals, 2 pkt, 3 other][segment]
  localparam int NSEG = 11;
  longint unsigned pf_rn [3][4];
  real             pf_rseg [3][4][NSEG];
  real             pf_rtot [3][4];
  real             pf_rtot_inv [2];       // [0] refills not overlapping an invalidation, [1] overlapping (total latency)
  longint unsigned pf_rn_inv [2];

  function automatic void pf_clear();
    pf_stall_cyc = 0; pf_stall_whole = 0; pf_stall_single = 0; pf_flush_ops = 0; pf_flush_ops_single = 0; pf_core_cyc = 0;
    pf_unc_rd = 0; pf_dwr = 0; pf_i_ref = 0; pf_i_ref_ns = 0; pf_inv_n = 0; pf_inv_cyc = 0; pf_pr_blk = 0; pf_ce_ar_inv = 0; pf_ref_overlap = 0;
    for (int h = 0; h < 3; h++) for (int a = 0; a < 4; a++) begin
      pf_rn[h][a] = 0; pf_rtot[h][a] = 0; for (int s = 0; s < NSEG; s++) pf_rseg[h][a][s] = 0;
    end
    pf_rtot_inv[0] = 0; pf_rtot_inv[1] = 0; pf_rn_inv[0] = 0; pf_rn_inv[1] = 0;
  endfunction
  initial pf_clear();

  // ---------------------------------------------------------------- (a) flush stall, core cycles
  always @(posedge core_clk) if (perf_en && perf_run) begin
    pf_core_cyc++;
`ifndef CE_VEX2
    if (`PF_VEX.io_cpu_flush_isStall) begin
      pf_stall_cyc++;
      if (`PF_VEX.dataCache_1_io_cpu_flush_payload_singleLine) pf_stall_single++; else pf_stall_whole++;
    end
    if (`PF_VEX.dataCache_1_io_cpu_flush_valid && `PF_VEX.dataCache_1_io_cpu_flush_ready) begin
      pf_flush_ops++;
      if (pf_ref_dbg && pf_ref_dbg_n < 100 && `PF_VEX.dataCache_1_io_cpu_flush_payload_singleLine) $display("PFFL idx=%h t=%0.0f", `PF_VEX.dataCache_1_io_cpu_flush_payload_lineId, $realtime);
      if (`PF_VEX.dataCache_1_io_cpu_flush_payload_singleLine) pf_flush_ops_single++;
    end
`else
    if (`PF_VEX.PerformanceCounterPlugin_logic_commitCount == 0 && `PF_VEX.LsuPlugin_logic_onCtrl_cmbTrap_pending) begin pf_stall_cyc++; pf_stall_single++; end
    if (`PF_VEX.LsuL1Plugin_logic_lsu_ctrl_doCbm && !`PF_VEX.execute_freeze_valid) begin pf_flush_ops++; pf_flush_ops_single++; end
`endif
  end

  // ---------------------------------------------------------------- (b) D$ refill tracking: timestamps at the probe points
  // single refill outstanding (the VexRiscv D$ is blocking; VexiiRiscv: lsuL1RefillCount = 1); an overlap is counted in pf_ref_overlap
  // ts[0] AR valid at core, [1] AR hs at core, [2] xbar out, [3] dram-side CDC out, [4] after upsizer+cut, [5] cache_mux out, [6] cache decision,
  // [7] R last cache_mux out, [8] R last after cut, [9] R last at CDC out (cluster side of the upsizer), [10] R last xbar out, [11] R last at core
  real    ts [0:11];
  bit     ts_ok [0:11];
  bit     rf_act = 0, rf_miss = 0, rf_ar_seen = 0, rf_inv_ovl = 0;
  logic [31:0] rf_addr;
  real    rf_t0;

  function automatic int pf_class(logic [31:0] a);
    if (a >= 32'h8007_0000 && a < 32'h8008_0000) return 0;
    if (a >= 32'h8001_0000 && a < 32'h8002_0000) return 1;
    if (a >= 32'h8010_0000) return 2;
    return 3;
  endfunction

  real ia_t0; bit ia_seen = 0;
  always @(posedge core_clk) if (perf_en) begin
    // D$ AR
    if (`PF_DBUS.ar_valid && !rf_ar_seen && !rf_act) begin rf_t0 = $realtime; rf_ar_seen = 1; end
    if (`PF_DBUS.ar_valid && `PF_DBUS.ar_ready) begin
      if (`PF_DBUS.ar_len == PF_REFILL_LEN && `PF_DBUS.ar_addr[31]) begin
        if (rf_act && perf_run) pf_ref_overlap++;
        rf_act = 1; rf_miss = 0; rf_inv_ovl = pw_invalid_valid_q;
        rf_addr = `PF_DBUS.ar_addr;
        for (int k = 0; k < 12; k++) ts_ok[k] = 0;
        ts[0] = (rf_ar_seen ? rf_t0 : $realtime); ts[1] = $realtime; ts_ok[0] = 1; ts_ok[1] = 1;
      end else if (perf_run) pf_unc_rd++;
      rf_ar_seen = 0;
    end
`ifdef CE_VEX2
    if (`PF_UBUS.ar_valid && `PF_UBUS.ar_ready && perf_run) pf_unc_rd++;     // uncached loads: iobus
`endif
    // VexRiscv: write-through stores; VexiiRiscv: D$ write-backs
    if (`PF_DBUS.aw_valid && `PF_DBUS.aw_ready && perf_run) pf_dwr++;
    // D$ R last
    if (rf_act && `PF_DBUS.r_valid && `PF_DBUS.r_ready && `PF_DBUS.r_last) begin
      automatic int hm, ac; automatic real tt;
      ts[11] = $realtime; ts_ok[11] = 1; rf_act = 0;
      if (!ts_ok[6] && ts_ok[5]) begin ts[6] = ts[5]; ts_ok[6] = 1; end     // EC=0: no cache decision
      hm = (EC == 0) ? 2 : (rf_miss ? 1 : 0); ac = pf_class(rf_addr);
      if (perf_run && pf_ref_dbg && pf_ref_dbg_n < 100) begin pf_ref_dbg_n++; $display("PFREF %h class=%0d hm=%0d lat=%0.0f ns", rf_addr, ac, hm, ts[11]-ts[0]); end
      if (perf_run) begin
        pf_rn[hm][ac]++;
        for (int s = 0; s < NSEG; s++) if (ts_ok[s] && ts_ok[s+1]) pf_rseg[hm][ac][s] += ts[s+1] - ts[s];
        tt = ts[11] - ts[0]; pf_rtot[hm][ac] += tt;
        pf_rtot_inv[rf_inv_ovl] += tt; pf_rn_inv[rf_inv_ovl]++;
      end
    end
    // I$ refills (count and latency)
    if (`PF_IBUS.ar_valid && !ia_seen) begin ia_t0 = $realtime; ia_seen = 1; end
    if (`PF_IBUS.r_valid && `PF_IBUS.r_ready && `PF_IBUS.r_last) begin
      if (perf_run) begin pf_i_ref++; pf_i_ref_ns += $realtime - ia_t0; end
      ia_seen = 0;
    end
  end

  always @(posedge axis_clk) if (perf_en && rf_act) begin
    if (ts_ok[1] && !ts_ok[2] && `PF_CLU.axi_dram[0].ar_valid && `PF_CLU.axi_dram[0].ar_ready && `PF_CLU.axi_dram[0].ar_id == PF_DC_CEID) begin ts[2] = $realtime; ts_ok[2] = 1; end
    if (ts_ok[2] && !ts_ok[3] && `PF_CLU.axi_cdc2out_dram[0].ar_valid && `PF_CLU.axi_cdc2out_dram[0].ar_ready && `PF_CLU.axi_cdc2out_dram[0].ar_id == PF_DC_CEID) begin ts[3] = $realtime; ts_ok[3] = 1; end
    if (ts_ok[3] && !ts_ok[4] && dut.axim_ce_to_cache[0].ar_valid && dut.axim_ce_to_cache[0].ar_ready && dut.axim_ce_to_cache[0].ar_id == PF_DC_CEID) begin ts[4] = $realtime; ts_ok[4] = 1; end
    if (ts_ok[4] && !ts_ok[5] && dut.axim_cmux_to_cache[0].ar_valid && dut.axim_cmux_to_cache[0].ar_ready && dut.axim_cmux_to_cache[0].ar_id == PF_DC_CAID) begin ts[5] = $realtime; ts_ok[5] = 1; end
    if (ts_ok[5] && !ts_ok[7] && dut.axim_cmux_to_cache[0].r_valid && dut.axim_cmux_to_cache[0].r_ready && dut.axim_cmux_to_cache[0].r_last && dut.axim_cmux_to_cache[0].r_id == PF_DC_CAID) begin ts[7] = $realtime; ts_ok[7] = 1; end
    if (ts_ok[7] && !ts_ok[8] && dut.axim_ce_to_cache[0].r_valid && dut.axim_ce_to_cache[0].r_ready && dut.axim_ce_to_cache[0].r_last && dut.axim_ce_to_cache[0].r_id == PF_DC_CEID) begin ts[8] = $realtime; ts_ok[8] = 1; end
    if (ts_ok[8] && !ts_ok[9] && `PF_CLU.axi_cdc2out_dram[0].r_valid && `PF_CLU.axi_cdc2out_dram[0].r_ready && `PF_CLU.axi_cdc2out_dram[0].r_last && `PF_CLU.axi_cdc2out_dram[0].r_id == PF_DC_CEID) begin ts[9] = $realtime; ts_ok[9] = 1; end
    if (ts_ok[9] && !ts_ok[10] && `PF_CLU.axi_dram[0].r_valid && `PF_CLU.axi_dram[0].r_ready && `PF_CLU.axi_dram[0].r_last && `PF_CLU.axi_dram[0].r_id == PF_DC_CEID) begin ts[10] = $realtime; ts_ok[10] = 1; end
  end

  // lane cache hit / miss decision for the D$ id (cache_filter S2 lookup: s2_v_q, s2_q.{is_wr,id}, s2_hit). Depends on cache_filter probes (cache_subsystem/doc/uarch_cache_v2.md s10).
  if (EC) begin : gen_pf_filter
    always @(posedge axis_clk) if (perf_en && rf_act && ts_ok[5] && !ts_ok[6]) begin
      if (`LCF.s2_v_q && !`LCF.s2_q.is_wr && `LCF.s2_q.id == PF_DC_CAID) begin
        ts[6] = $realtime; ts_ok[6] = 1;
        rf_miss = !`LCF.s2_hit;
      end
    end
  end

  // ---------------------------------------------------------------- (e) lane cache invalidation (dm_control -> cache_filter), axis cycles
  longint unsigned inv_t0 = 0; bit inv_open = 0;
  always @(posedge axis_clk) if (perf_en) begin
    pw_invalid_valid_q <= dut.pw_invalid_valid;
    if (dut.pw_invalid_valid && !inv_open) begin inv_open = 1; inv_t0 = cyc_axis; end
    if (inv_open && dut.pw_invalid_valid && dut.pw_invalid_done) begin
      inv_open = 0;
      if (perf_run) begin pf_inv_n++; pf_inv_cyc += cyc_axis - inv_t0 + 1; end
    end
    if (perf_run && dut.pw_invalid_valid && dut.axim_pw_cache.ar_valid && !dut.axim_pw_cache.ar_ready) pf_pr_blk++;
    if (perf_run && dut.pw_invalid_valid && dut.axim_ce_to_cache[0].ar_valid && !dut.axim_ce_to_cache[0].ar_ready) pf_ce_ar_inv++;
  end

  // ---------------------------------------------------------------- (c) events on the CE desc port: VALID seen, TX post
  logic [31:0] pf_ce_ar_a = 0, pf_ce_aw_a = 0;
  longint unsigned pf_n_post = 0, pf_n_valid = 0;
  bit  pf_valid_armed = 1;
  real pf_t_valid = 0, pf_t_post_last = 0, pf_t_win0 = 0, pf_t_win1 = 0, pf_handle_sum = 0, pf_loop_min = 1e12, pf_loop_max = 0;
  int  pf_skip = 24, pf_npk = 0;
  bit  pf_win_done = 0;
  bit  pf_seq_fix = 0;                       // set by t_perf for the coherence payload with data checking
  int  pf_slot_posts [128];                  // CE TX posts per ring slot
  initial for (int i = 0; i < 128; i++) pf_slot_posts[i] = 0;
  always @(posedge axis_clk) if (perf_en && axis_rstn) begin
    if (dut.axi_cdc2mux_desc[0].ar_valid && dut.axi_cdc2mux_desc[0].ar_ready) pf_ce_ar_a = dut.axi_cdc2mux_desc[0].ar_addr;
    if (dut.axi_cdc2mux_desc[0].aw_valid && dut.axi_cdc2mux_desc[0].aw_ready) pf_ce_aw_a = dut.axi_cdc2mux_desc[0].aw_addr;
    // RX ring entry read by the CE with tag VALID (first read of the entry only: the payload reads ->len afterwards)
    if (dut.axi_cdc2mux_desc[0].r_valid && dut.axi_cdc2mux_desc[0].r_ready && dut.axi_cdc2mux_desc[0].r_last &&
        pf_ce_ar_a >= 32'h1000_0400 && pf_ce_ar_a < 32'h1000_0C00 && dut.axi_cdc2mux_desc[0].r_data[15:0] == 16'(desc_pkg::VALID) && pf_valid_armed) begin
      pf_t_valid = $realtime; pf_n_valid++; pf_valid_armed = 0;
    end
    // TX post: the tag store (2 bytes, value VALID) into the TX ring
    if (dut.axi_cdc2mux_desc[0].w_valid && dut.axi_cdc2mux_desc[0].w_ready && pf_ce_aw_a >= 32'h1000_0C00 && pf_ce_aw_a < 32'h1000_1000 &&
        dut.axi_cdc2mux_desc[0].w_strb[1:0] == 2'b11 && dut.axi_cdc2mux_desc[0].w_strb[7:2] == 0 && dut.axi_cdc2mux_desc[0].w_data[15:0] == 16'(desc_pkg::VALID)) begin
      pf_n_post++; pf_valid_armed = 1;
      // expected seq (bytes 8/9 of the packet): the payload numbers the packets in the order it handles them, and it starts scanning the ring at
      // whatever slot is VALID first (not always slot 0), so TX packet k carries seq = (CE post count before its post), not k. Packet k sits in slot k%128 (lap k/128);
      // patch its expectation at its post (the TX monitor sees it much later). All other bytes stay exactly as coh_xform predicts.
      if (pf_seq_fix) begin
        automatic int slot = int'((pf_ce_aw_a - 32'h1000_0C00) >> 3);
        automatic int k = slot + 128 * pf_slot_posts[slot];
        automatic int qi = k - int'(txm.n_pkts);
        pf_slot_posts[slot]++;
        if (qi < 0 || qi >= txm.exp_q.size() || txm.exp_q[qi].id != k) tb_err($sformatf("perf: TX post slot %0d lap %0d: packet %0d not in the expected queue (qi %0d, size %0d)", slot, k / 128, k, qi, txm.exp_q.size()));
        else begin txm.exp_q[qi].data[8] = 8'(pf_n_post - 1); txm.exp_q[qi].data[9] = 8'((pf_n_post - 1) >> 8); end
      end
      if (pf_n_post == pf_skip) begin pf_clear(); perf_run = 1; pf_t_win0 = $realtime; pf_handle_sum = 0; pf_loop_min = 1e12; pf_loop_max = 0; end
      else if (perf_run) begin
        pf_handle_sum += $realtime - pf_t_valid;
        if ($realtime - pf_t_post_last < pf_loop_min) pf_loop_min = $realtime - pf_t_post_last;
        if ($realtime - pf_t_post_last > pf_loop_max) pf_loop_max = $realtime - pf_t_post_last;
      end
      if (pf_n_post == pf_npk && perf_run) begin perf_run = 0; pf_t_win1 = $realtime; pf_win_done = 1; end
      pf_t_post_last = $realtime;
    end
  end

  // start-up trace: first events (axis cycles)
  longint unsigned pf_c_post1 = 0, pf_c_prar1 = 0, pf_c_tx1 = 0, pf_c_sent1 = 0, pf_c_sentN = 0;
  always @(posedge axis_clk) if (perf_en && axis_rstn) begin
    if (pf_c_post1 == 0 && pf_n_post == 1) pf_c_post1 = cyc_axis;
    if (pf_c_prar1 == 0 && pr_ar_cnt > 1) pf_c_prar1 = cyc_axis;
    if (pf_c_tx1 == 0 && txm.n_beats == 1) pf_c_tx1 = cyc_axis;
  end

  // +pfdbg: PR / CE desc port events of the first TX-ring accesses
  bit pf_dbg = 0; int pf_dbg_n = 0;
  initial pf_dbg = $test$plusargs("pfdbg");
  always @(posedge axis_clk) if (pf_dbg && axis_rstn && cyc_axis > 25000 && pf_dbg_n < 40) begin
    if (dut.axim_pr_to_desc.ar_valid && dut.axim_pr_to_desc.ar_ready) begin $display("[%0t] PRDBG AR %h len=%0d", $time, dut.axim_pr_to_desc.ar_addr, dut.axim_pr_to_desc.ar_len); pf_dbg_n++; end
    if (dut.axim_pr_to_desc.r_valid && dut.axim_pr_to_desc.r_ready) $display("[%0t] PRDBG R  %h last=%b", $time, dut.axim_pr_to_desc.r_data, dut.axim_pr_to_desc.r_last);
    if (dut.axi_cdc2mux_desc[0].w_valid && dut.axi_cdc2mux_desc[0].w_ready && pf_ce_aw_a >= 32'h1000_0C00) $display("[%0t] PRDBG CE W aw=%h data=%h strb=%h", $time, pf_ce_aw_a, dut.axi_cdc2mux_desc[0].w_data, dut.axi_cdc2mux_desc[0].w_strb);
  end

  `include "tb_dpa_lane_prof.svh"

  // ---------------------------------------------------------------- report + the test
  task automatic pf_report(string tag);
    int    np = pf_npk - pf_skip;          // packets in the window (posts pf_skip+1 .. pf_npk)
    real   tw = pf_t_win1 - pf_t_win0, cp = (core_period_ns > 0) ? core_period_ns : 4.0;
    real   loop_cyc = tw / np / cp, hand_cyc = pf_handle_sum / np / cp;
    longint unsigned nrefill = 0, n_st = 0, n_gl = 0, n_pk = 0, n_ot = 0;
    real   rtot = 0, rtot_stack = 0, rtot_pkt = 0, rtot_glob = 0;
    for (int h = 0; h < 3; h++) for (int a = 0; a < 4; a++) begin
      nrefill += pf_rn[h][a]; rtot += pf_rtot[h][a];
      case (a)
        0: begin n_st += pf_rn[h][a]; rtot_stack += pf_rtot[h][a]; end
        1: begin n_gl += pf_rn[h][a]; rtot_glob  += pf_rtot[h][a]; end
        2: begin n_pk += pf_rn[h][a]; rtot_pkt   += pf_rtot[h][a]; end
        default: n_ot += pf_rn[h][a];
      endcase
    end
    $display("PERF[%s] window: %0d packets in %0.0f ns (core clk %0.2f ns, %0d core cycles in window)", tag, np, tw, cp, pf_core_cyc);
    $display("PERF[%s] loop   : %0.1f core cycles/packet (min %0.0f max %0.0f), %0.2f us/packet, %0.2f kpkt/s per core; handle (VALID seen -> TX post) %0.1f cycles, rest (poll/arm/post) %0.1f",
             tag, loop_cyc, pf_loop_min / cp, pf_loop_max / cp, tw / np / 1000.0, np / tw * 1e6, hand_cyc, loop_cyc - hand_cyc);
    $display("PERF[%s] flush  : stall %0.1f cycles/packet (whole %0.1f, single-line %0.1f), %0.1f flush ops/packet (single-line %0.1f), %0.1f cycles/op",
             tag, real'(pf_stall_cyc) / np, real'(pf_stall_whole) / np, real'(pf_stall_single) / np, real'(pf_flush_ops) / np, real'(pf_flush_ops_single) / np,
             (pf_flush_ops > 0) ? real'(pf_stall_cyc) / pf_flush_ops : 0.0);
    $display("PERF[%s] refill : %0.1f D$ refills/packet (stack %0.1f, globals/payload %0.1f, packet buf %0.1f, other %0.1f), latency total %0.1f cycles/packet (stack %0.1f, globals %0.1f, pkt %0.1f), avg %0.1f cycles/refill; overlap %0d",
             tag, real'(nrefill) / np, real'(n_st) / np, real'(n_gl) / np, real'(n_pk) / np, real'(n_ot) / np, rtot / np / cp, rtot_stack / np / cp, rtot_glob / np / cp, rtot_pkt / np / cp,
             (nrefill > 0) ? rtot / nrefill / cp : 0.0, pf_ref_overlap);
    $display("PERF[%s] other  : uncached rd %0.1f/pkt, D$ write-through stores (vex2: write-backs) %0.1f/pkt, I$ refills %0.2f/pkt (avg %0.1f cycles), core cycles not in flush stall / D$ refill %0.1f/pkt",
             tag, real'(pf_unc_rd) / np, real'(pf_dwr) / np, real'(pf_i_ref) / np, (pf_i_ref > 0) ? pf_i_ref_ns / pf_i_ref / cp : 0.0, loop_cyc - real'(pf_stall_cyc) / np - rtot / np / cp);
    $display("PERF[%s] inval  : %0.2f events/pkt, %0.1f axis cycles/pkt (invalid_valid high -> done, %0.1f per event), PR AR blocked during inval %0.1f cyc/pkt, CE AR blocked during inval %0.1f cyc/pkt, refills overlapping an inval %0d, avg lat %0.1f (overlap) vs %0.1f (no overlap) cycles",
             tag, real'(pf_inv_n) / np, real'(pf_inv_cyc) / np, (pf_inv_n > 0) ? real'(pf_inv_cyc) / pf_inv_n : 0.0, real'(pf_pr_blk) / np, real'(pf_ce_ar_inv) / np,
             pf_rn_inv[1], (pf_rn_inv[1] > 0) ? pf_rtot_inv[1] / pf_rn_inv[1] / cp : 0.0, (pf_rn_inv[0] > 0) ? pf_rtot_inv[0] / pf_rn_inv[0] / cp : 0.0);
    for (int h = 0; h < 3; h++) for (int a = 0; a < 4; a++) if (pf_rn[h][a] > 0) begin
      string s;
      s = $sformatf("PERF[%s] seg    : %s/%s n=%0d (%0.1f/pkt) total %0.1f cyc = [corehs,core>xbar,cdc,upsz+cut,cmux,filter,data,Rcmux>cut,Rcut>upsz,Rcdc,Rxbar>core]:",
                    tag, (h == 0) ? "hit" : (h == 1) ? "miss" : "nc", (a == 0) ? "stack" : (a == 1) ? "globals" : (a == 2) ? "pkt" : "other",
                    pf_rn[h][a], real'(pf_rn[h][a]) / np, pf_rtot[h][a] / pf_rn[h][a] / cp);
      for (int k = 0; k < NSEG; k++) s = {s, $sformatf(" %0.1f", pf_rseg[h][a][k] / pf_rn[h][a] / cp)};
      $display("%s", s);
    end
  endtask

  task automatic t_perf();
    int npk = 300, sz = 512, mm = 3, hbm_lat = 40, nbuf = 256, hd = 42, win = 0;
    bit nocheck = $test$plusargs("nocheck");
    bit loopfw = $test$plusargs("loop");      // loopback payload (descriptors_test): the CE never touches the data, TX = RX
    int txbp = 0;                              // +txbp=<pct>: TX ready probability in percent (0 = always ready)
    longint unsigned t0, tw; string path; pkt_t p; logic [31:0] d;
    void'($value$plusargs("npkts=%d", npk)); void'($value$plusargs("sz=%d", sz)); void'($value$plusargs("mode=%d", mm));
    void'($value$plusargs("hbm_lat=%d", hbm_lat)); void'($value$plusargs("win=%d", win)); void'($value$plusargs("skip=%d", pf_skip));
    if (!$value$plusargs("payload=%s", path)) path = "dpa_coh.hex";
    if (loopfw) begin if (!$value$plusargs("loopfw=%s", path)) tb_err("+loop needs +loopfw=<dpa_loopback.hex>"); end
    void'($value$plusargs("txbp=%d", txbp));
    if (!perf_en) tb_err("perf test needs +perf");
    pf_npk = npk;
    void'($value$plusargs("wend=%d", pf_npk));   // +wend=<n>: window closes at the n-th CE TX post (n < npkts keeps the RX side saturated during the window)
    if (!$test$plusargs("hbm_default")) begin hbm.rd_lat_min = hbm_lat; hbm.rd_lat_max = 0; hbm.wr_lat_max = 0; hbm.arw_rdy_pct = 100; end
    coh_boot(path, 32'h8010_0000, 32'd2048, nbuf, 2048, 0);
    if (nocheck) txm.check_en = 0;
    pf_seq_fix = !nocheck && !loopfw;
    if (txbp > 0) begin txm.bp_mode = 1; txm.bp_pct = txbp; end
    t0 = cyc_axis;
    for (int i = 0; i < npk; i++) begin
      hd = (mm == 1 && sz > 128) ? 128 : 42;
      p = mk_pkt(sz, mm, i, 0, hd);
      if (!nocheck) begin pkt_t ep; if (loopfw) ep = p; else ep = '{data: coh_xform(p.data, i), id: i, mode: mm, hdr: hd, grp: 0}; txm.expect_pkt(ep); end
      while (win > 0 && (i - int'(txm.n_pkts)) >= win) @(posedge axis_clk);
      send_pkt(p, 0);
    end
    pf_c_sentN = cyc_axis;
    tw = cyc_axis;
    while (txm.n_pkts < npk) begin
      @(posedge axis_clk);
      if (cyc_axis - tw > 100000000) begin tb_err("perf: TX drain timeout"); return; end
    end
    wait_cycles(200);
    if (!pf_win_done) tb_err("perf: steady-state window never closed");
    else begin
      pf_report($sformatf("sz=%0d m=%0d win=%0d lat=%0d EC=%0d", sz, mm, win, hbm_lat, EC));
      $display("PROF cfg: sz=%0d mode=%0d win=%0d hbm_lat=%0d ec=%0d L=%0d loop=%0d txbp=%0d fw=%s npkts=%0d skip=%0d wend=%0d core=%s", sz, mm, win, hbm_lat, EC, L, loopfw, txbp, loopfw ? "loop" : "coh", npk, pf_skip, pf_npk, PF_CORE_NAME);
      prof_report($sformatf("sz=%0d m=%0d win=%0d lat=%0d EC=%0d L=%0d", sz, mm, win, hbm_lat, EC, L), pf_npk - pf_skip);
    end
    $display("PERF start-up (axis cycles): first CE TX post %0d, second PR desc AR %0d, first TX beat %0d, sending done %0d", pf_c_post1, pf_c_prar1, pf_c_tx1, pf_c_sentN);
    $display("PERF total: %0d packets sent and seen on TX in %0d axis cycles (incl. start-up)", npk, cyc_axis - t0);
    if (!nocheck && !loopfw) begin
      host.rd(32'h094, d); if (d !== 0) tb_err($sformatf("perf: CE self-check failed %0d times", d));
    end
  endtask
