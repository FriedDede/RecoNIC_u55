`timescale 1ns/1ps
// Shared testbench library for tb_dpa_lane / tb_dpa_wrapper (new file, written by testbench-dev).
//  dpa_tb_pkg   : error counter, packet type, helpers
//  dpa_hbm_model: AXI4 slave (512b, 64b addr, 5b ID) with random latency, out-of-order across IDs,
//                 backdoor access, protocol + ID + address-window checks
//  dpa_axil_bfm : AXI-Lite master BFM (flat ports), blocking tasks, semaphore-protected
//  dpa_tx_mon   : AXI-Stream sink with random / long back-pressure, per-beat protocol checks and
//                 per-packet scoreboard against an expected queue

package dpa_tb_pkg;
  int unsigned err_cnt = 0;
  int unsigned verbose = 0;
  function automatic void tb_err(string s);
    err_cnt++;
    $display("[TBERR %0t] %s", $time, s);
  endfunction

  typedef byte unsigned bytes_t[];
  typedef struct {
    bytes_t data;
    int     mode;    // target_cache 0,1,3
    int     hdr;     // header_size
    int     grp;     // expected-lane group (wrapper)
    int     id;
  } pkt_t;

  function automatic pkt_t mk_pkt(int size, int mode, int id, int grp = 0, int hdr = 42);
    pkt_t p;
    p.data = new[size];
    p.mode = mode; p.id = id; p.grp = grp;
    p.hdr  = (size < hdr) ? size : hdr;
    for (int i = 0; i < size; i++) p.data[i] = $urandom;
    if (size >= 4) begin p.data[0] = id[7:0]; p.data[1] = id[15:8]; p.data[2] = grp[7:0]; p.data[3] = size[7:0]; end
    return p;
  endfunction

  function automatic bit bytes_eq(bytes_t a, bytes_t b);
    if (a.size() != b.size()) return 0;
    foreach (a[i]) if (a[i] !== b[i]) return 0;
    return 1;
  endfunction
endpackage

// ----------------------------------------------------------------------------------------------
module dpa_hbm_model #(
  parameter int unsigned LANE_ID = 0,
  parameter int unsigned ID_W    = 5,
  parameter string NAME          = "hbm"
) (
  input logic clk,
  input logic rstn,
  AXI_BUS.Slave s
);
  import dpa_tb_pkg::*;

  // ---- knobs (set from the TB) ----
  int rd_lat_max   = 12;   // random extra read latency 0..max cycles
  int rd_lat_min   = 2;    // fixed part of the read latency (cycles; perf test knob, default unchanged)
  int wr_lat_max   = 12;
  int arw_rdy_pct  = 60;   // AR/AW/W ready probability per cycle
  int r_pct        = 80;   // chance to present the next R beat
  bit ooo          = 1;    // pick a random eligible response among different IDs
  int miss_extra   = 0;    // extra latency for the first read after idle (unused)
  bit chk_en       = 1;
  bit narrow_ok    = 0;   // bypass mode (ENABLE_CACHE = 0): the CE's narrow (size < 6) accesses reach the memory
  longint unsigned n_pay_acc = 0, pay_lo = 64'h10000, pay_hi = 64'h1FFFF;   // accesses to the payload window (LANE_ID block offset 0x1_0000..)
  longint unsigned log_lo = 1, log_hi = 0;   // +hbmlog=<lo>,<hi> (hex byte addresses in the HBM block): print writes
  initial begin string a; if ($value$plusargs("hbmlog=%s", a)) void'($sscanf(a, "%h,%h", log_lo, log_hi)); end

  // ---- storage ----
  logic [511:0] lines [longint unsigned];

  function automatic logic [511:0] fill(longint unsigned lk);
    logic [511:0] v;
    for (int i = 0; i < 16; i++) v[i*32 +: 32] = 32'(lk * 64'd2654435761 + i * 32'h9E3779B1) ^ 32'hA5A5_0000;
    return v;
  endfunction
  function automatic logic [511:0] get_line(longint unsigned lk);
    return lines.exists(lk) ? lines[lk] : fill(lk);
  endfunction
  function automatic byte unsigned bd_rd(longint unsigned a);
    logic [511:0] l = get_line(a >> 6);
    return l[(a & 63)*8 +: 8];
  endfunction
  task automatic bd_wr(longint unsigned a, byte unsigned v);
    logic [511:0] l = get_line(a >> 6);
    l[(a & 63)*8 +: 8] = v;
    lines[a >> 6] = l;
  endtask
  // HBM address of CE-view address a (lane block)
  function automatic longint unsigned hbm_addr(longint unsigned ce_addr);
    return (64'(LANE_ID) << 31) | (ce_addr & 64'h7FFF_FFFF);
  endfunction

  // ---- counters / logs ----
  longint unsigned n_ar = 0, n_aw = 0, n_w = 0, n_r = 0, n_b = 0, n_ar_hit = 0;
  longint unsigned hit_lo = 64'hFFFF_FFFF_FFFF_FFFF, hit_hi = 0; // access window counter (T5)
  int unsigned id_seen [int];
  int unsigned max_aw_len = 0, max_ar_len = 0;
  longint unsigned last_aw_addr, last_ar_addr;
  int unsigned wr_ids_hi = 0;

  // ---- read side ----
  typedef struct { logic [ID_W-1:0] id; longint unsigned addr; int len; int sz; longint unsigned ready_at; } rd_t;
  rd_t rdq[$];
  longint unsigned cyc = 0;
  always @(posedge clk) cyc <= cyc + 1;

  bit r_act; rd_t r_cur; int r_beat;
  logic ar_rdy_q;

  assign s.ar_ready = ar_rdy_q;

  always @(posedge clk) begin
    if (!rstn) begin
      rdq.delete(); r_act = 0; ar_rdy_q <= 0; s.r_valid <= 0; s.r_last <= 0;
    end else begin
      // AR accept
      ar_rdy_q <= (($urandom_range(99) < arw_rdy_pct) && rdq.size() < 24);
      if (s.ar_valid && s.ar_ready) begin
        automatic rd_t e;
        e.id = s.ar_id; e.addr = s.ar_addr; e.len = s.ar_len; e.sz = s.ar_size;
        e.ready_at = cyc + rd_lat_min + $urandom_range(rd_lat_max);
        rdq.push_back(e);
        n_ar++;
        last_ar_addr = s.ar_addr;
        if (((s.ar_addr & 64'h7FFF_FFFF) >= pay_lo) && ((s.ar_addr & 64'h7FFF_FFFF) <= pay_hi)) n_pay_acc++;
        if (s.ar_addr >= log_lo && s.ar_addr <= log_hi) $display("[%0t] %s AR id=%b addr=%h len=%0d", $time, NAME, s.ar_id, s.ar_addr, s.ar_len);
        if (hit_lo > s.ar_addr) hit_lo = s.ar_addr; if (hit_hi < s.ar_addr) hit_hi = s.ar_addr;
        id_seen[int'(s.ar_id)] = 1;
        if (s.ar_len > max_ar_len) max_ar_len = s.ar_len;
        chk_ar();
      end
      // R drive
      if (s.r_valid && s.r_ready) begin
        s.r_valid <= 0; s.r_last <= 0; n_r++;
        r_beat++;
        if (r_beat > r_cur.len) r_act = 0;
      end
      if (!r_act && rdq.size() > 0) begin
        automatic int cand[$];
        for (int i = 0; i < rdq.size(); i++) begin
          automatic bit older = 0;
          for (int j = 0; j < i; j++) if (rdq[j].id == rdq[i].id) older = 1;
          if (!older && rdq[i].ready_at <= cyc) cand.push_back(i);
        end
        if (cand.size() > 0) begin
          automatic int k = ooo ? cand[$urandom_range(cand.size()-1)] : cand[0];
          if (!ooo && k != 0) k = -1;
          if (k >= 0) begin r_cur = rdq[k]; rdq.delete(k); r_act = 1; r_beat = 0; end
        end
      end
      if (r_act && (!s.r_valid || s.r_ready) && ($urandom_range(99) < r_pct)) begin
        automatic longint unsigned a = (r_beat == 0) ? r_cur.addr : (((r_cur.addr >> r_cur.sz) + r_beat) << r_cur.sz);
        s.r_valid <= 1; s.r_id <= r_cur.id; s.r_data <= get_line(a >> 6); s.r_resp <= 2'b00;
        s.r_last <= (r_beat == r_cur.len); s.r_user <= '0;
        // beat accounted when handshaken; keep r_beat pointing at the beat in flight
      end
    end
  end
  // r_beat bookkeeping above advances on handshake; the data driven next uses the new r_beat.
  // (the block drives beat r_beat only when r_valid is low or being consumed this cycle)

  // ---- write side ----
  typedef struct { logic [ID_W-1:0] id; longint unsigned addr; int len; int sz; } aw_t;
  typedef struct { logic [ID_W-1:0] id; longint unsigned ready_at; } b_t;
  aw_t awq[$]; b_t bq[$];
  int w_beat = 0;
  logic aw_rdy_q, w_rdy_q;
  bit b_act; b_t b_cur;
  assign s.aw_ready = aw_rdy_q;
  int awq_cnt_q = 0;
  assign s.w_ready  = w_rdy_q && (awq_cnt_q > 0);

  always @(posedge clk) begin
    if (!rstn) begin
      awq.delete(); bq.delete(); w_beat = 0; awq_cnt_q <= 0; aw_rdy_q <= 0; w_rdy_q <= 0; s.b_valid <= 0; b_act = 0;
    end else begin
      aw_rdy_q <= (($urandom_range(99) < arw_rdy_pct) && awq.size() < 16);
      w_rdy_q  <= ($urandom_range(99) < arw_rdy_pct);
      if (s.aw_valid && s.aw_ready) begin
        automatic aw_t e; e.id = s.aw_id; e.addr = s.aw_addr; e.len = s.aw_len; e.sz = s.aw_size;
        awq.push_back(e); n_aw++;
        last_aw_addr = s.aw_addr;
        if (((s.aw_addr & 64'h7FFF_FFFF) >= pay_lo) && ((s.aw_addr & 64'h7FFF_FFFF) <= pay_hi)) n_pay_acc++;
        if (hit_lo > s.aw_addr) hit_lo = s.aw_addr; if (hit_hi < s.aw_addr) hit_hi = s.aw_addr;
        id_seen[int'(s.aw_id)] = 1;
        if (s.aw_len > max_aw_len) max_aw_len = s.aw_len;
        chk_aw();
      end
      if (s.w_valid && s.w_ready) begin
        if (awq.size() == 0) tb_err($sformatf("%s: W beat accepted without AW (model bug)", NAME));
        else begin
          automatic aw_t a = awq[0];
          automatic longint unsigned ba = (w_beat == 0) ? a.addr : (((a.addr >> a.sz) + w_beat) << a.sz);
          automatic logic [511:0] l = get_line(ba >> 6);
          automatic b_t b;
          for (int i = 0; i < 64; i++) if (s.w_strb[i]) l[i*8 +: 8] = s.w_data[i*8 +: 8];
          lines[ba >> 6] = l;
          n_w++;
          if (ba >= log_lo && ba <= log_hi) $display("[%0t] %s W id=%b addr=%h beat=%0d strb=%h b0=%02h", $time, NAME, a.id, ba, w_beat, s.w_strb, s.w_data[7:0]);
          if (w_beat == a.len) begin
            if (!s.w_last) tb_err($sformatf("%s: WLAST missing at beat %0d id=%h addr=%h", NAME, w_beat, a.id, a.addr));
            b.id = a.id; b.ready_at = cyc + 1 + $urandom_range(wr_lat_max);
            bq.push_back(b); awq.pop_front(); w_beat = 0;
          end else begin
            if (s.w_last) tb_err($sformatf("%s: early WLAST at beat %0d/%0d id=%h addr=%h", NAME, w_beat, a.len, a.id, a.addr));
            w_beat++;
          end
        end
      end
      // B
      if (s.b_valid && s.b_ready) begin s.b_valid <= 0; n_b++; end
      if ((!s.b_valid || s.b_ready) && bq.size() > 0) begin
        automatic int cand[$];
        for (int i = 0; i < bq.size(); i++) begin
          automatic bit older = 0;
          for (int j = 0; j < i; j++) if (bq[j].id == bq[i].id) older = 1;
          if (!older && bq[i].ready_at <= cyc) cand.push_back(i);
        end
        if (cand.size() > 0 && ($urandom_range(99) < 70)) begin
          automatic int k = ooo ? cand[$urandom_range(cand.size()-1)] : cand[0];
          if (ooo || k == 0) begin
            s.b_valid <= 1; s.b_id <= bq[k].id; s.b_resp <= 2'b00; s.b_user <= '0; bq.delete(k);
          end
        end
      end
      awq_cnt_q <= awq.size();
    end
  end

  // ---- address / ID / burst checks ----
  task automatic chk_aw();
    if (!chk_en) return;
    if (s.aw_burst != 2'b01) tb_err($sformatf("%s AW burst=%0d addr=%h", NAME, s.aw_burst, s.aw_addr));
    if (s.aw_size != 3'd6 && !(narrow_ok && s.aw_size < 3'd6)) tb_err($sformatf("%s AW size=%0d addr=%h", NAME, s.aw_size, s.aw_addr));
    if ((s.aw_addr >> 12) != ((((s.aw_addr >> 6) + s.aw_len) << 6) + 63) >> 12)
      tb_err($sformatf("%s AW crosses 4KB addr=%h len=%0d", NAME, s.aw_addr, s.aw_len));
    chk_win(s.aw_addr, "AW");
    // mem-side PW DMA drives {1, zeros} (hbm_mux select bit = MSB of the bus ID, any width); the cache side has the MSB = 0
    if (s.aw_id[$bits(s.aw_id)-1] && s.aw_id != {1'b1, {($bits(s.aw_id)-1){1'b0}}}) tb_err($sformatf("%s AW id=%b: MSB set but not the mem-DMA id {1,0..0}", NAME, s.aw_id));
  endtask
  task automatic chk_ar();
    if (!chk_en) return;
    if (s.ar_burst != 2'b01) tb_err($sformatf("%s AR burst=%0d addr=%h", NAME, s.ar_burst, s.ar_addr));
    if (s.ar_size != 3'd6 && !(narrow_ok && s.ar_size < 3'd6)) tb_err($sformatf("%s AR size=%0d addr=%h", NAME, s.ar_size, s.ar_addr));
    chk_win(s.ar_addr, "AR");
    if (s.ar_id[$bits(s.ar_id)-1]) tb_err($sformatf("%s AR id=%b: MSB set (the mem-side DMA never reads)", NAME, s.ar_id));
  endtask
  task automatic chk_win(logic [63:0] a, string w);
    if (a[63:35] != 0 || a[34:31] != LANE_ID[3:0])
      tb_err($sformatf("%s %s addr=%h outside lane %0d HBM block", NAME, w, a, LANE_ID));
  endtask

  // ---- AXI stability assertions (master -> model direction) ----
  logic p_awv, p_awr, p_wv, p_wr, p_arv, p_arr;
  logic [63:0] p_awa, p_ara; logic [ID_W-1:0] p_awi, p_ari; logic [7:0] p_awl, p_arl;
  logic [511:0] p_wd; logic [63:0] p_ws; logic p_wl;
  always @(posedge clk) begin
    if (!rstn) begin p_awv <= 0; p_wv <= 0; p_arv <= 0; end
    else begin
      if (p_awv && !p_awr && !(s.aw_valid && s.aw_addr == p_awa && s.aw_id == p_awi && s.aw_len == p_awl))
        tb_err($sformatf("%s AW changed/dropped while !ready", NAME));
      if (p_arv && !p_arr && !(s.ar_valid && s.ar_addr == p_ara && s.ar_id == p_ari && s.ar_len == p_arl))
        tb_err($sformatf("%s AR changed/dropped while !ready", NAME));
      if (p_wv && !p_wr && !(s.w_valid && s.w_data === p_wd && s.w_strb === p_ws && s.w_last === p_wl))
        tb_err($sformatf("%s W changed/dropped while !ready", NAME));
      p_awv <= s.aw_valid; p_awr <= s.aw_ready; p_awa <= s.aw_addr; p_awi <= s.aw_id; p_awl <= s.aw_len;
      p_arv <= s.ar_valid; p_arr <= s.ar_ready; p_ara <= s.ar_addr; p_ari <= s.ar_id; p_arl <= s.ar_len;
      p_wv <= s.w_valid; p_wr <= s.w_ready; p_wd <= s.w_data; p_ws <= s.w_strb; p_wl <= s.w_last;
    end
  end
endmodule

// ----------------------------------------------------------------------------------------------
module dpa_axil_bfm (
  input  logic        clk,
  input  logic        rstn,
  output logic        awvalid, output logic [31:0] awaddr, input logic awready,
  output logic        wvalid,  output logic [31:0] wdata,  input logic wready,
  input  logic        bvalid,  input  logic [1:0] bresp,   output logic bready,
  output logic        arvalid, output logic [31:0] araddr, input logic arready,
  input  logic        rvalid,  input  logic [31:0] rdata,  input logic [1:0] rresp, output logic rready
);
  import dpa_tb_pkg::*;
  semaphore sem = new(1);
  int gap_pct = 30;          // chance of a random idle gap before each transaction
  longint unsigned n_wr = 0, n_rd = 0;

  initial begin
    awvalid = 0; wvalid = 0; bready = 0; arvalid = 0; rready = 0; awaddr = '0; wdata = '0; araddr = '0;
  end

  task automatic rnd_gap();
    while ($urandom_range(99) < gap_pct) @(posedge clk);
  endtask

  task automatic write(input logic [31:0] a, input logic [31:0] d, output logic [1:0] resp);
    bit aw_done = 0, w_done = 0;
    sem.get();
    rnd_gap();
    // AW and W independently, random order
    fork
      begin
        if ($urandom_range(1)) repeat ($urandom_range(3)) @(posedge clk);
        awaddr <= a; awvalid <= 1;
        do @(posedge clk); while (!awready);
        awvalid <= 0;
      end
      begin
        if ($urandom_range(1)) repeat ($urandom_range(3)) @(posedge clk);
        wdata <= d; wvalid <= 1;
        do @(posedge clk); while (!wready);
        wvalid <= 0;
      end
    join
    bready <= 1;
    do @(posedge clk); while (!bvalid);
    resp = bresp;
    bready <= 0;
    n_wr++;
    sem.put();
  endtask

  task automatic read(input logic [31:0] a, output logic [31:0] d, output logic [1:0] resp);
    sem.get();
    rnd_gap();
    araddr <= a; arvalid <= 1;
    do @(posedge clk); while (!arready);
    arvalid <= 0;
    rready <= 1;
    do @(posedge clk); while (!rvalid);
    d = rdata; resp = rresp;
    rready <= 0;
    n_rd++;
    sem.put();
  endtask

  task automatic wr(input logic [31:0] a, input logic [31:0] d);
    logic [1:0] r;
    write(a, d, r);
    if (r !== 2'b00) tb_err($sformatf("host write %h resp=%0d", a, r));
  endtask
  task automatic rd(input logic [31:0] a, output logic [31:0] d);
    logic [1:0] r;
    read(a, d, r);
    if (r !== 2'b00) tb_err($sformatf("host read %h resp=%0d", a, r));
  endtask
endmodule

// ----------------------------------------------------------------------------------------------
module dpa_tx_mon #(
  parameter string NAME = "tx",
  parameter bit    ORDERED = 1
) (
  input  logic         clk,
  input  logic         rstn,
  input  logic         tvalid,
  input  logic [511:0] tdata,
  input  logic [63:0]  tkeep,
  input  logic         tlast,
  input  logic [15:0]  tuser_size,
  output logic         tready
);
  import dpa_tb_pkg::*;
  // back-pressure knobs: mode 0 = always ready, 1 = random bp_pct % ready, 2 = hold low, 3 = random + long stalls
  int bp_mode = 0;
  int bp_pct  = 50;
  int long_stall_pct = 2;   // per-cycle chance to start a 16..80 cycle stall in mode 3
  int stall_left = 0;
  bit check_en = 1;

  pkt_t exp_q[$];
  longint unsigned n_pkts = 0, n_beats = 0, n_bytes = 0, n_unexp = 0;
  int unsigned last_pkt_id = 0;
  int unsigned stall_cycles_max = 0, cur_stall = 0;

  function automatic void expect_pkt(pkt_t p); exp_q.push_back(p); endfunction

  // ready generation
  logic rdy_q;
  assign tready = rdy_q;
  always @(posedge clk) begin
    if (!rstn) begin rdy_q <= 0; stall_left = 0; end
    else begin
      case (bp_mode)
        0: rdy_q <= 1;
        1: rdy_q <= ($urandom_range(99) < bp_pct);
        2: rdy_q <= 0;
        default: begin
          if (stall_left > 0) begin stall_left--; rdy_q <= 0; end
          else if ($urandom_range(999) < long_stall_pct*10) begin stall_left = 16 + $urandom_range(64); rdy_q <= 0; end
          else rdy_q <= ($urandom_range(99) < bp_pct);
        end
      endcase
    end
  end

  // protocol checks + packet assembly
  byte unsigned cur[$];
  bit in_pkt = 0;
  int unsigned cur_ts = 0, cur_beats = 0;
  logic pv, pr, pl; logic [511:0] pd; logic [63:0] pk; logic [15:0] pu;

  always @(posedge clk) begin
    if (!rstn) begin
      in_pkt = 0; cur.delete(); pv <= 0;
    end else begin
      if (pv && !pr) begin
        if (!tvalid) tb_err($sformatf("%s: tvalid dropped before tready", NAME));
        else if (tdata !== pd || tkeep !== pk || tlast !== pl || tuser_size !== pu)
          tb_err($sformatf("%s: data/keep/last/user changed while tvalid && !tready", NAME));
      end
      pv <= tvalid; pr <= tready; pd <= tdata; pk <= tkeep; pl <= tlast; pu <= tuser_size;
      if (tvalid && !tready) begin cur_stall++; if (cur_stall > stall_cycles_max) stall_cycles_max = cur_stall; end
      else cur_stall = 0;
      if (tvalid && tready) begin
        automatic int nb = $countones(tkeep);
        n_beats++;
        if (!in_pkt) begin in_pkt = 1; cur_ts = tuser_size; cur_beats = 0; cur.delete(); end
        // keep rules: contiguous low bits; only the last beat may be partial; never empty
        if (nb == 0) tb_err($sformatf("%s: beat with tkeep == 0", NAME));
        if ((tkeep & (tkeep + 64'd1)) != 0) tb_err($sformatf("%s: tkeep %h not contiguous from bit 0", NAME, tkeep));
        if (!tlast && nb != 64) tb_err($sformatf("%s: partial tkeep %h on a non-last beat", NAME, tkeep));
        for (int i = 0; i < nb; i++) cur.push_back(tdata[i*8 +: 8]);
        cur_beats++;
        if (tlast) begin
          automatic pkt_t p; automatic int found = -1;
          in_pkt = 0; n_pkts++; n_bytes += cur.size();
          p.data = new[cur.size()]; foreach (cur[i]) p.data[i] = cur[i];
          if (cur_ts != cur.size())
            tb_err($sformatf("%s: tuser_size=%0d but %0d bytes received (pkt #%0d)", NAME, cur_ts, cur.size(), n_pkts));
          if (check_en) begin
            if (exp_q.size() == 0) begin n_unexp++; tb_err($sformatf("%s: unexpected packet (%0d B) with empty expected queue", NAME, cur.size())); end
            else if (ORDERED) begin
              if (bytes_eq(p.data, exp_q[0].data)) begin last_pkt_id = exp_q[0].id; exp_q.pop_front(); end
              else begin
                automatic int fi = -1;
                for (int i = 0; i < exp_q.size(); i++) if (bytes_eq(p.data, exp_q[i].data)) begin fi = i; break; end
                tb_err($sformatf("%s: pkt #%0d mismatch: got %0d B, expected %0d B (id %0d)%s", NAME, n_pkts, cur.size(),
                                 exp_q[0].data.size(), exp_q[0].id, (fi >= 0) ? $sformatf(" (matches expected #%0d: reorder/loss)", fi) : " (content differs)"));
                if (cur.size() == exp_q[0].data.size()) foreach (cur[i]) if (cur[i] !== exp_q[0].data[i]) begin
                  tb_err($sformatf("%s:   first diff at byte %0d got %02h exp %02h", NAME, i, cur[i], exp_q[0].data[i])); break; end
                exp_q.pop_front();
              end
            end else begin
              for (int i = 0; i < exp_q.size(); i++) if (bytes_eq(p.data, exp_q[i].data)) begin found = i; break; end
              if (found < 0) tb_err($sformatf("%s: pkt #%0d (%0d B) matches no expected packet", NAME, n_pkts, cur.size()));
              else begin
                for (int j = 0; j < found; j++) if (exp_q[j].grp == exp_q[found].grp)
                  tb_err($sformatf("%s: per-lane reorder: pkt id %0d overtook id %0d (grp %0d)", NAME, exp_q[found].id, exp_q[j].id, exp_q[j].grp));
                exp_q.delete(found);
              end
            end
          end
          cur.delete();
        end
      end
    end
  end
endmodule
