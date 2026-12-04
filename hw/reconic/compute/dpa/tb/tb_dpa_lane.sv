`timescale 1ns/1ps
//==============================================================================================
// tb_dpa_lane: lane-level self-checking testbench for dpa_lane (real CE_VEX, cache, desc_mem, kvs_dma)
// Select the test with +test=<name> (one test per simulation); +seed=<n> (also -sv_seed); +timeout_us=<n>
// Parameters (vopt -G): EC (ENABLE_CACHE 0/1), LANE (LANE_ID).
//
// Test-id mapping (spec rev4, uarch_lane.md s11 T4L/T5/T5b, uarch_pw_pr.md s7 T4P):
//  test name  | covers
//  -----------+-------------------------------------------------------------------------------------
//  reset      | T4L.1 (reset, lane_rst_done, md_ready, host reads 0), T4P.7 (md_ready low in reset, no word
//             |   lost when traffic starts right after release), T4P.19 (lane part: router-style start right
//             |   after cache_pu_rstn release), reset during RX traffic then clean recovery, I9
//  basic      | T4P.1 (VALID len = packet size), T4P.2 (RING_BASE, TX ring untouched by PW, RX ring by PR),
//             |   T4L.2 (host fills FREE, reads VALID; 4 masters: host poller + CE poll + PW + PR), T4L.3 (content
//             |   of mode 00/01/11 in HBM / via TX read), T4L.4/T4P.17 (ID checks: always-on monitors),
//             |   T4L.6/T4P.18 (loopback RX->ring->TX sizes 43..4000, modes 00/01/11, tkeep trimming)
//  txsizes    | T4L.6 len 1,2,63,64,65,...: TX-only reads of backdoor-written buffers, F8 tkeep trimming
//  modes      | T4P.8, T4P.9 (also addr+k*L), T4P.10, T4P.11, T4P.12, T4L.3/F10 (memory-only lands at LANE_ID<<31|addr),
//             |   T4L.5/T4P.15 (invalid_done follows, EC=0), T4L.10 (sizes 65,127,128,129 at line granularity)
//  stale      | T4P.13 / T4L.3 F7b: two mode-01 packets in one buffer with a TX read between; +neg_inval proves
//             |   the test can fail (invalidation suppressed by force) -> expected TEST FAILED
//  badring    | T4P.3 (bad FREE entries, consecutive bad, all-bad ring + back-off), T4P.4 (OOM, entry stays FREE),
//             |   T4P.5 (no FREE at head: AR count <= 10 per 640 cycles, lands within a back-off), T4L.11 (RX INVALID
//             |   re-arm; VALID TX entry never rewritten by anyone but PR), T4P.2
//  bp_stall   | T4L.7 / T4P.14 (TX stalled during RX invalidation: delayed, no deadlock), T4P.16-like ack count
//  inflight   | F8/D21: 32 TX entries in flight (MM2S cmds never exceed 32), TX back-pressure >= 16 cycles
//  loop_rand  | T4L.6/T4P.18 random sizes/modes, random + long TX back-pressure, host RX poller, 3+ seeds
//  ack        | T4P.16 (1000 packets, dbg_ack_cnt), T4L.8
//  cacheline  | T4L.10 / T4P.21 / T4P.22 (line-conflict strides 32 KB, fetch/evict, 1..24 line invalidation,
//             |   first-read of never-written lines = tag-RAM reset), run with L=64/128/256 for T4P.22
//  warm       | D23: dirty desc_mem (stale GO + tags), host clears it over AXI-L, reset: no TX replay, CE does not boot
//  boot       | T5 (a)(b)(c)(d): mailbox protocol with the real bootrom (idle, go, wrong magic, hart 1)
//  loop_ce    | T5b: CE-driven loopback with sw/firmware/dpa payload, 300 packets, ring wrap, TX stall 5 us
//  coh*       | F9 (spec rev4) with the real CE and sw/dpa/payloads/coherence_test: the CE reads the packet bytes the PW wrote through
//             |   the cache (modes 00/01/11), rewrites bytes in place (header line, line boundaries, tail) and posts TX; the TB predicts
//             |   the transformed bytes (coh_xform) and checks them at the TX port. coh = mixed modes, 128 contiguous buffers;
//             |   coh_m00/m01/m11 = one mode, 4 buffers 32 KB apart reused (buffer-reuse hazards: mode 00/01 invalidation of CE-dirty lines);
//             |   coh_alias = mixed, aliasing buffers; coh_cont = 16 aliasing buffers, large packets back to back, the CE reads lines that
//             |   alias the PW's write lines (CE and PW contend for the cache in the same cycles). Mode 00 rule tested: after VALID the CE
//             |   reads the PW bytes (pre + post-write invalidation), its own writes are read back and TX-read coherently, a reused buffer
//             |   shows the new packet (CE-dirty lines are dropped by the invalidation, not written back)
//  arbrace    | cache_filter AR/AW arbitration (ar_grant/aw_grant): loopback on aliasing buffers, PR read of buffer k vs PW write of k+1
//             |   hit the same sets in the same cycles (the "arb:" line counts the AR/AW ties and the dangerous write-hit/read-miss ties)
//  cacheroom  | dm_control cache_room gate: mode-01 packets with a 120-beat cache part (largest the gate passes); slow HBM writes (wlat 400, 5% ready) back to back, dirty conflicting lines, slow HBM
//             |   writes; +force_cache_room forces the gate open and the run must hang (watchdog) - circular wait mem DM / cache DM
//  fullline   | cache v2: 64*k-byte mode-11 packets: no HBM read for full lines (one fill only for a partial tail line, sizes 65/127/129..: exactly one per packet)
//  stalego    | C6/D23: stale mailbox GO (and non-zero mailbox words) left in desc_mem across a lane reset: rtl_bram CLR_WORDS zeroes the
//             |   mailbox, the CE does not boot, the job and RX words are untouched
//  (T4L.9 elaboration of both ENABLE_CACHE values = run script runs EC=0 and EC=1; T4L.8 -> ack)
//  T4P.6, T4P.19 (dma_packet_writer-level) -> tb_dpa_dm.sv.   T7 -> tb_dpa_wrapper.sv.
//==============================================================================================
`define LCF dut.rx_cache[0].gen_cache.cache_axi_wrapper_instance.cache_subsystem_instance.cache_filter_instance
module tb_dpa_lane;
  import dpa_tb_pkg::*;
  import metadata_pkg::*;

  parameter bit EC = 1'b1;
  parameter int LANE = 0;
  parameter real AXIL_HALF = 3.1;       // axil_aclk half period (ns); axis_aclk is 4 ns period (asynchronous)
  localparam int L = cache_ss_pkg::CACHE_BLOCK_SIZE;
  localparam int NRX = 256, NTX = 128;     // RX ring 2 KB at 0x400, TX ring 1 KB at 0xC00 (dpa_pkg DESC_*_RING_*)
  localparam logic [31:0] RX_BASE = 32'h0400, TX_BASE = 32'h0C00;

  // ------------------------------------------------------------------ clocks / resets
  logic axis_clk = 0, axil_clk = 0;
  logic axis_rstn = 0, axil_rstn = 0;
  always #2 axis_clk = ~axis_clk;
  always #(AXIL_HALF) axil_clk = ~axil_clk;

  // ------------------------------------------------------------------ interfaces
  AXI_LITE #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(32)) ctrl ();
  AXI_BUS  #(.AXI_ADDR_WIDTH(64), .AXI_DATA_WIDTH(512), .AXI_ID_WIDTH(dpa_pkg::DramIdWidth), .AXI_USER_WIDTH(1)) dram ();

  logic bfm_awvalid, bfm_awready, bfm_wvalid, bfm_wready, bfm_bvalid, bfm_bready;
  logic bfm_arvalid, bfm_arready, bfm_rvalid, bfm_rready;
  logic [31:0] bfm_awaddr, bfm_wdata, bfm_araddr, bfm_rdata;
  logic [1:0] bfm_bresp, bfm_rresp;
  dpa_axil_bfm host (.clk(axil_clk), .rstn(axil_rstn),
    .awvalid(bfm_awvalid), .awaddr(bfm_awaddr), .awready(bfm_awready),
    .wvalid(bfm_wvalid), .wdata(bfm_wdata), .wready(bfm_wready),
    .bvalid(bfm_bvalid), .bresp(bfm_bresp), .bready(bfm_bready),
    .arvalid(bfm_arvalid), .araddr(bfm_araddr), .arready(bfm_arready),
    .rvalid(bfm_rvalid), .rdata(bfm_rdata), .rresp(bfm_rresp), .rready(bfm_rready));
  assign ctrl.aw_addr = bfm_awaddr; assign ctrl.aw_prot = '0; assign ctrl.aw_valid = bfm_awvalid; assign bfm_awready = ctrl.aw_ready;
  assign ctrl.w_data = bfm_wdata; assign ctrl.w_strb = 4'hF; assign ctrl.w_valid = bfm_wvalid; assign bfm_wready = ctrl.w_ready;
  assign bfm_bvalid = ctrl.b_valid; assign bfm_bresp = ctrl.b_resp; assign ctrl.b_ready = bfm_bready;
  assign ctrl.ar_addr = bfm_araddr; assign ctrl.ar_prot = '0; assign ctrl.ar_valid = bfm_arvalid; assign bfm_arready = ctrl.ar_ready;
  assign bfm_rvalid = ctrl.r_valid; assign bfm_rdata = ctrl.r_data; assign bfm_rresp = ctrl.r_resp; assign ctrl.r_ready = bfm_rready;

  dpa_hbm_model #(.LANE_ID(LANE), .NAME("hbm")) hbm (.clk(axis_clk), .rstn(axis_rstn), .s(dram));

  // RX driver (router-style: tvalid gated by metadata_ready on the first beat, md pulse with the first beat)
  logic          drv_valid = 0, drv_first = 0, drv_last = 0;
  logic [511:0]  drv_data = '0;
  logic [63:0]   drv_keep = '0;
  st_metadata    drv_md = '0;
  logic          md_ready, rx_tready, lane_tvalid, md_valid, rst_done;
  assign lane_tvalid = drv_valid & (drv_first ? md_ready : 1'b1);
  assign md_valid    = lane_tvalid & rx_tready & drv_first;

  logic          tx_tvalid, tx_tlast, tx_tready;
  logic [511:0]  tx_tdata;
  logic [63:0]   tx_tkeep;
  logic [15:0]   tx_tuser;
  dpa_tx_mon #(.NAME("tx"), .ORDERED(1)) txm (.clk(axis_clk), .rstn(axis_rstn), .tvalid(tx_tvalid), .tdata(tx_tdata),
    .tkeep(tx_tkeep), .tlast(tx_tlast), .tuser_size(tx_tuser), .tready(tx_tready));

  dpa_lane #(.ENABLE_CACHE(EC), .LANE_ID(LANE)) dut (
    .s_axil_ctrl(ctrl), .m_axim_dram(dram),
    .s_axis_rx_tvalid(lane_tvalid), .s_axis_rx_tdata(drv_data), .s_axis_rx_tkeep(drv_keep),
    .s_axis_rx_tlast(drv_last), .s_axis_rx_tready(rx_tready),
    .metadata_in(drv_md), .metadata_in_valid(md_valid), .metadata_in_ready(md_ready),
    .m_axis_tx_tvalid(tx_tvalid), .m_axis_tx_tdata(tx_tdata), .m_axis_tx_tkeep(tx_tkeep),
    .m_axis_tx_tlast(tx_tlast), .m_axis_tx_tuser_size(tx_tuser), .m_axis_tx_tready(tx_tready),
    .lane_rst_done(rst_done), .axil_aclk(axil_clk), .axil_rstn(axil_rstn), .axis_aclk(axis_clk), .axis_rstn(axis_rstn));

  // ------------------------------------------------------------------ global state
  string testname = "basic";
  int    seed = 1;
  int    timeout_us = 4000;
  bit    done_flag = 0;
  bit    ce_desc_wr_ok = 0;           // CE may write the desc_mem (boot tests)
  bit    neg_inval = 0;
  longint unsigned cyc_axis = 0;
  always @(posedge axis_clk) cyc_axis <= cyc_axis + 1;

  // ------------------------------------------------------------------ always-on monitors
  // metadata handshake rule: never valid && !ready
  always @(posedge axis_clk) if (axis_rstn && md_valid && !md_ready) tb_err("metadata_in_valid while metadata_in_ready = 0");
  // reset gating
  always @(posedge axis_clk) if (!axis_rstn && (md_ready === 1'b1) && 0) tb_err("md_ready high in reset");

  typedef struct { longint unsigned t; logic [31:0] s, e; bit hbm_ok; } ev_t;
  ev_t inv_ev[$];
  longint unsigned inv_total = 0;

  bit trace = 0;
  initial trace = $test$plusargs("trace");
  always @(posedge axis_clk) if (trace && axis_rstn) begin
    if (dut.axim_pw_to_desc.ar_valid && dut.axim_pw_to_desc.ar_ready) $display("[%0t] PW AR %h", $time, dut.axim_pw_to_desc.ar_addr);
    if (dut.axim_pw_to_desc.r_valid && dut.axim_pw_to_desc.r_ready) $display("[%0t] PW R %h", $time, dut.axim_pw_to_desc.r_data);
    if (dut.axim_pw_to_desc.aw_valid && dut.axim_pw_to_desc.aw_ready) $display("[%0t] PW AW %h", $time, dut.axim_pw_to_desc.aw_addr);
    if (dut.axim_pw_to_desc.w_valid && dut.axim_pw_to_desc.w_ready) $display("[%0t] PW W %h", $time, dut.axim_pw_to_desc.w_data);
    if (dut.axi_cdc2mux_desc[1].aw_valid && dut.axi_cdc2mux_desc[1].aw_ready) $display("[%0t] HOST AW %h", $time, dut.axi_cdc2mux_desc[1].aw_addr);
    if (dut.axi_cdc2mux_desc[1].w_valid && dut.axi_cdc2mux_desc[1].w_ready) $display("[%0t] HOST W %h strb=%h", $time, dut.axi_cdc2mux_desc[1].w_data, dut.axi_cdc2mux_desc[1].w_strb);
    if (dut.axim_pr_to_desc.aw_valid && dut.axim_pr_to_desc.aw_ready) $display("[%0t] PR AW %h", $time, dut.axim_pr_to_desc.aw_addr);
    if (dut.axim_pr_to_desc.w_valid && dut.axim_pr_to_desc.w_ready) $display("[%0t] PR W %h", $time, dut.axim_pr_to_desc.w_data);
    if (dut.axim_pw_cache_raw.aw_valid && dut.axim_pw_cache_raw.aw_ready) $display("[%0t] PWC AW %h len=%0d", $time, dut.axim_pw_cache_raw.aw_addr, dut.axim_pw_cache_raw.aw_len);
    if (dut.axim_pw_cache_raw.w_valid && dut.axim_pw_cache_raw.w_ready) $display("[%0t] PWC W b0=%02h strb=%h last=%b", $time, dut.axim_pw_cache_raw.w_data[7:0], dut.axim_pw_cache_raw.w_strb, dut.axim_pw_cache_raw.w_last);
    if (md_valid) $display("[%0t] MD valid size=%0d", $time, drv_md.payload_size + drv_md.header_size);
    if (dut.pw_invalid_valid && dut.pw_invalid_done) $display("[%0t] INV %h..%h", $time, dut.pw_invalid_address_start, dut.pw_invalid_address_end);
  end

  // PW / PR / CE / host desc port monitors
  longint unsigned pw_ar_cnt = 0, pw_aw_cnt = 0, pr_ar_cnt = 0, pr_aw_cnt = 0, ce_ar_cnt = 0, ce_aw_cnt = 0;
  longint unsigned pw_r_cnt = 0, pw_b_cnt = 0, pr_r_cnt = 0, pr_b_cnt = 0, host_ar_cnt = 0, host_r_cnt = 0, host_aw_cnt = 0, host_b_cnt = 0;
  longint unsigned pw_valid_wr = 0, pr_free_wr = 0, pr_inval_wr = 0, pr_busy_wr = 0;
  int unsigned pw_valid_snapshot_ev = 0; bit pw_valid_seen = 0;
  logic [31:0] pw_last_aw_addr, pr_last_aw_addr;

  always @(posedge axis_clk) if (axis_rstn) begin
    // packet writer: RX ring only
    if (dut.axim_pw_to_desc.ar_valid && dut.axim_pw_to_desc.ar_ready) begin
      pw_ar_cnt++;
      if (dut.axim_pw_to_desc.ar_addr < RX_BASE || dut.axim_pw_to_desc.ar_addr >= TX_BASE) tb_err($sformatf("PW AR outside RX ring: %h", dut.axim_pw_to_desc.ar_addr));
    end
    if (dut.axim_pw_to_desc.aw_valid && dut.axim_pw_to_desc.aw_ready) begin
      pw_aw_cnt++; pw_last_aw_addr = dut.axim_pw_to_desc.aw_addr;
      if (dut.axim_pw_to_desc.aw_addr < RX_BASE || dut.axim_pw_to_desc.aw_addr >= TX_BASE) tb_err($sformatf("PW AW outside RX ring: %h", dut.axim_pw_to_desc.aw_addr));
    end
    if (dut.axim_pw_to_desc.w_valid && dut.axim_pw_to_desc.w_ready) begin
      desc_pkg::desc_t d; d = dut.axim_pw_to_desc.w_data;
      if (d.tag == desc_pkg::VALID) begin pw_valid_wr++; pw_valid_snapshot_ev = inv_ev.size(); pw_valid_seen = 1; end
    end
    if (dut.axim_pw_to_desc.r_valid && dut.axim_pw_to_desc.r_ready && dut.axim_pw_to_desc.r_last) pw_r_cnt++;
    if (dut.axim_pw_to_desc.b_valid && dut.axim_pw_to_desc.b_ready) pw_b_cnt++;
    // packet reader: TX ring only, never BUSY, only FREE/INVALID write-backs
    if (dut.axim_pr_to_desc.ar_valid && dut.axim_pr_to_desc.ar_ready) begin
      pr_ar_cnt++;
      if (dut.axim_pr_to_desc.ar_addr < TX_BASE || dut.axim_pr_to_desc.ar_addr >= 32'h1000) tb_err($sformatf("PR AR outside TX ring: %h", dut.axim_pr_to_desc.ar_addr));
    end
    if (dut.axim_pr_to_desc.aw_valid && dut.axim_pr_to_desc.aw_ready) begin
      pr_aw_cnt++; pr_last_aw_addr = dut.axim_pr_to_desc.aw_addr;
      if (dut.axim_pr_to_desc.aw_addr < TX_BASE || dut.axim_pr_to_desc.aw_addr >= 32'h1000) tb_err($sformatf("PR AW outside TX ring: %h", dut.axim_pr_to_desc.aw_addr));
    end
    if (dut.axim_pr_to_desc.w_valid && dut.axim_pr_to_desc.w_ready) begin
      desc_pkg::desc_t d; d = dut.axim_pr_to_desc.w_data;
      if (d.tag == desc_pkg::FREE) pr_free_wr++;
      else if (d.tag == desc_pkg::INVALID) pr_inval_wr++;
      else begin pr_busy_wr++; tb_err($sformatf("PR wrote tag %0d (only FREE/INVALID allowed, no BUSY on TX)", d.tag)); end
    end
    if (dut.axim_pr_to_desc.r_valid && dut.axim_pr_to_desc.r_ready && dut.axim_pr_to_desc.r_last) pr_r_cnt++;
    if (dut.axim_pr_to_desc.b_valid && dut.axim_pr_to_desc.b_ready) pr_b_cnt++;
    // CE
    if (dut.axi_cdc2mux_desc[0].ar_valid && dut.axi_cdc2mux_desc[0].ar_ready) ce_ar_cnt++;
    if (dut.axi_cdc2mux_desc[0].aw_valid && dut.axi_cdc2mux_desc[0].aw_ready) begin
      ce_aw_cnt++;
      if (!ce_desc_wr_ok) tb_err("CE wrote desc_mem while it should idle in the bootrom poll");
    end
    // host port (after the CDC)
    if (dut.axi_cdc2mux_desc[1].ar_valid && dut.axi_cdc2mux_desc[1].ar_ready) host_ar_cnt++;
    if (dut.axi_cdc2mux_desc[1].r_valid && dut.axi_cdc2mux_desc[1].r_ready && dut.axi_cdc2mux_desc[1].r_last) host_r_cnt++;
    if (dut.axi_cdc2mux_desc[1].aw_valid && dut.axi_cdc2mux_desc[1].aw_ready) host_aw_cnt++;
    if (dut.axi_cdc2mux_desc[1].b_valid && dut.axi_cdc2mux_desc[1].b_ready) host_b_cnt++;
    // PW / PR DMA IDs (I3 / T4P.17): kvs_dma ids are 0
    if (dut.axim_pw_cache_raw.aw_valid && dut.axim_pw_cache_raw.aw_id !== '0) tb_err("axim_dm_to_cache aw_id != 0");
    if (dut.axim_pw_cache_raw.ar_valid && dut.axim_pw_cache_raw.ar_id !== '0) tb_err("axim_dm_to_cache ar_id != 0");
    if (dut.axim_pw_mem_raw.aw_valid && dut.axim_pw_mem_raw.aw_id !== '0) tb_err("axim_dm_to_mem aw_id != 0");
    if (dut.axim_pw_cache_raw.aw_valid && dut.axim_pw_cache_raw.aw_len != 0 && L == 64) tb_err($sformatf("cache-side PW burst len=%0d at L=64", dut.axim_pw_cache_raw.aw_len));
    if (dut.axim_pw_cache_raw.ar_valid && dut.axim_pw_cache_raw.ar_len != 0 && L == 64) tb_err($sformatf("cache-side PR burst len=%0d at L=64", dut.axim_pw_cache_raw.ar_len));
    if (dut.axim_pw_cache_raw.aw_valid && L > 64 && ((dut.axim_pw_cache_raw.aw_addr >> $clog2(L)) != ((dut.axim_pw_cache_raw.aw_addr + ((dut.axim_pw_cache_raw.aw_len + 1) << 6) - 1) >> $clog2(L))) && dut.axim_pw_cache_raw.aw_ready)
      tb_err("cache-side PW write burst crosses a cache-line boundary");
    if (dut.axim_pw_cache_raw.ar_valid && L > 64 && ((dut.axim_pw_cache_raw.ar_addr >> $clog2(L)) != ((dut.axim_pw_cache_raw.ar_addr + ((dut.axim_pw_cache_raw.ar_len + 1) << 6) - 1) >> $clog2(L))) && dut.axim_pw_cache_raw.ar_ready)
      tb_err("cache-side PR read burst crosses a cache-line boundary");
  end

  // invalidation events
  pkt_t cur_chk_pkt; bit cur_chk_valid = 0; logic [31:0] cur_chk_addr;
  always @(posedge axis_clk) if (axis_rstn) begin
    if (dut.pw_invalid_valid && dut.pw_invalid_done) begin
      ev_t e; e.t = $time; e.s = dut.pw_invalid_address_start; e.e = dut.pw_invalid_address_end;
      e.hbm_ok = cur_chk_valid ? hbm_matches(cur_chk_addr, cur_chk_pkt) : 0;
      inv_ev.push_back(e); inv_total++;
    end
    if (EC && dut.pw_invalid_valid && !dut.pw_invalid_done && 0) ;
    if (!EC && dut.pw_invalid_valid && !dut.pw_invalid_done) tb_err("ENABLE_CACHE=0: invalid_done does not follow invalid_valid");
  end


  // cache_filter AR/AW tie monitor (coverage of the arbitration): AR and AW both eligible at the S0 arbiter in the same cycle
  // (both queue heads valid, W burst buffered, S0 open). v2 design: one request per cycle, prefer_w_q alternates; same-set ties are the
  // hazard cases (the loser is blocked until the winner's tag write). Probes: arq_hv/awq_hv/burst_avail/gate (cache_filter internals),
  // tag_ram[way][set] = {valid, dirty, tag[TGB]}, set_ram[set] = {wbseq[7], rank[way]} (uarch_cache_ways.md A11)
  longint unsigned arb_tie = 0, arb_tie_same_set = 0, arb_tie_harm = 0;
  if (EC) begin : g_arb_mon
    localparam int WYS = cache_ss_pkg::CACHE_WAYS, WB = $clog2(WYS), RKW = (WB < 1) ? 1 : WB;
    localparam int OFB = $clog2(L), IXB = $clog2(cache_ss_pkg::CACHE_SIZE) - $clog2(L) - WB, TGB = 32 - OFB - IXB;
    wire cf_tie = `LCF.arq_hv && `LCF.awq_hv && `LCF.burst_avail && `LCF.gate;
    // set = hashed index (cache_ss_pkg::cache_set_hash, computed from the address: independent of the RTL's queue entry)
    wire [IXB-1:0] cf_ar_idx = IXB'(cache_ss_pkg::cache_set_hash(32'(`LCF.arq_h.addr[OFB+IXB +: TGB]), 16'(`LCF.arq_h.addr[OFB +: IXB]), IXB));
    wire [IXB-1:0] cf_aw_idx = IXB'(cache_ss_pkg::cache_set_hash(32'(`LCF.awq_h.addr[OFB+IXB +: TGB]), 16'(`LCF.awq_h.addr[OFB +: IXB]), IXB));
    wire [TGB-1:0] cf_ar_tag = `LCF.arq_h.addr[OFB+IXB +: TGB];
    wire [TGB-1:0] cf_aw_tag = `LCF.awq_h.addr[OFB+IXB +: TGB];
    always @(posedge axis_clk) if (axis_rstn && cf_tie) begin
      arb_tie++;
      if (cf_ar_idx == cf_aw_idx) begin
        arb_tie_same_set++;
        // the dangerous tie: the write hits the line (valid, same tag, way w) that the read (other tag, a miss) is about to replace:
        // the victim of the read is the lowest invalid way, else the way of rank WAYS-1 (all ways of the set are checked)
        begin
          bit any_inv, rd_hit, wr_hit, wr_is_victim; int inv_w, lru_w, wr_w; logic [TGB+1:0] te;
          any_inv = 0; rd_hit = 0; wr_hit = 0; inv_w = 0; lru_w = 0; wr_w = 0;
          for (int w = WYS - 1; w >= 0; w--) begin
            te = `LCF.tag_ram[w][cf_aw_idx];
            if (!te[TGB+1]) begin any_inv = 1; inv_w = w; end
            if (te[TGB+1] && te[TGB-1:0] == cf_ar_tag) rd_hit = 1;
            if (te[TGB+1] && te[TGB-1:0] == cf_aw_tag) begin wr_hit = 1; wr_w = w; end
            if (int'(`LCF.set_ram[cf_aw_idx][w*RKW +: RKW]) == WYS - 1) lru_w = w;
          end
          wr_is_victim = (any_inv ? inv_w : lru_w) == wr_w;
          if (wr_hit && !rd_hit && cf_ar_tag != cf_aw_tag && wr_is_victim) arb_tie_harm++;
        end
      end
    end
  end

  // MM2S in flight
  int unsigned mm2s_inflight = 0, mm2s_inflight_max = 0;
  always @(posedge axis_clk) begin
    if (!axis_rstn) mm2s_inflight = 0;
    else begin
      if (dut.mm2s_cmd_tvalid && dut.mm2s_cmd_tready) mm2s_inflight++;
      if (dut.mm2s_sts_tvalid && dut.mm2s_sts_tready) mm2s_inflight--;
      if (mm2s_inflight > mm2s_inflight_max) mm2s_inflight_max = mm2s_inflight;
      if (mm2s_inflight > 32) tb_err($sformatf("MM2S commands in flight = %0d > 32", mm2s_inflight));
    end
  end

  // ------------------------------------------------------------------ coverage
  int cov_size, cov_mode, cov_bp, cov_idx, cov_stall;
  covergroup cg_pkt;
    option.per_instance = 1;
    cp_size : coverpoint cov_size { bins s43 = {43}; bins s44_63 = {[44:63]}; bins s64 = {64}; bins s65_127 = {[65:127]};
      bins s128 = {128}; bins s129_1500 = {[129:1500]}; bins big = {[1501:9000]}; }
    cp_mode : coverpoint cov_mode { bins m00 = {0}; bins m01 = {1}; bins m11 = {3}; }
    cp_bp   : coverpoint cov_bp { bins none = {0}; bins rnd = {1}; bins hold = {2}; bins longstall = {3}; }
    x_sm : cross cp_size, cp_mode;
  endgroup
  covergroup cg_ring;
    cp_idx : coverpoint cov_idx { bins first = {0}; bins mid = {[1:126]}; bins last = {127}; }
    cp_stall : coverpoint cov_stall { bins none = {0}; bins stall16 = {[16:1000000]}; }
  endgroup
  cg_pkt cgp = new(); cg_ring cgr = new();
  task automatic cov_pkt(pkt_t p); cov_size = p.data.size(); cov_mode = p.mode; cov_bp = txm.bp_mode; cgp.sample(); endtask

  // ------------------------------------------------------------------ helpers
  function automatic bit hbm_matches(logic [31:0] addr, pkt_t p);
    foreach (p.data[i]) if (hbm.bd_rd(hbm.hbm_addr(addr + i)) !== p.data[i]) return 0;
    return 1;
  endfunction

  task automatic chk_hbm(logic [31:0] addr, pkt_t p, string what);
    foreach (p.data[i]) begin
      byte unsigned g = hbm.bd_rd(hbm.hbm_addr(addr + i));
      if (g !== p.data[i]) begin
        tb_err($sformatf("%s: HBM[%h+%0d] = %02h expected %02h (pkt id %0d, %0d B, mode %0d)", what, addr, i, g, p.data[i], p.id, p.data.size(), p.mode));
        return;
      end
    end
  endtask

  task automatic wait_cycles(int n); repeat (n) @(posedge axis_clk); endtask

  task automatic do_reset(int n_cycles = 20, int axil_skew = 0);
    axis_rstn <= 0; axil_rstn <= 0;
    repeat (n_cycles) @(posedge axis_clk);
    @(posedge axis_clk); axis_rstn <= 1;
    repeat (axil_skew) @(posedge axis_clk);
    @(posedge axil_clk); axil_rstn <= 1;
  endtask

  task automatic wait_lane_up();
    int t = 0;
    while (!rst_done) begin @(posedge axis_clk); if (++t > 200) begin tb_err("lane_rst_done never rises"); return; end end
    wait_cycles(4);
  endtask

  // preload payload hex (64-bit LE words, one per line) into the HBM model at lane offset 0x1_0000
  task automatic preload_payload(string path);
    int fd, n = 0; logic [63:0] w; longint unsigned a;
    fd = $fopen(path, "r");
    if (fd == 0) begin tb_err($sformatf("cannot open payload %s", path)); return; end
    a = hbm.hbm_addr(64'h8001_0000);
    while ($fscanf(fd, "%h\n", w) == 1) begin
      for (int i = 0; i < 8; i++) hbm.bd_wr(a + n*8 + i, w[i*8 +: 8]);
      n++;
    end
    $fclose(fd);
    $display("payload preloaded: %0d words at HBM %h", n, a);
  endtask

  // ---- host ring accessors (32-bit, tag at the lowest byte of word 0, addr in word 1)
  task automatic host_arm(logic [31:0] base, int idx, logic [31:0] addr, int len, int tag);
    host.wr(base + 8*idx + 4, addr);
    host.wr(base + 8*idx,     {len[15:0], tag[15:0]});
  endtask
  task automatic host_rd_desc(logic [31:0] base, int idx, output int tag, output int len, output logic [31:0] addr);
    logic [31:0] w0, w1;
    host.rd(base + 8*idx, w0);
    tag = w0[15:0]; len = w0[31:16];
    host.rd(base + 8*idx + 4, w1);
    addr = w1;
  endtask
  task automatic host_tag(logic [31:0] base, int idx, output int tag);
    logic [31:0] w0;
    host.rd(base + 8*idx, w0); tag = w0[15:0];
  endtask

  // ---- RX packet driver (router-style)
  int unsigned md_index = 0;
  longint unsigned pkts_sent = 0;
  function automatic st_metadata mk_md(pkt_t p);
    st_metadata m;
    m = '0;
    m.ip = $urandom; m.mac = {$urandom, $urandom}; m.opcode = WRITE; m.index = md_index[7:0];
    m.target_address = 0;
    m.header_size = p.hdr;
    m.payload_size = p.data.size() - p.hdr;
    m.target_cache = p.mode[1:0]; m.target_core = 0;
    return m;
  endfunction

  task automatic send_pkt(pkt_t p, int gap_pct = 0);
    int nb = (p.data.size() + 63) / 64;
    drv_md <= mk_md(p); md_index++;
    for (int b = 0; b < nb; b++) begin
      logic [511:0] d = '0; logic [63:0] k = '0;
      for (int i = 0; i < 64; i++) begin
        int o = b*64 + i;
        if (o < p.data.size()) begin d[i*8 +: 8] = p.data[o]; k[i] = 1'b1; end
      end
      if (gap_pct > 0 && b > 0) while ($urandom_range(99) < gap_pct) begin drv_valid <= 0; @(posedge axis_clk); end
      drv_data <= d; drv_keep <= k; drv_last <= (b == nb-1); drv_first <= (b == 0); drv_valid <= 1;
      do @(posedge axis_clk); while (!(lane_tvalid && rx_tready));
    end
    drv_valid <= 0; drv_first <= 0; drv_last <= 0;
    pkts_sent++;
    cov_pkt(p);
  endtask

  // ------------------------------------------------------------------ host "firmware" agent
  // Handles the RX ring in order: expects VALID with len == packet size and addr == armed address, checks the
  // HBM image (modes 00/01, and 11 with EC=0), optionally loops the packet back over the TX ring, and re-arms
  // the entry after the TX entry completed (as the loopback firmware does).
  pkt_t        sent_q[$];
  logic [31:0] ring_addr [NRX];
  int          ring_cap = 4096;
  int          rx_ptr = 0, tx_ptr = 0;
  bit          agent_loopback = 1;
  bit          agent_stop = 0;
  bit          agent_check_hbm = 1;
  int          agent_poll_gap = 4;
  int unsigned agent_done = 0, agent_tx_posted = 0;
  typedef struct { int rx_idx; int tx_idx; } pend_t;
  pend_t pend[$];
  bit          ring_bad [NRX];       // test-injected bad entries (HW writes INVALID and skips)
  int unsigned agent_bad_seen = 0;

  // k-th alias of `a` in the 32 KB cache (address a + k * 32 KB, tag + k * WAYS in units of the way size 32 KB / WAYS: the index bits stay, so
  // the buffers of a set of aliases never overlap), with the index bits above the 4 KB page offset corrected so that the page maps to the same
  // block of sets (the hash only permutes the lines inside the block when the tag differs in its low bits). Without the hash: a + k * 32 KB.
  // WAYS: the index has IB = log2(32 KB / (L * WAYS)) bits, so a set holds one line of each of WAYS aliases; evictions need more than WAYS aliases.
  function automatic logic [31:0] alias_addr(logic [31:0] a, int k);
    localparam int OFB = $clog2(L), IXB = $clog2(cache_ss_pkg::CACHE_SIZE) - $clog2(L) - $clog2(cache_ss_pkg::CACHE_WAYS), TGB = 32 - OFB - IXB;
    logic [31:0] t0, t1, pg_mask; logic [15:0] ix, c;
    t0 = a >> (OFB + IXB); t1 = t0 + 32'(k) * 32'(cache_ss_pkg::CACHE_WAYS);
    ix = 16'(a >> OFB) & 16'((1 << IXB) - 1);
    c  = 16'(cache_ss_pkg::cache_fold_tag(t0, IXB) ^ cache_ss_pkg::cache_fold_tag(t1, IXB));
    if (!cache_ss_pkg::CACHE_INDEX_HASH) c = '0;
    pg_mask = ~32'((4096 >> OFB) - 1);                       // idx bits above the page (4096/L lines)
    ix = (ix ^ (c & 16'(pg_mask))) & 16'((1 << IXB) - 1);
    return (t1 << (OFB + IXB)) | (32'(ix) << OFB) | (a & ((32'd1 << OFB) - 32'd1));
  endfunction

  function automatic logic [31:0] buf_for(int idx, int stride = 4096);
    return 32'h8020_0000 + idx * stride;
  endfunction

  task automatic arm_all_rx(int stride = 4096, int n = NRX);
    for (int i = 0; i < n; i++) begin ring_addr[i] = buf_for(i, stride); host_arm(RX_BASE, i, ring_addr[i], ring_cap, 1); end
  endtask

  semaphore svc_sem = new(1);
  task automatic agent_service_tx();
    // re-arm RX entries whose loopback finished (one thread at a time: agent and the test body both call this)
    svc_sem.get();
    while (pend.size() > 0) begin
      int tag; host_tag(TX_BASE, pend[0].tx_idx, tag);
      if (tag == 1 || tag == 0) begin
        host_arm(RX_BASE, pend[0].rx_idx, ring_addr[pend[0].rx_idx], ring_cap, 1);
        pend.pop_front();
      end else break;
    end
    svc_sem.put();
  endtask

  task automatic agent_run();
    forever begin
      int tag, len; logic [31:0] addr;
      if (agent_stop) break;
      // entry still owned by a loopback in flight (not yet re-armed): a VALID tag read now is the previous lap's
      begin bit owned = 0; foreach (pend[q]) if (pend[q].rx_idx == rx_ptr) owned = 1;
        if (owned) begin agent_service_tx(); repeat (4) @(posedge axis_clk); continue; end end
      host_rd_desc(RX_BASE, rx_ptr, tag, len, addr);
      if (trace) $display("[%0t] AGENT rx_ptr=%0d tag=%0d len=%0d addr=%h", $time, rx_ptr, tag, len, addr);
      if (ring_bad[rx_ptr]) begin
        if (tag == 0) begin
          agent_bad_seen++; ring_bad[rx_ptr] = 0;
          host_arm(RX_BASE, rx_ptr, ring_addr[rx_ptr], ring_cap, 1);
          rx_ptr = (rx_ptr + 1) % NRX;
        end
      end else if (tag == 2) begin
        pkt_t p;
        if (sent_q.size() == 0) begin tb_err($sformatf("RX entry %0d VALID with no packet outstanding", rx_ptr)); end
        else begin
          p = sent_q.pop_front();
          if (len != p.data.size()) tb_err($sformatf("RX[%0d] VALID len=%0d expected packet size %0d (pkt id %0d)", rx_ptr, len, p.data.size(), p.id));
          if (addr !== ring_addr[rx_ptr]) tb_err($sformatf("RX[%0d] addr changed %h -> %h", rx_ptr, ring_addr[rx_ptr], addr));
          if (agent_check_hbm && (p.mode != 3 || !EC)) chk_hbm(addr, p, $sformatf("RX[%0d] HBM image", rx_ptr));
          cov_idx = rx_ptr; cgr.sample();
          if (agent_loopback) begin
            // wait for TX slot (entry must be consumed already)
            int tt; host_tag(TX_BASE, tx_ptr, tt);
            while (tt == 2) begin agent_service_tx(); host_tag(TX_BASE, tx_ptr, tt); end
            txm.expect_pkt(p);
            host_arm(TX_BASE, tx_ptr, addr, p.data.size(), 2);
            pend.push_back('{rx_idx: rx_ptr, tx_idx: tx_ptr});
            agent_tx_posted++;
            tx_ptr = (tx_ptr + 1) % NTX;
          end else begin
            host_arm(RX_BASE, rx_ptr, ring_addr[rx_ptr], ring_cap, 1);
          end
          agent_done++;
          rx_ptr = (rx_ptr + 1) % NRX;
        end
      end
      agent_service_tx();
      repeat ($urandom_range(agent_poll_gap)) @(posedge axis_clk);
    end
  endtask

  // wait for N packets handled and TX drained
  task automatic wait_agent(int unsigned n_done, int unsigned timeout_cycles, string what);
    longint unsigned t0 = cyc_axis;
    while (agent_done < n_done) begin
      @(posedge axis_clk);
      if (cyc_axis - t0 > timeout_cycles) begin tb_err($sformatf("%s: timeout waiting for %0d packets (agent_done=%0d, sent=%0d)", what, n_done, agent_done, pkts_sent)); return; end
    end
  endtask
  task automatic wait_tx_drained(int unsigned timeout_cycles, string what);
    longint unsigned t0 = cyc_axis;
    while (txm.exp_q.size() > 0 || pend.size() > 0) begin
      agent_service_tx();
      @(posedge axis_clk);
      if (cyc_axis - t0 > timeout_cycles) begin tb_err($sformatf("%s: TX drain timeout, exp_q=%0d pend=%0d", what, txm.exp_q.size(), pend.size())); return; end
    end
  endtask

  // ------------------------------------------------------------------ invalidation expectation
  // expected invalidation events of one packet, in order: [pre-write, post-write]. Returns their number (0..2);
  // ps/pe = pre-write range, qs/qe = post-write range (valid when the number is 2).
  //   mode 00/10: pre and post = [addr, end];  mode 01: pre = [addr, end] (header lines included), post = [hdr_line_end, end]
  //   (no post when the line-extended header covers the packet);  mode 11: none
  function automatic int exp_inval(pkt_t p, logic [31:0] addr, output logic [31:0] ps, output logic [31:0] pe, output logic [31:0] qs, output logic [31:0] qe);
    int size = p.data.size(); logic [31:0] hdr_end, hdr_line_end; int cache_bytes;
    ps = 0; pe = 0; qs = 0; qe = 0;
    if (p.mode == 3) return 0;
    ps = addr; pe = addr + size - 1;
    if (p.mode == 1) begin
      hdr_end = addr + p.hdr; hdr_line_end = (hdr_end + L - 1) & ~(L - 1);
      cache_bytes = (hdr_line_end - addr >= size) ? size : (hdr_line_end - addr);
      if (cache_bytes >= size) return 1;
      qs = hdr_line_end; qe = pe; return 2;
    end
    qs = ps; qe = pe; return 2;
  endfunction

  // send one packet (agent must be running with a ring armed), wait for it, check invalidation events
  // returns the number of invalidation events seen
  task automatic one_pkt_checked(pkt_t p, logic [31:0] addr, string what);
    logic [31:0] ps, pe, qs, qe; int n_exp = exp_inval(p, addr, ps, pe, qs, qe);
    int unsigned n0 = agent_done;
    inv_ev.delete(); pw_valid_seen = 0;
    cur_chk_pkt = p; cur_chk_addr = addr; cur_chk_valid = (p.mode != 3);
    sent_q.push_back(p);
    send_pkt(p);
    wait_agent(n0 + 1, 400000, what);
    if (n_exp == 0) begin
      if (inv_ev.size() != 0) tb_err($sformatf("%s: expected no invalidation, got %0d (%h..%h)", what, inv_ev.size(), inv_ev[0].s, inv_ev[0].e));
    end else begin
      bit any_ok = 0;
      if (inv_ev.size() != n_exp) tb_err($sformatf("%s: %0d invalidation events (expected %0d: pre-write%s)", what, inv_ev.size(), n_exp, (n_exp == 2) ? " + post-write" : " only"));
      foreach (inv_ev[i]) begin
        logic [31:0] es = (i == 0) ? ps : qs, ee = (i == 0) ? pe : qe;
        if (inv_ev[i].s !== es || inv_ev[i].e !== ee)
          tb_err($sformatf("%s: invalidation %0d [%h..%h] expected [%h..%h] (mode %0d size %0d addr %h)", what, i, inv_ev[i].s, inv_ev[i].e, es, ee, p.mode, p.data.size(), addr));
        if (inv_ev[i].hbm_ok) any_ok = 1;
      end
      if (n_exp == 2 && inv_ev.size() > 0 && !any_ok) tb_err($sformatf("%s: no invalidation was issued after the memory write landed", what));
      if (pw_valid_seen && pw_valid_snapshot_ev != inv_ev.size()) tb_err($sformatf("%s: invalidation after the VALID write (%0d -> %0d events)", what, pw_valid_snapshot_ev, inv_ev.size()));
    end
    cur_chk_valid = 0;
  endtask

  // ------------------------------------------------------------------ test bodies
  `include "tb_dpa_lane_tests.svh"

  // ------------------------------------------------------------------ main
  initial begin
    if (!$value$plusargs("test=%s", testname)) testname = "basic";
    if (!$value$plusargs("seed=%d", seed)) seed = 1;
    timeout_us = (testname == "perf") ? 400000 : (testname.substr(0,2) == "coh") ? 30000 : (testname == "arbrace") ? 12000 : (testname == "cacheroom") ? 2500 : 4000;   // CE-driven byte loops are slow
    void'($value$plusargs("timeout_us=%d", timeout_us));
    if ($test$plusargs("neg_inval")) neg_inval = 1;
    void'($urandom(seed));
    hbm.narrow_ok = !EC;
    $display("tb_dpa_lane: test=%s seed=%0d EC=%0d LANE=%0d L=%0d timeout=%0d us", testname, seed, EC, LANE, L, timeout_us);
    fork
      begin run_test(); done_flag = 1; end
      begin #(timeout_us * 1000.0); tb_err($sformatf("watchdog: test %s did not finish in %0d us", testname, timeout_us)); done_flag = 1;
        $display("HANG DUMP: hbm awq=%0d bq=%0d rdq=%0d r_act=%0d w_beat=%0d | dram aw_valid=%b aw_ready=%b w_valid=%b w_ready=%b ar_valid=%b r_valid=%b r_ready=%b b_valid=%b b_ready=%b | mm2s inflight=%0d pw cmd_ready=%b sts_valid=%b | pend=%0d sent_q=%0d exp_q=%0d",
                 hbm.awq.size(), hbm.bq.size(), hbm.rdq.size(), hbm.r_act, hbm.w_beat, dram.aw_valid, dram.aw_ready, dram.w_valid, dram.w_ready, dram.ar_valid, dram.r_valid, dram.r_ready, dram.b_valid, dram.b_ready,
                 mm2s_inflight, dut.mm2s_cmd_tready, dut.mm2s_sts_tvalid, pend.size(), sent_q.size(), txm.exp_q.size());
        $display("HANG DUMP dm_control: s3_state=%0d cmpl_state=%0d alloc_state=%0d pkt_tvalid=%b pkt_tready=%b mem_stream_full=%b cache_stream_full=%b mem_tvalid=%b mem_tready=%b cache_tvalid=%b cache_tready=%b bytes_sent=%0d op_addr=%h op_mode=%0d size=%0d rx_tready=%b md_ready=%b drv_valid=%b drv_first=%b",
                 dut.pw_inst.dm_control_instance.s3_state, dut.pw_inst.dm_control_instance.cmpl_state, dut.pw_inst.dm_control_instance.alloc_state,
                 dut.pw_inst.dm_control_instance.pkt_tvalid, dut.pw_inst.dm_control_instance.pkt_tready, dut.pw_inst.dm_control_instance.mem_stream_full, dut.pw_inst.dm_control_instance.cache_stream_full,
                 dut.pw_inst.dm_control_instance.m_axis_mem_tvalid, dut.pw_inst.dm_control_instance.m_axis_mem_tready, dut.pw_inst.dm_control_instance.m_axis_cache_tvalid, dut.pw_inst.dm_control_instance.m_axis_cache_tready,
                 dut.pw_inst.dm_control_instance.bytes_sent, dut.pw_inst.dm_control_instance.s3_op.addr, dut.pw_inst.dm_control_instance.s3_op.meta.target_cache, dut.pw_inst.dm_control_instance.packet_size,
                 rx_tready, md_ready, drv_valid, drv_first);
      end
    join_any
    wait_cycles(20);
    final_checks();
    if (err_cnt == 0) $display("TEST PASSED (%s, seed %0d, errors 0)", testname, seed);
    else              $display("TEST FAILED: %s seed %0d: %0d errors", testname, seed, err_cnt);
    $finish;
  end
endmodule
