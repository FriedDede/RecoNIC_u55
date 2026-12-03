`timescale 1ns/1ps
//==============================================================================================
// tb_dpa_wrapper: T7, wrapper-level testbench (dpa_wrapper with NL lanes, real CE_VEX per lane, cache, kvs_dma)
//  +test=t7      (default) mailbox + loopback payload on every lane, RX stream into the router, TX through the arbiter
//  +test=t7_wrap long run (ring wrap, +npkts=N, default 600)
// Checks (spec F1, F2, F5, I7, I9, T7 of uarch_lane.md s11):
//  - router tready low until every lane left reset (continuous assertion) and rising afterwards
//  - host AXI-L windows: lane i at i*0x1000 (own desc_mem, distinct read-back), DECERR for offsets past the last lane
//  - packet k goes to lane k % NL (RR, whole packets): checked through the lane HBM block (LANE_ID<<31 | buffer) image
//  - every packet comes back on the TX port as a whole packet (no interleave, byte exact, tuser_size = size,
//    per-lane order kept), with random + long TX back-pressure, single-beat packets back to back
//==============================================================================================
module tb_dpa_wrapper;
  import dpa_tb_pkg::*;
  parameter int NL = 2;
  parameter real AXIL_HALF = 3.1;

  logic axis_clk = 0, axil_clk = 0, axis_rstn = 0, axil_rstn = 0;
  always #2 axis_clk = ~axis_clk;
  always #(AXIL_HALF) axil_clk = ~axil_clk;

  AXI_BUS #(.AXI_ADDR_WIDTH(64), .AXI_DATA_WIDTH(512), .AXI_ID_WIDTH(dpa_pkg::DramIdWidth), .AXI_USER_WIDTH(1)) dram [NL-1:0] ();

  logic awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready;
  logic [31:0] awaddr, wdata, araddr, rdata; logic [1:0] bresp, rresp;
  dpa_axil_bfm host (.clk(axil_clk), .rstn(axil_rstn), .awvalid, .awaddr, .awready, .wvalid, .wdata, .wready,
                     .bvalid, .bresp, .bready, .arvalid, .araddr, .arready, .rvalid, .rdata, .rresp, .rready);

  logic rx_tvalid = 0, rx_tlast = 0, rx_tready; logic [511:0] rx_tdata = '0; logic [63:0] rx_tkeep = '0; logic [15:0] rx_tuser = '0;
  logic tx_tvalid, tx_tlast, tx_tready; logic [511:0] tx_tdata; logic [63:0] tx_tkeep; logic [15:0] tx_tuser;
  dpa_tx_mon #(.NAME("tx"), .ORDERED(0)) txm (.clk(axis_clk), .rstn(axis_rstn), .tvalid(tx_tvalid), .tdata(tx_tdata),
    .tkeep(tx_tkeep), .tlast(tx_tlast), .tuser_size(tx_tuser), .tready(tx_tready));

  dpa_wrapper #(.N_LANES(NL)) dut (
    .s_axil_awvalid(awvalid), .s_axil_awaddr(awaddr), .s_axil_awready(awready),
    .s_axil_wvalid(wvalid), .s_axil_wdata(wdata), .s_axil_wready(wready),
    .s_axil_bvalid(bvalid), .s_axil_bresp(bresp), .s_axil_bready(bready),
    .s_axil_arvalid(arvalid), .s_axil_araddr(araddr), .s_axil_arready(arready),
    .s_axil_rvalid(rvalid), .s_axil_rdata(rdata), .s_axil_rresp(rresp), .s_axil_rready(rready),
    .m_axi_dram(dram),
    .s_axis_rx_tvalid(rx_tvalid), .s_axis_rx_tdata(rx_tdata), .s_axis_rx_tkeep(rx_tkeep), .s_axis_rx_tlast(rx_tlast),
    .s_axis_rx_tuser_size(rx_tuser), .s_axis_rx_tready(rx_tready),
    .m_axis_tx_tvalid(tx_tvalid), .m_axis_tx_tdata(tx_tdata), .m_axis_tx_tkeep(tx_tkeep), .m_axis_tx_tlast(tx_tlast),
    .m_axis_tx_tuser_size(tx_tuser), .m_axis_tx_tready(tx_tready),
    .axil_aclk(axil_clk), .axil_rstn(axil_rstn), .axis_aclk(axis_clk), .axis_rstn(axis_rstn));

  // one HBM model per lane
  for (genvar i = 0; i < NL; i++) begin : gen_hbm
    dpa_hbm_model #(.LANE_ID(i), .NAME($sformatf("hbm%0d", i))) m (.clk(axis_clk), .rstn(axis_rstn), .s(dram[i]));
  end

  longint unsigned cyc = 0;
  always @(posedge axis_clk) cyc <= cyc + 1;
  task automatic wait_cycles(int n); repeat (n) @(posedge axis_clk); endtask

  // I9 / F2: router tready low until every lane left reset
  bit all_up; int up_cnt = 0;
  always_comb begin all_up = 1; for (int i = 0; i < NL; i++) all_up &= dut.lane_rst_done[i]; end
  always @(posedge axis_clk) if (axis_rstn || 1) begin
    if (!all_up && rx_tready === 1'b1 && axis_rstn) tb_err("router s_axis_rx_tready high while a lane is still in reset (I9)");
    if (all_up) up_cnt++; else up_cnt = 0;
  end

  // ---- RX packet driver: tuser_size on the first beat only (other beats carry garbage on purpose)
  longint unsigned pkts_sent = 0;
  task automatic send_pkt(pkt_t p, int gap_pct = 0);
    int nb = (p.data.size() + 63) / 64;
    for (int b = 0; b < nb; b++) begin
      logic [511:0] d = '0; logic [63:0] k = '0;
      for (int i = 0; i < 64; i++) begin int o = b*64 + i; if (o < p.data.size()) begin d[i*8 +: 8] = p.data[o]; k[i] = 1'b1; end end
      if (gap_pct > 0 && b > 0) while ($urandom_range(99) < gap_pct) begin rx_tvalid <= 0; @(posedge axis_clk); end
      rx_tdata <= d; rx_tkeep <= k; rx_tlast <= (b == nb-1); rx_tuser <= (b == 0) ? p.data.size() : 16'($urandom); rx_tvalid <= 1;
      do @(posedge axis_clk); while (!(rx_tvalid && rx_tready));
    end
    rx_tvalid <= 0; rx_tlast <= 0;
    pkts_sent++;
  endtask

  task automatic do_reset(int n = 24, int skew = 0);
    axis_rstn <= 0; axil_rstn <= 0;
    repeat (n) @(posedge axis_clk);
    @(posedge axis_clk); axis_rstn <= 1;
    repeat (skew) @(posedge axis_clk);
    @(posedge axil_clk); axil_rstn <= 1;
  endtask

  string payload_path;
  string testname = "t7"; int seed = 1, timeout_us = 8000, npk = 200;
  pkt_t sent_list[$];

  task automatic load_lane_payload(int lane);
    int fd, n = 0; logic [63:0] w; longint unsigned a;
    fd = $fopen(payload_path, "r");
    if (fd == 0) begin tb_err($sformatf("cannot open payload %s", payload_path)); return; end
    a = (64'(lane) << 31) | 64'h1_0000;
    while ($fscanf(fd, "%h\n", w) == 1) begin
      for (int i = 0; i < 8; i++) begin
        if (lane == 0) gen_hbm[0].m.bd_wr(a + n*8 + i, w[i*8 +: 8]);
        else           gen_hbm[1].m.bd_wr(a + n*8 + i, w[i*8 +: 8]);
      end
      n++;
    end
    $fclose(fd);
  endtask

  task automatic t7();
    logic [31:0] d; logic [1:0] r; int tg, len;
    // ---- reset sequencing: lane reset released with a skew, router tready must stay low until all lanes are up
    repeat (12) @(posedge axis_clk);
    if (rx_tready !== 1'b0) tb_err("router tready high in reset");
    @(posedge axis_clk); axis_rstn <= 1; @(posedge axil_clk); axil_rstn <= 1;
    begin int t = 0; while (!all_up && t < 100) begin @(posedge axis_clk); t++; end
      $display("T7: all %0d lanes out of reset %0d cycles after release; router tready=%b", NL, t, rx_tready);
      if (!all_up) tb_err("lanes never left reset");
      wait_cycles(200);
      if (rx_tready !== 1'b1) tb_err("router tready did not rise after all lanes are up"); end
    // ---- host windows: each lane has its own 4 KB desc_mem; DECERR past the last lane
    for (int l = 0; l < NL; l++) host.wr(l*4096 + 32'h100, 32'hA5A50000 + l);
    for (int l = 0; l < NL; l++) begin
      host.rd(l*4096 + 32'h100, d);
      if (d !== 32'hA5A50000 + l) tb_err($sformatf("lane %0d window: read %h expected %h", l, d, 32'hA5A50000 + l));
    end
    for (int l = 0; l < NL; l++) host.wr(l*4096 + 32'h100, 32'h0);
    host.write(NL*4096, 32'h1, r);  if (r !== 2'b11) tb_err($sformatf("write past the last lane: resp=%0d, expected DECERR", r));
    host.read(NL*4096 + 32'h20, d, r); if (r !== 2'b11) tb_err($sformatf("read past the last lane: resp=%0d, expected DECERR", r));
    host.read(NL*4096 + 32'hFFC, d, r); if (r !== 2'b11) tb_err($sformatf("read past the last lane (end): resp=%0d", r));
    // ---- payloads + mailboxes
    for (int l = 0; l < NL; l++) load_lane_payload(l);
    for (int l = 0; l < NL; l++) begin host.wr(l*4096 + 32'h000, 32'h8001_0000); host.wr(l*4096 + 32'h004, 32'hB007_0001); end
    for (int l = 0; l < NL; l++) begin
      int t = 0;
      do begin wait_cycles(2000); host.rd(l*4096 + 32'h800 + 127*8, d); t++; end while (d[15:0] != 1 && t < 200);
      if (d[15:0] != 1) tb_err($sformatf("lane %0d: payload did not arm its RX ring", l));
      for (int i = 0; i < 128; i += 9) begin
        logic [31:0] a0, a1; host.rd(l*4096 + 32'h800 + 8*i, a0); host.rd(l*4096 + 32'h800 + 8*i + 4, a1);
        if (a0[15:0] != 1 || a0[31:16] != 2048 || a1 !== 32'h8010_0000 + i*2048) tb_err($sformatf("lane %0d RX[%0d]: %h %h", l, i, a0, a1));
      end
    end
    // ---- traffic
    txm.bp_mode = 3; txm.bp_pct = 70;
    for (int k = 0; k < npk; k++) begin
      int sz = (k < 24) ? (43 + (k * 5) % 22) : (k % 17 == 0 ? 64 : (k % 17 == 1 ? 65 : $urandom_range(43, 1500)));   // first 24: single-beat packets back to back
      pkt_t p = mk_pkt(sz, 1, k, k % NL);
      sent_list.push_back(p);
      txm.expect_pkt(p);
      send_pkt(p, (k < 24) ? 0 : $urandom_range(25));
      if (k == npk/2) begin txm.bp_mode = 2; wait_cycles(1500); txm.bp_mode = 3; end   // TX stall mid-run
    end
    begin longint unsigned t0 = cyc; while (txm.exp_q.size() > 0 && cyc - t0 < 20000000) @(posedge axis_clk);
      if (txm.exp_q.size() > 0) tb_err($sformatf("%0d packets never came back on TX", txm.exp_q.size())); end
    wait_cycles(2000);
    // ---- lane assignment: packet k must be in lane k%NL's HBM block (RR, F2), only checkable before the ring wraps
    if (npk / NL <= 128) begin
      for (int k = 0; k < npk; k++) begin
        int l = k % NL; int idx = k / NL; longint unsigned base = (64'(l) << 31) | (64'h0010_0000 + 64'(idx) * 2048);
        pkt_t p = sent_list[k];
        for (int i = 0; i < p.data.size(); i++) begin
          byte unsigned g = (l == 0) ? gen_hbm[0].m.bd_rd(base + i) : gen_hbm[1].m.bd_rd(base + i);
          if (g !== p.data[i]) begin tb_err($sformatf("pkt %0d (%0d B) not in lane %0d block at HBM %h+%0d: %02h vs %02h", k, p.data.size(), l, base, i, g, p.data[i])); break; end
        end
      end
    end
    if (txm.n_pkts != npk) tb_err($sformatf("%0d packets on TX, expected %0d", txm.n_pkts, npk));
    $display("T7: %0d packets, TX pkts %0d, max TX stall %0d cycles", npk, txm.n_pkts, txm.stall_cycles_max);
  endtask

  initial begin
    if (!$value$plusargs("test=%s", testname)) testname = "t7";
    if (!$value$plusargs("seed=%d", seed)) seed = 1;
    if (!$value$plusargs("timeout_us=%d", timeout_us)) timeout_us = 8000;
    if (!$value$plusargs("payload=%s", payload_path)) payload_path = "dpa_loopback.hex";
    if (testname == "t7_wrap") npk = 600;
    void'($value$plusargs("npkts=%d", npk));
    void'($urandom(seed));
    $display("tb_dpa_wrapper: test=%s seed=%0d NL=%0d npkts=%0d", testname, seed, NL, npk);
    fork
      t7();
      begin #(timeout_us * 1000.0); tb_err($sformatf("watchdog: %0d us", timeout_us)); end
    join_any
    wait_cycles(20);
    if (txm.exp_q.size() != 0) tb_err($sformatf("%0d expected packets missing at the end", txm.exp_q.size()));
    if (err_cnt == 0) $display("TEST PASSED (%s, seed %0d, errors 0)", testname, seed);
    else $display("TEST FAILED: %s seed %0d: %0d errors", testname, seed, err_cnt);
    $finish;
  end
endmodule
