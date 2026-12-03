`timescale 1ns/1ps
//==============================================================================================
// tb_dpa_dm: dm_control / dma_packet_writer level tests (no cache, no CE)
//  +test=dm6  : T4P.6  dm_control alone, TB-enlarged PKT_FIFO_DEPTH = 1024, ring all VALID, 1-beat packets driven
//               honouring metadata_in_ready: ready falls exactly when s0_fifo holds 256 words, none lost; after the ring is
//               re-armed all packets appear in order with right sizes / indices / DM commands / data (D19, F2)
//  +test=dm19 : T4P.19 dma_packet_writer with cache_arst_n released k cycles after arst_n; a packet is offered during
//               the gap: no lost command or beat, the packet lands (I9)
//==============================================================================================
module dpa_desc_slave #(parameter int ID_W = 3) (input logic clk, input logic rstn, AXI_BUS.Slave s);
  import dpa_tb_pkg::*;
  logic [63:0] mem [512];
  initial for (int i = 0; i < 512; i++) mem[i] = '0;
  longint unsigned n_ar = 0, n_aw = 0;
  typedef struct { logic [ID_W-1:0] id; int a; int due; } rq_t;
  rq_t rq[$]; rq_t bq[$];
  logic [31:0] aw_a[$]; logic [ID_W-1:0] aw_i[$]; logic [63:0] w_d[$]; logic [7:0] w_s[$];
  int cyc = 0; logic ar_rdy, aw_rdy, w_rdy;
  assign s.ar_ready = ar_rdy; assign s.aw_ready = aw_rdy; assign s.w_ready = w_rdy;
  always @(posedge clk) begin
    cyc <= cyc + 1;
    if (!rstn) begin rq.delete(); bq.delete(); aw_a.delete(); aw_i.delete(); w_d.delete(); w_s.delete(); ar_rdy <= 0; aw_rdy <= 0; w_rdy <= 0; s.r_valid <= 0; s.b_valid <= 0; end
    else begin
      ar_rdy <= $urandom_range(99) < 70; aw_rdy <= $urandom_range(99) < 70; w_rdy <= $urandom_range(99) < 70;
      if (s.ar_valid && s.ar_ready) begin
        if (s.ar_len != 0) tb_err("desc AR burst");
        rq.push_back('{id: s.ar_id, a: int'(s.ar_addr[11:3]), due: cyc + 1 + $urandom_range(3)}); n_ar++;
      end
      if (s.aw_valid && s.aw_ready) begin aw_a.push_back(s.aw_addr); aw_i.push_back(s.aw_id); n_aw++; end
      if (s.w_valid && s.w_ready) begin w_d.push_back(s.w_data); w_s.push_back(s.w_strb); end
      while (aw_a.size() > 0 && w_d.size() > 0) begin
        automatic logic [31:0] aa = aw_a.pop_front(); automatic int a = int'(aa[11:3]); automatic logic [63:0] d = w_d.pop_front(); automatic logic [7:0] st = w_s.pop_front();
        for (int i = 0; i < 8; i++) if (st[i]) mem[a][i*8 +: 8] = d[i*8 +: 8];
        bq.push_back('{id: aw_i.pop_front(), a: 0, due: cyc + 1 + $urandom_range(3)});
      end
      if (s.r_valid && s.r_ready) s.r_valid <= 0;
      if ((!s.r_valid || s.r_ready) && rq.size() > 0 && rq[0].due <= cyc) begin
        s.r_valid <= 1; s.r_id <= rq[0].id; s.r_data <= mem[rq[0].a]; s.r_resp <= 0; s.r_last <= 1; s.r_user <= '0; rq.pop_front();
      end
      if (s.b_valid && s.b_ready) s.b_valid <= 0;
      if ((!s.b_valid || s.b_ready) && bq.size() > 0 && bq[0].due <= cyc) begin
        s.b_valid <= 1; s.b_id <= bq[0].id; s.b_resp <= 0; s.b_user <= '0; bq.pop_front();
      end
    end
  end
endmodule

// DataMover stub for dm_control: records (addr, bytes) per command, status after the last byte
module dpa_dm_stub (
  input logic clk, input logic rstn,
  input logic cmd_tvalid, input logic [79:0] cmd_tdata, output logic cmd_tready,
  input logic tvalid, input logic [511:0] tdata, input logic [63:0] tkeep, input logic tlast, output logic tready,
  output logic sts_tvalid, output logic [7:0] sts_tdata
);
  import dpa_tb_pkg::*;
  typedef struct { logic [31:0] addr; int btt; } c_t;
  c_t cq[$];
  typedef struct { logic [31:0] addr; byte unsigned b[$]; } done_t;
  done_t done_q[$];
  byte unsigned cur[$]; int sts_pend = 0; int sts_delay = 0;
  longint unsigned n_cmd = 0, n_beats = 0;
  logic rdy_q, crdy_q;
  assign tready = rdy_q; assign cmd_tready = crdy_q;
  always @(posedge clk) begin
    if (!rstn) begin cq.delete(); cur.delete(); sts_pend = 0; rdy_q <= 0; crdy_q <= 0; sts_tvalid <= 0; end
    else begin
      rdy_q <= $urandom_range(99) < 80; crdy_q <= ($urandom_range(99) < 70) && cq.size() < 4;
      if (cmd_tvalid && cmd_tready) begin cq.push_back('{addr: cmd_tdata[32 +: 32], btt: int'(cmd_tdata[22:0])}); n_cmd++; end
      if (tvalid && tready) begin
        n_beats++;
        for (int i = 0; i < 64; i++) if (tkeep[i]) cur.push_back(tdata[i*8 +: 8]);
        if (tlast) begin
          automatic done_t d;
          if (cq.size() == 0) tb_err("DM stub: stream data without a command");
          else begin
            d.addr = cq[0].addr; d.b = cur;
            if (cur.size() != cq[0].btt) tb_err($sformatf("DM stub: command btt=%0d but stream carries %0d bytes", cq[0].btt, cur.size()));
            done_q.push_back(d); cq.pop_front(); sts_pend++; sts_delay = $urandom_range(5);
          end
          cur.delete();
        end
      end
      if (sts_tvalid) sts_tvalid <= 0;
      if (sts_pend > 0) begin if (sts_delay > 0) sts_delay--; else begin sts_tvalid <= 1; sts_tdata <= 8'h80; sts_pend--; sts_delay = $urandom_range(3); end end
    end
  end
endmodule

module tb_dpa_dm;
  import dpa_tb_pkg::*;
  import metadata_pkg::*;
  logic clk = 0; always #2 clk = ~clk;
  logic rstn = 0, cache_rstn = 0;
  string testname = "dm6"; int seed = 1, timeout_us = 3000;
  longint unsigned cyc = 0; always @(posedge clk) cyc <= cyc + 1;
  task automatic wait_cycles(int n); repeat (n) @(posedge clk); endtask

  // ---- common RX driver signals
  logic          drv_valid = 0, drv_first = 0, drv_last = 0;
  logic [511:0]  drv_data = '0; logic [63:0] drv_keep = '0; st_metadata drv_md = '0;
  logic          md_ready, rx_tready, lane_tvalid, md_valid, dm_md_ready, dm_rx_tready;
  bit is19 = 0;
  logic dm_rstn, pw_rstn, pw_cache_rstn;
  assign dm_rstn = rstn & ~is19; assign pw_rstn = rstn & is19; assign pw_cache_rstn = cache_rstn & is19;
  assign lane_tvalid = drv_valid & (drv_first ? md_ready : 1'b1);
  assign md_valid    = lane_tvalid & rx_tready & drv_first;
  always @(posedge clk) if ((is19 ? pw_rstn : dm_rstn) && md_valid && !md_ready) tb_err("metadata_in_valid while metadata_in_ready = 0");
  longint unsigned md_accepted = 0;
  always @(posedge clk) if (md_valid && md_ready) md_accepted++;

  task automatic send_pkt(pkt_t p, int idx);
    st_metadata m = '0;
    int nb = (p.data.size() + 63) / 64;
    m.opcode = WRITE; m.index = idx[7:0]; m.header_size = p.hdr; m.payload_size = p.data.size() - p.hdr; m.target_cache = p.mode[1:0];
    drv_md <= m;
    for (int b = 0; b < nb; b++) begin
      logic [511:0] d = '0; logic [63:0] k = '0;
      for (int i = 0; i < 64; i++) begin int o = b*64 + i; if (o < p.data.size()) begin d[i*8 +: 8] = p.data[o]; k[i] = 1; end end
      drv_data <= d; drv_keep <= k; drv_last <= (b == nb-1); drv_first <= (b == 0); drv_valid <= 1;
      do @(posedge clk); while (!(lane_tvalid && rx_tready));
    end
    drv_valid <= 0; drv_first <= 0; drv_last <= 0;
  endtask

  // ================================================================ dm_control level (T4P.6)
  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(64), .AXI_ID_WIDTH(3), .AXI_USER_WIDTH(1)) desc6 ();
  logic mem_cmd_v, mem_cmd_r, cache_cmd_v, cache_cmd_r; logic [79:0] mem_cmd_d, cache_cmd_d;
  logic mem_v, mem_r, mem_l, cache_v, cache_r, cache_l; logic [511:0] mem_d, cache_d; logic [63:0] mem_k, cache_k;
  logic mem_sts_v, cache_sts_v, mem_sts_r, cache_sts_r; logic [7:0] mem_sts_d, cache_sts_d;
  st_metadata mo; logic mo_v; logic inv_v, inv_d; logic [31:0] inv_s, inv_e;

  dm_control #(.PKT_FIFO_DEPTH(1024), .DM_STREAM_FIFO_DEPTH(128)) dm (
    .clk(clk), .rstn(dm_rstn),
    .s_axis_tvalid(lane_tvalid), .s_axis_tdata(drv_data), .s_axis_tkeep(drv_keep), .s_axis_tlast(drv_last), .s_axis_tready(dm_rx_tready),
    .metadata_in(drv_md), .metadata_in_valid(md_valid), .metadata_in_ready(dm_md_ready),
    .metadata_out(mo), .metadata_out_valid(mo_v),
    .m_axis_mem_tvalid(mem_v), .m_axis_mem_tdata(mem_d), .m_axis_mem_tkeep(mem_k), .m_axis_mem_tlast(mem_l), .m_axis_mem_tready(mem_r),
    .m_axis_mem_cmd_tvalid(mem_cmd_v), .m_axis_mem_cmd_tdata(mem_cmd_d), .m_axis_mem_cmd_tready(mem_cmd_r),
    .m_axis_cache_tvalid(cache_v), .m_axis_cache_tdata(cache_d), .m_axis_cache_tkeep(cache_k), .m_axis_cache_tlast(cache_l), .m_axis_cache_tready(cache_r),
    .m_axis_cache_cmd_tvalid(cache_cmd_v), .m_axis_cache_cmd_tdata(cache_cmd_d), .m_axis_cache_cmd_tready(cache_cmd_r),
    .s_axis_mem_sts_tvalid(mem_sts_v), .s_axis_mem_sts_tdata(mem_sts_d), .s_axis_mem_sts_tready(mem_sts_r),
    .s_axis_cache_sts_tvalid(cache_sts_v), .s_axis_cache_sts_tdata(cache_sts_d), .s_axis_cache_sts_tready(cache_sts_r),
    .axim_desc(desc6),
    .invalid_valid(inv_v), .invalid_address_start(inv_s), .invalid_address_end(inv_e), .invalid_done(inv_d));
  assign inv_d = inv_v;
  dpa_desc_slave #(.ID_W(3)) dslave6 (.clk(clk), .rstn(dm_rstn), .s(desc6));
  dpa_dm_stub mem_stub (.clk(clk), .rstn(dm_rstn), .cmd_tvalid(mem_cmd_v), .cmd_tdata(mem_cmd_d), .cmd_tready(mem_cmd_r),
    .tvalid(mem_v), .tdata(mem_d), .tkeep(mem_k), .tlast(mem_l), .tready(mem_r), .sts_tvalid(mem_sts_v), .sts_tdata(mem_sts_d));
  dpa_dm_stub cache_stub (.clk(clk), .rstn(dm_rstn), .cmd_tvalid(cache_cmd_v), .cmd_tdata(cache_cmd_d), .cmd_tready(cache_cmd_r),
    .tvalid(cache_v), .tdata(cache_d), .tkeep(cache_k), .tlast(cache_l), .tready(cache_r), .sts_tvalid(cache_sts_v), .sts_tdata(cache_sts_d));

  int ack_idx_q[$]; longint unsigned ack_cnt = 0;
  always @(posedge clk) if (rstn && mo_v) begin ack_cnt++; if (mo.opcode != WRITE_ACK) tb_err($sformatf("ACK opcode %0d", mo.opcode)); ack_idx_q.push_back(mo.index); end

  task automatic t_dm6();
    int NP = 400; pkt_t pk[]; int expected_fill = 256; int lowrun = 0; longint unsigned acc_at_full;
    bit armed [128]; logic [31:0] bufa [128]; int rx_ptr = 0; int done_n = 0; int dm_i = 0;
    pk = new[NP];
    for (int i = 0; i < NP; i++) pk[i] = mk_pkt(43 + (i % 22), 0, i);
    for (int i = 0; i < 128; i++) begin dslave6.mem[(32'h800 >> 3) + i] = {32'h0, 16'd0, 16'h0002}; armed[i] = 0; bufa[i] = 32'h8000_0000 + i * 4096; end   // ring all VALID
    repeat (8) @(posedge clk); rstn <= 1; cache_rstn <= 1;
    fork
      begin for (int i = 0; i < NP; i++) send_pkt(pk[i], i); end
      begin
        // measure: wait until md_ready has been low for 3000 cycles
        while (lowrun < 3000) begin @(posedge clk); if (!md_ready && md_accepted > 0) lowrun++; else lowrun = 0; end
        acc_at_full = md_accepted;
        $display("T4P.6: metadata_in_ready fell after %0d accepted words (spec: 256), ring all VALID, packets stuck: %0d ACKs", acc_at_full, ack_cnt);
        // xpm_fifo_sync FWFT: 256 array words + the 2 output-stage words are accepted before full
        if (acc_at_full < expected_fill || acc_at_full > expected_fill + 2) tb_err($sformatf("T4P.6: ready fell after %0d metadata words, expected 256 (+ up to 2 FWFT stage words)", acc_at_full));
        if (ack_cnt != 0) tb_err("T4P.6: ACKs while the ring is all VALID");
        // re-arm: all entries FREE with their buffer
        for (int i = 0; i < 128; i++) begin dslave6.mem[(32'h800 >> 3) + i] = {bufa[i], 16'd4096, 16'h0001}; armed[i] = 1; end
        // agent: consume VALID entries in order, check, re-arm
        while (done_n < NP) begin
          logic [63:0] e = dslave6.mem[(32'h800 >> 3) + rx_ptr];
          @(posedge clk);
          if (armed[rx_ptr] && e[15:0] == 16'h0002) begin
            int sz = pk[done_n].data.size();
            if (e[31:16] != sz) tb_err($sformatf("T4P.6: entry %0d VALID len=%0d expected %0d (pkt %0d)", rx_ptr, e[31:16], sz, done_n));
            if (e[63:32] !== bufa[rx_ptr]) tb_err($sformatf("T4P.6: entry %0d addr %h", rx_ptr, e[63:32]));
            done_n++; armed[rx_ptr] = 0; rx_ptr = (rx_ptr + 1) % 128;
            dslave6.mem[(32'h800 >> 3) + ((rx_ptr + 127) % 128)] = {bufa[(rx_ptr + 127) % 128], 16'd4096, 16'h0001}; armed[(rx_ptr + 127) % 128] = 1;
          end
        end
      end
    join
    wait_cycles(500);
    // order / content: ACK indices, DM commands and data
    if (ack_idx_q.size() != NP) tb_err($sformatf("T4P.6: %0d ACKs, expected %0d", ack_idx_q.size(), NP));
    foreach (ack_idx_q[i]) if (ack_idx_q[i] != (i % 256)) begin tb_err($sformatf("T4P.6: ACK #%0d has index %0d expected %0d", i, ack_idx_q[i], i % 256)); break; end
    if (mem_stub.done_q.size() != NP) tb_err($sformatf("T4P.6: %0d mem DM transfers, expected %0d", mem_stub.done_q.size(), NP));
    for (int i = 0; i < mem_stub.done_q.size() && i < NP; i++) begin
      if (mem_stub.done_q[i].addr !== bufa[i % 128]) begin tb_err($sformatf("T4P.6: DM cmd #%0d addr %h expected %h", i, mem_stub.done_q[i].addr, bufa[i % 128])); break; end
      if (mem_stub.done_q[i].b.size() != pk[i].data.size()) begin tb_err($sformatf("T4P.6: DM cmd #%0d bytes %0d expected %0d", i, mem_stub.done_q[i].b.size(), pk[i].data.size())); break; end
      foreach (pk[i].data[j]) if (mem_stub.done_q[i].b[j] !== pk[i].data[j]) begin tb_err($sformatf("T4P.6: DM data #%0d byte %0d", i, j)); break; end
    end
    if (cache_stub.n_cmd != 0) tb_err("T4P.6: cache DM used in mode 00");
  endtask

  // ================================================================ dma_packet_writer level (T4P.19)
  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(512), .AXI_ID_WIDTH(4), .AXI_USER_WIDTH(1)) bus_mem ();
  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(512), .AXI_ID_WIDTH(3), .AXI_USER_WIDTH(1)) bus_cache ();
  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH(64),  .AXI_ID_WIDTH(3), .AXI_USER_WIDTH(1)) desc19 ();
  logic pw_inv_v, pw_inv_d; logic [31:0] pw_inv_s, pw_inv_e; logic [31:0] ackc, oomc;
  logic ptv, ptr_, ptl; logic [511:0] ptd; logic [63:0] ptk; logic mc_r, ms_v, ms_r; logic [7:0] ms_d;
  logic pw_md_ready, pw_rx_tready, pw_lane_tvalid, pw_md_valid;
  dma_packet_writer pw (
    .aclk(clk), .arst_n(pw_rstn), .cache_arst_n(pw_cache_rstn),
    .axim_dm_to_mem(bus_mem), .axim_dm_to_cache(bus_cache), .axim_pw_to_desc(desc19),
    .axis_in_tvalid(lane_tvalid), .axis_in_tdata(drv_data), .axis_in_tkeep(drv_keep), .axis_in_tlast(drv_last), .axis_in_tready(pw_rx_tready),
    .metadata_in(drv_md), .metadata_in_valid(md_valid), .metadata_in_ready(pw_md_ready),
    .s_axis_mm2s_cmd_tvalid(1'b0), .s_axis_mm2s_cmd_tdata(80'b0), .s_axis_mm2s_cmd_tready(mc_r),
    .m_axis_mm2s_sts_tvalid(ms_v), .m_axis_mm2s_sts_tdata(ms_d), .m_axis_mm2s_sts_tready(1'b1),
    .m_axis_mm2s_tvalid(ptv), .m_axis_mm2s_tdata(ptd), .m_axis_mm2s_tkeep(ptk), .m_axis_mm2s_tlast(ptl), .m_axis_mm2s_tready(1'b1),
    .dbg_ack_cnt(ackc), .dbg_oom_cnt(oomc),
    .invalid_valid(pw_inv_v), .invalid_address_start(pw_inv_s), .invalid_address_end(pw_inv_e), .invalid_done(pw_inv_d));
  assign pw_inv_d = pw_inv_v;
  dpa_hbm_model #(.LANE_ID(0), .ID_W(4), .NAME("mem")) hmem (.clk(clk), .rstn(pw_cache_rstn), .s(bus_mem));
  dpa_hbm_model #(.LANE_ID(0), .ID_W(3), .NAME("cache")) hcache (.clk(clk), .rstn(pw_cache_rstn), .s(bus_cache));
  dpa_desc_slave #(.ID_W(3)) dslave19 (.clk(clk), .rstn(pw_rstn), .s(desc19));

  task automatic t_dm19();
    for (int r = 0; r < 4; r++) begin
      int gap = (r == 3) ? 0 : 1 + r * 3;   // cache_arst_n released gap cycles after arst_n (3 = the lane's value)
      pkt_t p = mk_pkt(300 + 77*r, 1, r);
      logic [31:0] buf_a = 32'h8000_0000 + r * 4096;
      int tries = 0;
      rstn <= 0; cache_rstn <= 0; drv_valid <= 0;
      repeat (10) @(posedge clk);
      for (int i = 0; i < 128; i++) dslave19.mem[(32'h800 >> 3) + i] = {buf_a, 16'd4096, 16'h0001};
      // arst_n released first; the first packet is offered at once (router gating: only when md_ready)
      @(posedge clk); rstn <= 1;
      fork send_pkt(p, r); join_none
      repeat (gap) @(posedge clk);
      cache_rstn <= 1;
      // lands: desc entry 0 VALID with len = size
      while (dslave19.mem[(32'h800 >> 3)][15:0] != 16'h0002 && tries < 20000) begin @(posedge clk); tries++; end
      if (tries >= 20000) tb_err($sformatf("T4P.19 gap %0d: packet never landed", gap));
      else begin
        if (dslave19.mem[(32'h800 >> 3)][31:16] != p.data.size()) tb_err($sformatf("T4P.19 gap %0d: len %0d expected %0d", gap, dslave19.mem[(32'h800 >> 3)][31:16], p.data.size()));
        wait_cycles(50);
        foreach (p.data[i]) if (hmem.bd_rd(buf_a + i) !== p.data[i]) begin tb_err($sformatf("T4P.19 gap %0d: mem image byte %0d", gap, i)); break; end
        for (int i = 0; i < 64 && i < p.data.size(); i++) if (hcache.bd_rd(buf_a + i) !== p.data[i]) begin tb_err($sformatf("T4P.19 gap %0d: cache-side image byte %0d", gap, i)); break; end
        $display("T4P.19: gap %0d cycles: packet %0d B landed after %0d cycles, ack=%0d", gap, p.data.size(), tries, ackc);
      end
      wait_cycles(200);
    end
  endtask

  // the dm19 bench has its own ready signals: merge for the shared driver
  assign md_ready  = is19 ? pw_md_ready  : dm_md_ready;
  assign rx_tready = is19 ? pw_rx_tready : dm_rx_tready;

  initial begin
    if (!$value$plusargs("test=%s", testname)) testname = "dm6";
    if (!$value$plusargs("seed=%d", seed)) seed = 1;
    if (!$value$plusargs("timeout_us=%d", timeout_us)) timeout_us = 3000;
    void'($urandom(seed));
    is19 = (testname == "dm19");
    $display("tb_dpa_dm: test=%s seed=%0d", testname, seed);
    hmem.chk_en = 0; hcache.chk_en = 0;
    fork
      begin if (testname == "dm6") t_dm6(); else t_dm19(); end
      begin #(timeout_us * 1000.0); tb_err("watchdog"); end
    join_any
    wait_cycles(20);
    if (err_cnt == 0) $display("TEST PASSED (%s, seed %0d, errors 0)", testname, seed); else $display("TEST FAILED: %s seed %0d: %0d errors", testname, seed, err_cnt);
    $finish;
  end
endmodule
