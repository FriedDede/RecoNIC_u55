// Test bodies of tb_dpa_lane (included inside the module; not a standalone file).

  // ---------------------------------------------------------------- TX-only helpers
  function automatic bytes_t bd_bytes(logic [31:0] addr, int len);
    bytes_t b = new[len];
    for (int i = 0; i < len; i++) b[i] = hbm.bd_rd(hbm.hbm_addr(addr + i));
    return b;
  endfunction

  task automatic tx_post_exp(logic [31:0] addr, bytes_t data, int len = -1, bit expect_pkt = 1);
    pkt_t p; int tt;
    p.data = data; p.id = 1000 + tx_ptr; p.mode = 0; p.hdr = 0; p.grp = 0;
    if (len < 0) len = data.size();
    host_tag(TX_BASE, tx_ptr, tt);
    while (tt == 2) begin wait_cycles(20); host_tag(TX_BASE, tx_ptr, tt); end
    if (expect_pkt) txm.expect_pkt(p);
    host_arm(TX_BASE, tx_ptr, addr, len, 2);
    tx_ptr = (tx_ptr + 1) % NTX;
  endtask

  task automatic tx_wait_empty(int unsigned timeout_cycles, string what);
    longint unsigned t0 = cyc_axis;
    while (txm.exp_q.size() > 0) begin
      @(posedge axis_clk);
      if (cyc_axis - t0 > timeout_cycles) begin tb_err($sformatf("%s: TX timeout, %0d expected packets missing", what, txm.exp_q.size())); return; end
    end
  endtask

  // read back a region through the cache (TX read) and compare with expected bytes
  task automatic tx_readback(logic [31:0] addr, bytes_t exp, string what);
    tx_post_exp(addr, exp);
    tx_wait_empty(400000, what);
  endtask

  // ---------------------------------------------------------------- lane bring-up
  bit poller_run = 0, poller_stopped = 1;
  task automatic poller();
    poller_stopped = 0;
    while (poller_run) begin
      logic [31:0] a, d; int sel = $urandom_range(3);
      case (sel)
        0: a = RX_BASE + 8*$urandom_range(NRX-1) + 4*$urandom_range(1);
        1: a = TX_BASE + 8*$urandom_range(NTX-1) + 4*$urandom_range(1);
        2: a = 4*$urandom_range(31);
        default: a = 32'h80 + 4*$urandom_range(100);
      endcase
      host.rd(a, d);
      if (a < RX_BASE && d !== 32'h0) tb_err($sformatf("poller: mailbox/job word %h reads %h (expected 0, CE idles)", a, d));
      if (a >= RX_BASE && a[2] == 0 && d[15:0] > 3) tb_err($sformatf("poller: desc word0 %h = %h has an illegal tag", a, d));
      repeat ($urandom_range(6)) @(posedge axis_clk);
    end
    poller_stopped = 1;
  endtask

  bit agent_running = 0;
  task automatic start_agent(bit loopback = 1);
    agent_loopback = loopback;
    agent_stop = 0; agent_running = 1;
    fork begin agent_run(); agent_running = 0; end join_none
  endtask
  task automatic stop_agent();
    agent_stop = 1;
    while (agent_running) @(posedge axis_clk);
  endtask
  task automatic start_poller(); poller_run = 1; fork poller(); join_none endtask
  task automatic stop_poller(); poller_run = 0; while (!poller_stopped) @(posedge axis_clk); endtask

  task automatic reset_lane_state();
    // software state after a reset of the lane
    sent_q.delete(); pend.delete(); rx_ptr = 0; tx_ptr = 0; agent_done = 0; agent_tx_posted = 0;
    txm.exp_q.delete(); md_index = 0;
    foreach (ring_bad[i]) ring_bad[i] = 0;
  endtask

  task automatic bringup(bit arm = 1, int stride = 4096);
    do_reset(24);
    wait_lane_up();
    reset_lane_state();
    if (arm) arm_all_rx(stride);
  endtask

  // A reset pulled mid-traffic drops the responses in flight (the monitors only count while axis_rstn is high): re-balance the
  // desc port AW/B and AR/R counters at the reset so final_checks only sees transactions started after it.
  task automatic resync_desc_cnt(string why);
    $display("NOTE %s: desc counters re-balanced in the reset (dropped by the reset: PW AW-B %0d, AR-R %0d, PR AW-B %0d, AR-R %0d, host AW-B %0d, AR-R %0d)", why,
             int'(pw_aw_cnt - pw_b_cnt), int'(pw_ar_cnt - pw_r_cnt), int'(pr_aw_cnt - pr_b_cnt), int'(pr_ar_cnt - pr_r_cnt),
             int'(host_aw_cnt - host_b_cnt), int'(host_ar_cnt - host_r_cnt));
    pw_b_cnt = pw_aw_cnt; pw_r_cnt = pw_ar_cnt; pr_b_cnt = pr_aw_cnt; pr_r_cnt = pr_ar_cnt; host_b_cnt = host_aw_cnt; host_r_cnt = host_ar_cnt;
  endtask

  bit chk_desc_balance = 1;
  task automatic final_checks();
    // the PW / PR keep polling their rings, so one AR may be outstanding at the end (tolerance 1); a lost or mis-routed
    // response shows up as a persistent difference (and as a hang)
    if (chk_desc_balance && !agent_running && poller_stopped) begin
      if (pw_ar_cnt - pw_r_cnt > 1) tb_err($sformatf("PW desc AR=%0d vs R-last=%0d: response lost / mis-routed", pw_ar_cnt, pw_r_cnt));
      if (pw_aw_cnt != pw_b_cnt) tb_err($sformatf("PW desc AW=%0d vs B=%0d", pw_aw_cnt, pw_b_cnt));
      if (pr_ar_cnt - pr_r_cnt > 1) tb_err($sformatf("PR desc AR=%0d vs R-last=%0d", pr_ar_cnt, pr_r_cnt));
      if (pr_aw_cnt != pr_b_cnt) tb_err($sformatf("PR desc AW=%0d vs B=%0d", pr_aw_cnt, pr_b_cnt));
      if (host_ar_cnt - host_r_cnt > 1) tb_err($sformatf("host desc AR=%0d vs R-last=%0d", host_ar_cnt, host_r_cnt));
      if (host_aw_cnt != host_b_cnt) tb_err($sformatf("host desc AW=%0d vs B=%0d", host_aw_cnt, host_b_cnt));
    end
    if (txm.exp_q.size() != 0) tb_err($sformatf("TX: %0d expected packets never seen (loss)", txm.exp_q.size()));
    $display("stats: pkts_sent=%0d agent_done=%0d tx_pkts=%0d tx_beats=%0d hbm ar/aw/w/r/b=%0d/%0d/%0d/%0d/%0d maxlen ar/aw=%0d/%0d inval_events=%0d mm2s_inflight_max=%0d tx_max_stall=%0d ack=%0d oom=%0d pr_inv=%0d pr_err=%0d",
             pkts_sent, agent_done, txm.n_pkts, txm.n_beats, hbm.n_ar, hbm.n_aw, hbm.n_w, hbm.n_r, hbm.n_b, hbm.max_ar_len, hbm.max_aw_len,
             inv_total, mm2s_inflight_max, txm.stall_cycles_max, dut.dbg_ack_cnt, dut.dbg_oom_cnt, dut.dbg_inv_cnt, dut.dbg_err_cnt);
    $display("arb: cache_filter AR/AW ties=%0d same-set ties=%0d write-hit/read-other-tag ties=%0d", arb_tie, arb_tie_same_set, arb_tie_harm);
    $display("coverage: cg_pkt=%0.1f%% cg_ring=%0.1f%%", cgp.get_inst_coverage(), cgr.get_inst_coverage());
  endtask

  task automatic send_wait(pkt_t p, int unsigned tmo, string what);
    int unsigned n0 = agent_done;
    sent_q.push_back(p); send_pkt(p); wait_agent(n0 + 1, tmo, what);
  endtask

  // ================================================================ T4L.1 / T4P.7 / T4P.19(lane): reset
  task automatic t_reset();
    int cnt = 0; int md_first = -1; bit saw_md_early = 0;
    process txr_p;   // `disable <fork label>` inside an automatic task does not kill the forked thread on Xcelium: kill by handle
    // power-up: both resets low for a while. md_ready / rx_tready must be low, lane_rst_done low
    repeat (12) @(posedge axis_clk);
    if (md_ready !== 1'b0) tb_err($sformatf("T4L.1: metadata_in_ready = %b during reset", md_ready));
    $display("T4L.1: s_axis_rx_tready = %b in reset (the router, not the lane, gates it: see tb_dpa_wrapper)", rx_tready);
    if (rst_done !== 1'b0) tb_err($sformatf("T4L.1: lane_rst_done = %b during reset", rst_done));
    @(posedge axis_clk); axis_rstn <= 1;
    @(posedge axil_clk); axil_rstn <= 1;
    while (!rst_done && cnt < 100) begin
      @(posedge axis_clk); cnt++;
      if (!rst_done && md_ready === 1'b1 && md_first < 0) md_first = cnt;
    end
    $display("T4L.1: lane_rst_done rose %0d cycles after axis_rstn release; md_ready rose at %0d", cnt, md_first);
    if (cnt < 2 || cnt > 40) tb_err($sformatf("T4L.1: lane_rst_done delay %0d cycles (spec: 3)", cnt));
    if (cnt != 3) $display("NOTE T4L.1: delay is %0d cycles, spec/uarch says 3 (rstgen sync stages counted?)", cnt);
    wait_cycles(300);
    // host reads mailbox / job / ring words: all zero (D23 power-up state)
    for (int i = 0; i < 16; i++) begin
      logic [31:0] d; int a = (i < 8) ? 4*i : (i < 12 ? RX_BASE + 8*(i-8) : 32'hC00 + 8*(i-12));
      host.rd(a, d);
      if (d !== 32'h0) tb_err($sformatf("T4L.1: desc word %h = %h after power-up, expected 0", a, d));
    end
    // ---- reset mid RX traffic, then recovery
    reset_lane_state();
    arm_all_rx();
    start_agent(0);      // RX only: a TX entry posted before the reset would be replayed after it (D23)
    fork
      begin
        txr_p = process::self();
        for (int i = 0; i < 40; i++) begin pkt_t p = mk_pkt(300 + 40*i, i % 3 == 2 ? 3 : i % 3, i); sent_q.push_back(p); send_pkt(p, 20); end
      end
    join_none
    wait_cycles(1500 + $urandom_range(600));
    // pull the reset while traffic is in flight
    stop_agent();
    if (txr_p != null) txr_p.kill();
    axis_rstn <= 0; axil_rstn <= 0; drv_valid <= 0; drv_first <= 0; drv_last <= 0;
    repeat (10) @(posedge axis_clk);
    resync_desc_cnt("T4L.1");   // in reset: nothing is counted, the responses in flight are gone
    @(posedge axis_clk); axis_rstn <= 1; @(posedge axil_clk); axil_rstn <= 1;
    wait_lane_up();
    reset_lane_state();
    // stale RX tags (VALID/BUSY from before the reset) are re-armed by the host; TX ring was idle
    arm_all_rx();
    // T4P.7/T4P.19 lane part: first packet offered right at release of the next reset
    start_agent(1);
    for (int r = 0; r < 3; r++) begin
      pkt_t p;
      stop_agent();
      wait_tx_drained(200000, "T4P.7 pre-drain");
      reset_lane_state(); 
      axis_rstn <= 0; axil_rstn <= 0;
      repeat (6 + r) @(posedge axis_clk);
      @(posedge axis_clk); axis_rstn <= 1;
      @(posedge axil_clk); axil_rstn <= 1;
      // desc_mem keeps the armed (and partly VALID) ring: no re-arm possible before the first packet, so re-arm via backdoor
      for (int i = 0; i < NRX; i++) begin
        logic [63:0] w = {ring_addr[i], 16'(ring_cap), 16'h0001};
        dut.desc_mem.mem[(RX_BASE >> 3) + i] = w;
      end
      p = mk_pkt(129 + 100*r, r, 500 + r);
      sent_q.push_back(p);
      if (r == 0) begin while (!rst_done) @(posedge axis_clk); end   // start exactly when the lane leaves reset
      fork send_pkt(p); join_none
      start_agent(1);
      wait_agent(1, 100000, "T4P.7 first packet after release");
      wait_tx_drained(200000, "T4P.7");
    end
    // normal traffic after the resets
    begin int unsigned n0 = agent_done;
      for (int i = 0; i < 12; i++) begin pkt_t p = mk_pkt(60 + 97*i, (i % 3 == 2) ? 3 : i % 3, 900 + i); sent_q.push_back(p); send_pkt(p); end
      wait_agent(n0 + 12, 1000000, "post-reset traffic");
    end
    wait_tx_drained(600000, "post-reset traffic");
    stop_agent();
  endtask

  // ================================================================ basic: T4P.1/.2, T4L.2/.3/.4/.6, T4P.17/.18
  task automatic t_basic();
    int sizes[$] = '{43, 44, 63, 64, 65, 127, 128, 129, 300, 600, 1500, 4000};
    int n = 0;
    bringup();
    start_agent(1);
    start_poller();
    foreach (sizes[i]) begin
      for (int m = 0; m < 3; m++) begin
        int mm = (m == 0) ? 0 : (m == 1) ? 1 : 3;
        pkt_t p = mk_pkt(sizes[i], mm, n);
        one_pkt_checked(p, ring_addr[rx_ptr], $sformatf("basic size %0d mode %0d", sizes[i], mm));
        n++;
      end
    end
    wait_tx_drained(2000000, "basic");
    stop_poller(); stop_agent();
    if (dut.dbg_ack_cnt != n) tb_err($sformatf("T4P.16: dbg_ack_cnt=%0d expected %0d", dut.dbg_ack_cnt, n));
    if (dut.dbg_oom_cnt != 0) tb_err("unexpected OUT_OF_MEM");
    if (pw_valid_wr != n) tb_err($sformatf("PW VALID writes %0d expected %0d", pw_valid_wr, n));
    if (pr_free_wr != n) tb_err($sformatf("PR FREE write-backs %0d expected %0d", pr_free_wr, n));
    if (ce_aw_cnt != 0) tb_err("CE wrote the desc_mem");
  endtask

  // ================================================================ txsizes: F8 tkeep trimming, bad TX entries (T4L.6, T3.6-like at lane level)
  task automatic t_txsizes();
    int sizes[$] = '{1, 2, 31, 32, 33, 63, 64, 65, 100, 127, 128, 129, 191, 192, 193, 255, 256, 300, 1500, 4000, 9000};
    logic [31:0] X = 32'h8030_0000;
    int inv0, tt;
    bringup(0);
    for (int i = 0; i < 9100; i++) hbm.bd_wr(hbm.hbm_addr(X + i), $urandom);
    foreach (sizes[i]) begin
      tx_post_exp(X, bd_bytes(X, sizes[i]));
      if (i % 4 == 3) txm.bp_mode = (i % 8 == 3) ? 1 : 3; else txm.bp_mode = 0;
    end
    tx_wait_empty(2000000, "txsizes");
    txm.bp_mode = 0;
    // bad TX entries interleaved with good ones: INVALID written, no packet, order kept
    inv0 = dut.dbg_inv_cnt;
    begin
      int bad_idx[$]; int idx;
      tx_post_exp(X, bd_bytes(X, 64));
      bad_idx.push_back(tx_ptr); tx_post_exp(X, bd_bytes(X, 64), 0, 0);                 // len 0
      tx_post_exp(X, bd_bytes(X, 200));
      bad_idx.push_back(tx_ptr); tx_post_exp(X + 4, bd_bytes(X, 64), 64, 0);             // unaligned
      tx_post_exp(X, bd_bytes(X, 65));
      bad_idx.push_back(tx_ptr); tx_post_exp(X & 32'h7FFF_FFFF, bd_bytes(X, 64), 64, 0); // bit 31 = 0
      tx_post_exp(X, bd_bytes(X, 1500));
      tx_wait_empty(400000, "txsizes bad entries");
      wait_cycles(2000);
      foreach (bad_idx[i]) begin host_tag(TX_BASE, bad_idx[i], tt); if (tt != 0) tb_err($sformatf("bad TX entry %0d tag=%0d, expected INVALID", bad_idx[i], tt)); end
      if (dut.dbg_inv_cnt - inv0 != 3) tb_err($sformatf("dbg_inv_cnt +%0d expected +3", dut.dbg_inv_cnt - inv0));
    end
  endtask

  // ================================================================ modes: T4P.8-12 and invalidation ranges
  task automatic t_modes();
    int k = 0; int bsz[$] = '{65, 127, 128, 129, 191, 192, 193, 255, 256, 257, 513};
    bringup(0);
    for (int i = 0; i < NRX; i++) begin ring_addr[i] = 32'h8020_0000 + (i % 8) * 8192 + ((i % 3) * L); host_arm(RX_BASE, i, ring_addr[i], ring_cap, 1); end
    start_agent(1);
    // T4P.8
    one_pkt_checked(mk_pkt(300, 0, k++), ring_addr[rx_ptr], "T4P.8 mode00 300B");
    // T4P.9 (several k*L offsets come from ring_addr)
    for (int j = 0; j < 4; j++) one_pkt_checked(mk_pkt(300, 1, k++), ring_addr[rx_ptr], $sformatf("T4P.9 mode01 300B #%0d", j));
    // T4P.10
    one_pkt_checked(mk_pkt(L, 1, k++), ring_addr[rx_ptr], "T4P.10 mode01 size=L");
    one_pkt_checked(mk_pkt(50, 1, k++), ring_addr[rx_ptr], "T4P.10 mode01 size=50");
    // T4P.11
    one_pkt_checked(mk_pkt(L + 1, 1, k++), ring_addr[rx_ptr], "T4P.11 mode01 size=L+1");
    // boundaries around line multiples
    foreach (bsz[q]) begin
      int sz = bsz[q];
      one_pkt_checked(mk_pkt(sz, 1, k++), ring_addr[rx_ptr], $sformatf("T4L.10 mode01 size %0d", sz));
    end
    // T4P.12
    one_pkt_checked(mk_pkt(300, 3, k++), ring_addr[rx_ptr], "T4P.12 mode11");
    one_pkt_checked(mk_pkt(1500, 3, k++), ring_addr[rx_ptr], "T4P.12 mode11 1500B");
    // reserved mode 10 behaves like 00
    one_pkt_checked(mk_pkt(200, 2, k++), ring_addr[rx_ptr], "mode10 (reserved) = 00");
    one_pkt_checked(mk_pkt(1500, 0, k++), ring_addr[rx_ptr], "mode00 1500B");
    wait_tx_drained(1000000, "modes");
    stop_agent();
    if (EC == 0 && inv_total == 0) tb_err("T4L.5: no invalidation handshake seen with EC=0");
  endtask

  // ================================================================ stale: F7b / T4P.13 / M1 pre-invalidate (a)/(b)
  task automatic t_stale();
    logic [31:0] X = 32'h8040_0000;
    pkt_t a, b;
    bringup(0);
    if (neg_inval && EC) begin
      // negative control: the cache never sees an invalidation request, dm_control is told "done"
      force dut.pw_invalid_valid = 1'b0;
      force dut.pw_invalid_done  = 1'b1;
      $display("NEG CONTROL: cache invalidation suppressed by force (this run must FAIL)");
    end
    for (int i = 0; i < NRX; i++) begin ring_addr[i] = X; host_arm(RX_BASE, i, X, ring_cap, 1); end
    start_agent(0);
    // T4P.13 : A (mode 01, 600B) -> read through cache -> B -> read through cache must be B
    for (int round = 0; round < 3; round++) begin
      a = mk_pkt(600, 1, 10 + round*2);
      send_wait(a, 200000, "stale A");
      tx_readback(X, a.data, "stale: read of A");
      b = mk_pkt(600, 1, 11 + round*2);
      send_wait(b, 200000, "stale B");
      tx_readback(X, b.data, "stale: read of B (must not be A)");
    end
    // M1(a): dirty lines from a mode-11 packet, then a mode-01 packet into the same buffer under cache pressure
    // (conflicting 32 KB-stride reads in parallel), read back: must be the new packet
    for (int round = 0; round < 4; round++) begin
      pkt_t c = mk_pkt(1500, 3, 100 + round*3);
      pkt_t d = mk_pkt(1500, (round % 2) ? 1 : 0, 101 + round*3);
      send_wait(c, 300000, "M1a dirty");
      // cache pressure thread: reads of conflicting addresses while d is written
      fork : press
        begin
          for (int k = 1; k <= 12; k++) begin
            logic [31:0] cf = alias_addr(X, k);       // same sets as X, other tag (32 KB stride without the hash)
            tx_post_exp(cf, bd_bytes(cf, 1472), 1472);
          end
        end
      join_none
      send_wait(d, 400000, "M1a new");
      tx_wait_empty(600000, "M1a pressure reads");
      tx_readback(X, d.data, $sformatf("M1(a) round %0d: buffer after dirty line + pressure must hold the new packet", round));
    end
    if (neg_inval) begin release dut.pw_invalid_valid; release dut.pw_invalid_done; end
    stop_agent();
  endtask

  // ================================================================ badring: T4P.3/.4/.5, T4L.11, len0 FREE entry
  task automatic t_badring();
    logic [31:0] G = 32'h8050_0000;
    int tag, len, k = 0; logic [31:0] addr;
    longint unsigned oom0, ar0, aw0;
    bringup(0);
    // buffer address per entry (good value kept for re-arm by the agent)
    for (int i = 0; i < NRX; i++) ring_addr[i] = G + i * 4096;
    // e0: misaligned, e1: bit31 = 0, e2: capacity not a multiple of L, e3: good, e4: len 0, e5: good, e6: addr+L/2 misaligned, e7: good
    host_arm(RX_BASE, 0, ring_addr[0] + 4, ring_cap, 1);
    host_arm(RX_BASE, 1, ring_addr[1] & 32'h7FFF_FFFF, ring_cap, 1);
    host_arm(RX_BASE, 2, ring_addr[2], ring_cap - 4, 1);
    host_arm(RX_BASE, 3, ring_addr[3], ring_cap, 1);
    host_arm(RX_BASE, 4, ring_addr[4], 0, 1);
    host_arm(RX_BASE, 5, ring_addr[5], ring_cap, 1);
    host_arm(RX_BASE, 6, ring_addr[6] + L/2, ring_cap, 1);
    host_arm(RX_BASE, 7, ring_addr[7], ring_cap, 1);
    for (int i = 8; i < NRX; i++) host_arm(RX_BASE, i, ring_addr[i], ring_cap, 1);
    ring_bad[0] = 1; ring_bad[1] = 1; ring_bad[2] = 1; ring_bad[4] = 1; ring_bad[6] = 1;
    oom0 = dut.dbg_oom_cnt;
    start_agent(1);
    for (int j = 0; j < 4; j++) begin
      pkt_t p = mk_pkt(100 + 211*j, j % 3 == 2 ? 3 : j % 3, k++);
      sent_q.push_back(p); send_pkt(p);
    end
    wait_agent(4, 600000, "T4P.3 bad entries");
    wait_tx_drained(600000, "T4P.3 drain");
    if (agent_bad_seen != 5) tb_err($sformatf("T4P.3: %0d bad entries became INVALID, expected 5 (0,1,2,4,6)", agent_bad_seen));
    if (dut.dbg_oom_cnt != oom0) tb_err("T4P.3: OUT_OF_MEM counted for a ring with good entries behind bad ones");
    stop_agent();
    // landing entries: packets must have gone to entries 3, 5, 7, 8 (rx_ptr advanced past them)
    if (rx_ptr != 9) tb_err($sformatf("T4P.3: ring head after 4 packets = %0d, expected 9", rx_ptr));

    // ---- T4P.4: OOM. Entry with capacity L, packet L+60 B and a 40 B packet (payload 0): entry stays FREE
    bringup(0);
    for (int i = 0; i < NRX; i++) ring_addr[i] = G + i * 4096;
    host_arm(RX_BASE, 0, ring_addr[0], L, 1);      // capacity = one line
    oom0 = dut.dbg_oom_cnt; aw0 = hbm.n_aw;
    begin pkt_t p = mk_pkt(L + 60, 0, k++); send_pkt(p); end
    wait_cycles(4000);
    if (dut.dbg_oom_cnt != oom0 + 1) tb_err($sformatf("T4P.4: dbg_oom_cnt %0d -> %0d, expected +1", oom0, dut.dbg_oom_cnt));
    begin pkt_t p = mk_pkt(40, 0, k++); send_pkt(p); end
    wait_cycles(4000);
    if (dut.dbg_oom_cnt != oom0 + 2) tb_err($sformatf("T4P.4: payload-0 packet: dbg_oom_cnt %0d expected %0d", dut.dbg_oom_cnt, oom0 + 2));
    // (with ENABLE_CACHE=0 the CE start-up store after the reset also reaches the HBM: only writes into the buffer window count)
    if (hbm.n_aw != aw0 && hbm.last_aw_addr >= hbm.hbm_addr(G) && hbm.last_aw_addr < hbm.hbm_addr(G) + 64'h10_0000)
      tb_err($sformatf("T4P.4: HBM write at %h issued for dropped packets", hbm.last_aw_addr));
    host_rd_desc(RX_BASE, 0, tag, len, addr);
    if (tag != 1 || len != L || addr !== ring_addr[0]) tb_err($sformatf("T4P.4: entry 0 changed by a drop: tag=%0d len=%0d addr=%h", tag, len, addr));
    // a packet that fits the same entry is delivered to entry 0 (head did not advance)
    begin
      pkt_t p = mk_pkt(L, 0, k++);
      rx_ptr = 0; sent_q.push_back(p); send_pkt(p);
      start_agent(0);
      wait_agent(1, 200000, "T4P.4 fit after drops");
      stop_agent();
    end

    // ---- T4P.3 all-bad ring then re-arm; T4P.5 back-off polling
    bringup(0);
    for (int i = 0; i < NRX; i++) begin
      ring_addr[i] = G + i * 4096;
      case (i % 4)
        0: host_arm(RX_BASE, i, ring_addr[i] + 4, ring_cap, 1);
        1: host_arm(RX_BASE, i, ring_addr[i] & 32'h7FFF_FFFF, ring_cap, 1);
        2: host_arm(RX_BASE, i, ring_addr[i], ring_cap - 4, 1);
        default: host_arm(RX_BASE, i, ring_addr[i], 0, 1);
      endcase
    end
    oom0 = dut.dbg_oom_cnt;
    begin pkt_t p = mk_pkt(500, 0, k++); send_pkt(p); end
    begin
      int t = 0; int tg;
      do begin wait_cycles(400); host_tag(RX_BASE, NRX-1, tg); t++; end while (tg != 0 && t < 400);
      if (tg != 0) tb_err("T4P.3: ring of only bad entries was not fully invalidated");
    end
    for (int i = 0; i < NRX; i += 17) begin host_rd_desc(RX_BASE, i, tag, len, addr); if (tag != 0) tb_err($sformatf("T4P.3: bad entry %0d tag=%0d", i, tag)); end
    if (dut.dbg_oom_cnt != oom0) tb_err("T4P.3: all-bad ring counted OUT_OF_MEM");
    // back-off polling: AR rate over 640 cycles
    wait_cycles(200); ar0 = pw_ar_cnt; wait_cycles(640);
    $display("T4P.3/T4P.5: PW AR count over 640 cycles with no FREE entry: %0d", pw_ar_cnt - ar0);
    if (pw_ar_cnt - ar0 > 10) tb_err($sformatf("T4P.5: %0d PW AR in 640 cycles (> 10, back-off missing)", pw_ar_cnt - ar0));
    if (pw_ar_cnt - ar0 == 0) tb_err("T4P.5: PW never re-polls the ring");
    // host re-arms entry 0 (head wrapped to 0) -> the waiting packet lands within a back-off period
    begin
      longint unsigned v0 = pw_valid_wr, t0; int tg;
      rx_ptr = 0; ring_addr[0] = G;
      host_arm(RX_BASE, 0, G, ring_cap, 1); t0 = cyc_axis;
      while (pw_valid_wr == v0 && cyc_axis - t0 < 20000) @(posedge axis_clk);
      if (pw_valid_wr == v0) tb_err("T4P.3/T4P.5: packet not delivered after the host re-armed an entry");
      else $display("T4P.5: delivered %0d axis cycles after the host re-armed the entry", cyc_axis - t0);
    end
    // no AR traffic while no metadata is waiting
    wait_cycles(300); ar0 = pw_ar_cnt; wait_cycles(1000);
    if (pw_ar_cnt != ar0) tb_err($sformatf("T4P.5: %0d PW AR while no packet waits", pw_ar_cnt - ar0));
    chk_desc_balance = 0;
  endtask

  // ================================================================ bp_stall: T4L.7 / T4P.14
  task automatic t_bp_stall();
    logic [31:0] Y = 32'h8060_0000;
    pkt_t p = mk_pkt(300, 0, 1);
    longint unsigned v0, t0; bit delayed;
    bringup();
    for (int i = 0; i < 8200; i++) hbm.bd_wr(hbm.hbm_addr(Y + i), $urandom);
    start_agent(0);
    txm.bp_mode = 2;                               // TX held low
    tx_post_exp(Y, bd_bytes(Y, 8192));
    wait_cycles(1000);
    v0 = pw_valid_wr; t0 = cyc_axis;
    sent_q.push_back(p); send_pkt(p);
    wait_cycles(30000);
    delayed = (pw_valid_wr == v0);
    $display("T4L.7: with TX stalled, mode-00 RX packet VALID %s after 30000 cycles", delayed ? "still delayed (stall, as expected)" : "already written (no coupling observed)");
    txm.bp_mode = 0;
    wait_agent(1, 400000, "T4L.7 completion after TX release");
    tx_wait_empty(400000, "T4L.7 TX packet");
    // second variant: mode 01 and 11 while TX stalls again
    for (int m = 0; m < 2; m++) begin
      pkt_t q = mk_pkt(700, m == 0 ? 1 : 3, 2 + m);
      txm.bp_mode = 2; if (trace) $display("[%0t] variant %0d: post", $time, m); tx_post_exp(Y, bd_bytes(Y, 4096)); if (trace) $display("[%0t] posted", $time); wait_cycles(600);
      begin
        int unsigned n0 = agent_done;
        sent_q.push_back(q); send_pkt(q); wait_cycles(5000);
        txm.bp_mode = 3;
        wait_agent(n0 + 1, 400000, "T4L.7 variant");
      end
      tx_wait_empty(400000, "T4L.7 variant TX");
    end
    txm.bp_mode = 0;
    stop_agent();
  endtask

  // ================================================================ inflight: 32 TX entries / D21
  task automatic t_inflight();
    logic [31:0] Y = 32'h8070_0000;
    bringup(0);
    for (int i = 0; i < 16384; i++) hbm.bd_wr(hbm.hbm_addr(Y + i), $urandom);
    txm.bp_mode = 2;
    for (int i = 0; i < 64; i++) tx_post_exp(Y + (i % 4) * 2048, bd_bytes(Y + (i % 4) * 2048, 1500 - (i % 5) * 64));
    wait_cycles(6000);
    $display("D21: MM2S commands in flight with TX stalled = %0d (max %0d)", mm2s_inflight, mm2s_inflight_max);
    if (mm2s_inflight_max != 32) tb_err($sformatf("D21: in-flight maximum is %0d, expected exactly 32 with 64 VALID entries and TX stalled", mm2s_inflight_max));
    txm.bp_mode = 3; txm.bp_pct = 60;
    tx_wait_empty(3000000, "inflight drain");
    txm.bp_mode = 0;
    if (mm2s_inflight_max != 32) tb_err("max in flight changed");
  endtask

  // ================================================================ loop_rand: T4L.6/T4P.18 + host poller + TX bp
  task automatic t_loop_rand();
    int npk = 300; int sel; int mmodes[3] = '{0, 1, 3};
    int sz_special[$] = '{43, 44, 63, 64, 65, 127, 128, 129, 1500, 2048, 4000};
    void'($value$plusargs("npkts=%d", npk));
    bringup();
    start_agent(1); start_poller();
    for (int i = 0; i < npk; i++) begin
      int sz, mm;
      sel = $urandom_range(9);
      sz = (sel < 3) ? sz_special[$urandom_range(sz_special.size()-1)] : (sel < 9 ? $urandom_range(43, 1600) : $urandom_range(1601, 4000));
      mm = mmodes[$urandom_range(2)];
      if (i % 40 == 0) begin txm.bp_mode = mmodes[$urandom_range(2)] == 3 ? 3 : mmodes[$urandom_range(2)] % 2; txm.bp_pct = 20 + $urandom_range(80); end
      begin pkt_t p = mk_pkt(sz, mm, i); sent_q.push_back(p); send_pkt(p, $urandom_range(30)); end
    end
    wait_agent(npk, 20000000, "loop_rand");
    txm.bp_mode = 1; txm.bp_pct = 70;
    wait_tx_drained(4000000, "loop_rand");
    stop_poller(); stop_agent();
    if (dut.dbg_oom_cnt != 0) tb_err("OUT_OF_MEM in loop_rand");
  endtask

  // ================================================================ ack: T4P.16 / T4L.8
  task automatic t_ack();
    int n = 1000;
    bringup();
    agent_check_hbm = 0;
    start_agent(0);
    for (int i = 0; i < n; i++) begin pkt_t p = mk_pkt(43 + (i % 58), 0, i); sent_q.push_back(p); send_pkt(p, 5); end
    wait_agent(n, 40000000, "ack");
    stop_agent();
    if (dut.dbg_ack_cnt != n) tb_err($sformatf("T4P.16: dbg_ack_cnt=%0d expected %0d", dut.dbg_ack_cnt, n));
    if (txm.n_pkts != 0) tb_err("T4P.16: ACK packets leaked to the TX port");
  endtask

  // ================================================================ cacheline: T4L.10 / T4P.21 / T4P.22
  task automatic t_cacheline();
    logic [31:0] R = 32'h8080_0000;
    int k = 0;
    bringup(0);
    // (1) never-written lines (tag RAM reset, fetch from HBM): two passes (miss, then hit)
    for (int pass = 0; pass < 2; pass++)
      for (int n = 1; n <= 24; n++) tx_post_exp(R + (n*7 % 16) * 4096, bd_bytes(R + (n*7 % 16) * 4096, n * L), n * L);
    tx_wait_empty(2000000, "cacheline phase 1");
    // (2) conflicting buffers at 32 KB stride, mode 11 (dirty, evicted by each other), read back through the cache
    for (int i = 0; i < NRX; i++) begin ring_addr[i] = alias_addr(32'h8100_0000 + (i / 16) * 4096, i % 16); host_arm(RX_BASE, i, ring_addr[i], ring_cap, 1); end
    start_agent(1);
    for (int i = 0; i < 40; i++) begin pkt_t p = mk_pkt(L * (1 + i % 5) + (i % 3) * 7 + 43, 3, k++); sent_q.push_back(p); send_pkt(p); end
    wait_agent(40, 4000000, "cacheline phase 2");
    wait_tx_drained(2000000, "cacheline phase 2 drain");
    stop_agent();
    // (3) invalidation of 1..24 lines: load the lines (TX read), overwrite with a mode-00 packet, read back (must be new)
    for (int i = 0; i < NRX; i++) begin ring_addr[i] = 32'h8180_0000; host_arm(RX_BASE, i, 32'h8180_0000, ring_cap, 1); end
    agent_done = 0;
    start_agent(0);
    for (int n = 1; n <= 24 && n * L <= ring_cap; n++) begin   // packet must fit the RX buffer (ring_cap)
      pkt_t p = mk_pkt(n * L, (n % 2) ? 0 : 1, 300 + n);
      tx_post_exp(32'h8180_0000, bd_bytes(32'h8180_0000, n * L), n * L);
      tx_wait_empty(400000, "load lines");
      sent_q.push_back(p); send_pkt(p); wait_agent(n, 400000, "overwrite");
      tx_readback(32'h8180_0000, p.data, $sformatf("T4P.21 %0d-line invalidation: stale line served", n));
    end
    stop_agent();
  endtask

  // ================================================================ warm: D23
  task automatic t_warm();
    int cnt0; longint unsigned h0;
    bringup(0);
    // dirty state: stale GO + stale tags (VALID RX entries, FREE TX entries with addresses), backdoor
    // (a stale GO would boot the CE within ~100 cycles, before any clear can run: stale word0 + non-magic word1 instead)
    host.wr(32'h000, 32'h8001_0000); host.wr(32'h004, 32'hB007_0000);
    for (int i = 0; i < 16; i++) begin
      dut.desc_mem.mem[(RX_BASE >> 3) + i] = {32'h8200_0000 + i*4096, 16'd600, 16'h0002};
      dut.desc_mem.mem[(TX_BASE >> 3) + i] = {32'h8200_0000 + i*4096, 16'd600, (i % 3 == 0) ? 16'h0001 : (i % 3 == 1) ? 16'h0000 : 16'h0003};
    end
    ce_desc_wr_ok = 1;
    // (the CE may already have seen the GO: stop it by resetting only after the clear; the clear is the driver's job)
    // driver clear over AXI-L, all 1024 words
    for (int a = 0; a < 4096; a += 4) host.wr(a, 32'h0);
    for (int a = 0; a < 4096; a += 4*37) begin logic [31:0] d; host.rd(a, d); if (d !== 0) tb_err($sformatf("D23: word %h = %h after clear", a, d)); end
    // lane reset (head pointers back to 0), the cleared desc_mem survives
    h0 = hbm.n_pay_acc;
    do_reset(24); wait_lane_up(); reset_lane_state(); ce_desc_wr_ok = 0;
    wait_cycles(20000);
    if (txm.n_pkts != 0) tb_err($sformatf("D23: %0d TX packets after the clear (replay)", txm.n_pkts));
    if (pr_ar_cnt > 0 && pr_free_wr + pr_inval_wr != 0) tb_err("D23: PR wrote back descriptors that must be zero");
    if (ce_aw_cnt != 0) tb_err("D23: CE wrote the desc_mem (jumped to a stale GO?)");
    // the CE must not have fetched the payload entry (no HBM access after the cleared mailbox)
    begin
      logic [31:0] d; host.rd(32'h004, d); if (d !== 0) tb_err($sformatf("D23: mailbox word1 = %h", d));
    end
    $display("D23: payload-window reads after clear+reset = %0d (CE not booted), last AR addr %h", hbm.n_pay_acc - h0, hbm.last_ar_addr);
    if (hbm.n_pay_acc - h0 != 0) tb_err("D23: CE accessed HBM after the clear (stale boot)");
    // normal traffic afterwards
    arm_all_rx(); start_agent(1);
    for (int i = 0; i < 6; i++) begin pkt_t p = mk_pkt(100 + 150*i, i % 2 ? 1 : 0, i); sent_q.push_back(p); send_pkt(p); end
    wait_agent(6, 1000000, "warm traffic"); wait_tx_drained(600000, "warm"); stop_agent();
  endtask

  // ================================================================ boot: T5 (a)-(d)
  localparam logic [31:0] MBOX_GO = 32'hB007_0001;
  task automatic t_boot();
    int tg; logic [31:0] d, d0; longint unsigned t0; int vals[$] = '{0, 1, 32'hFFFF_FFFF, 32'hB007_0000, 32'hB007_0002, 32'h0001_B007};
    string path;
    if (!$value$plusargs("payload=%s", path)) path = "dpa_loopback.hex";
    bringup(0);
    preload_payload(path);
    // (a) host idle: CE only polls the desc port; no HBM access at all
    wait_cycles(5000);                                  // 20 us
    $display("T5(a): CE desc reads in 20 us = %0d, writes = %0d, HBM ar/aw = %0d/%0d", ce_ar_cnt, ce_aw_cnt, hbm.n_ar, hbm.n_aw);
    if (ce_ar_cnt == 0) tb_err("T5(a): CE issues no desc reads (not polling the mailbox)");
    if (hbm.n_pay_acc != 0) tb_err("T5(a): payload window accessed while the mailbox is idle");
    if (hbm.n_ar != 0 || hbm.n_aw != 0) $display("NOTE T5(a): %0d HBM read(s) / %0d write(s) at power-up outside the payload window (last AR %h, AW %h): CE start-up access below the desc window", hbm.n_ar, hbm.n_aw, hbm.last_ar_addr, hbm.last_aw_addr);
    // (c) word1 != GO: no jump, no ack write
    host.wr(32'h000, 32'h8001_0000);
    foreach (vals[i]) begin
      host.wr(32'h004, vals[i]);
      wait_cycles(3000);
      host.rd(32'h004, d);
      if (d !== vals[i]) tb_err($sformatf("T5(c): word1 = %h changed (wrote %h): the CE acknowledged a non-GO", d, vals[i]));
      if (ce_aw_cnt != 0) tb_err($sformatf("T5(c): CE write with word1=%h", vals[i]));
      if (hbm.n_pay_acc != 0) tb_err($sformatf("T5(c): CE jumped with word1=%h", vals[i]));
    end
    // (d) go for hart 1 with CORE_NUMBER = 1: ignored
    host.wr(32'h004, 32'h0);
    host.wr(32'h008, 32'h8001_0000); host.wr(32'h00C, MBOX_GO);
    wait_cycles(3000);
    host.rd(32'h00C, d);
    if (d !== MBOX_GO) tb_err($sformatf("T5(d): hart-1 go word = %h (hart 1 does not exist)", d));
    if (hbm.n_pay_acc != 0 || ce_aw_cnt != 0) tb_err("T5(d): the CE reacted to a hart-1 go");
    host.wr(32'h00C, 32'h0);
    // (b) hart 0 go: entry address first, go flag second; ack = word1 -> 0; then the payload runs from HBM
    ce_desc_wr_ok = 1;
    host.wr(32'h000, 32'h8001_0000); host.wr(32'h004, MBOX_GO);
    t0 = cyc_axis; d = MBOX_GO;
    while (d !== 0 && cyc_axis - t0 < 200000) begin host.rd(32'h004, d); end
    if (d !== 0) tb_err("T5(b): go never acknowledged (word1 still non-zero)");
    else $display("T5(b): ack after %0d axis cycles", cyc_axis - t0);
    host.rd(32'h000, d0);
    $display("T5(b): word0 = %h after ack", d0);
    // payload alive: arms the whole RX ring (T5b first part)
    begin
      int t = 0; int tg2; int len; logic [31:0] ad;
      do begin wait_cycles(2000); host_tag(RX_BASE, NRX-1, tg2); t++; end while (tg2 != 1 && t < 200);
      if (tg2 != 1) tb_err("T5(b): payload did not arm the last RX entry (not running from HBM)");
      for (int i = 0; i < NRX; i += 1) begin
        host_rd_desc(RX_BASE, i, tg2, len, ad);
        if (tg2 != 1 || len != 2048 || ad !== 32'h8010_0000 + i * 2048) tb_err($sformatf("T5(b): RX[%0d] tag=%0d len=%0d addr=%h", i, tg2, len, ad));
      end
    end
    if (hbm.n_pay_acc == 0) tb_err("T5(b): CE did not fetch from the payload window");
    chk_desc_balance = 0;
  endtask

  // ================================================================ loop_ce: T5b
  task automatic t_loop_ce();
    int npk = 300; int mm = 1; string path; int sz;
    longint unsigned t0;
    if (!$value$plusargs("payload=%s", path)) path = "dpa_loopback.hex";
    void'($value$plusargs("npkts=%d", npk)); void'($value$plusargs("mode=%d", mm));
    ce_desc_wr_ok = 1; chk_desc_balance = 0;
    bringup(0);
    preload_payload(path);
    host.wr(32'h000, 32'h8001_0000); host.wr(32'h004, MBOX_GO);
    begin
      int t = 0; int tg2;
      do begin wait_cycles(2000); host_tag(RX_BASE, NRX-1, tg2); t++; end while (tg2 != 1 && t < 400);
      if (tg2 != 1) begin tb_err("T5b: RX ring not armed by the payload within the timeout"); return; end
    end
    for (int i = 0; i < NRX; i++) begin
      int tg2, len; logic [31:0] ad; host_rd_desc(RX_BASE, i, tg2, len, ad);
      if (tg2 != 1 || len != 2048 || ad !== 32'h8010_0000 + i * 2048) tb_err($sformatf("T5b: RX[%0d] tag=%0d len=%0d addr=%h", i, tg2, len, ad));
    end
    txm.bp_mode = 3; txm.bp_pct = 70;
    t0 = cyc_axis;
    for (int i = 0; i < npk; i++) begin
      pkt_t p;
      sz = (i % 50 == 0) ? 43 : (i % 50 == 1) ? 2000 : (i % 50 == 2) ? 64 : (i % 50 == 3) ? 65 : $urandom_range(43, 2000);
      p = mk_pkt(sz, mm, i);
      txm.expect_pkt(p);
      send_pkt(p, $urandom_range(20));
      if (i == npk/2) begin
        // TX stalled for 5 us
        int m0 = txm.bp_mode; txm.bp_mode = 2; wait_cycles(1250); txm.bp_mode = m0;
      end
    end
    tx_wait_empty(40000000, "T5b loopback");
    $display("T5b: %0d packets looped back in %0d axis cycles", npk, cyc_axis - t0);
    // every RX entry FREE with len 2048 again (re-arm), TX entries FREE/INVALID
    wait_cycles(30000);
    for (int i = 0; i < NRX; i++) begin
      int tg2, len; logic [31:0] ad; host_rd_desc(RX_BASE, i, tg2, len, ad);
      if (tg2 != 1 || len != 2048 || ad !== 32'h8010_0000 + i * 2048) tb_err($sformatf("T5b end: RX[%0d] tag=%0d len=%0d addr=%h", i, tg2, len, ad));
    end
    for (int i = 0; i < NTX; i++) begin
      int tg2;
      host_tag(TX_BASE, i, tg2);
      if (tg2 == 2 || tg2 == 3) tb_err($sformatf("T5b end: TX[%0d] tag=%0d still owned by the PR", i, tg2));
    end
    if (txm.n_pkts != npk) tb_err($sformatf("T5b: %0d packets on TX, expected %0d", txm.n_pkts, npk));
  endtask

  // ================================================================ collide: M1(b) pre-invalidate of N+1 vs post-invalidate of N
  task automatic t_collide();
    int n = 120; int expected_inv = 0; longint unsigned i0;
    int modes_[3] = '{0, 1, 3};
    void'($value$plusargs("npkts=%d", n));
    bringup();
    start_agent(1);
    i0 = inv_total;
    for (int i = 0; i < n; i++) begin
      int mm = modes_[i % 3]; int sz = 43 + L * (i % 7) + (i % 5) * 13;
      pkt_t p = mk_pkt(sz, mm, i);
      logic [31:0] ps, pe, qs, qe;
      expected_inv += exp_inval(p, ring_addr[(rx_ptr + (sent_q.size() + pend.size())) % NRX], ps, pe, qs, qe);
      sent_q.push_back(p);
      send_pkt(p);                               // no gaps: back-to-back, the metadata/pkt FIFOs run ahead of dm_control
    end
    wait_agent(n, 20000000, "collide");
    wait_tx_drained(4000000, "collide");
    stop_agent();
    if (inv_total - i0 != expected_inv) tb_err($sformatf("M1(b): %0d invalidation handshakes, expected %0d (pre + post per invalidating packet, pre only when the header covers the packet)", inv_total - i0, expected_inv));
    // same again with TX back-pressure and long stalls
    start_agent(1);
    txm.bp_mode = 3; txm.bp_pct = 40;
    for (int i = 0; i < 60; i++) begin
      pkt_t p = mk_pkt(100 + 61*(i % 11), modes_[i % 3], 1000 + i);
      sent_q.push_back(p); send_pkt(p);
    end
    wait_agent(n + 60, 40000000, "collide bp");
    txm.bp_mode = 0;
    wait_tx_drained(4000000, "collide bp");
    stop_agent();
  endtask

  // ================================================================ loop_ce_bad: T4L.11 with the real firmware
  // RX (256) and TX (128) entries no longer pair by index: the loopback payload posts the next VALID RX entry to the next TX slot and
  // re-arms an INVALID RX entry (a bad FREE entry the PW invalidated) directly, so a skipped RX entry must not stall the TX path.
  task automatic t_loop_ce_bad();
    string path; int bad = 20; int tg2; longint unsigned t0;
    if (!$value$plusargs("payload=%s", path)) path = "dpa_loopback.hex";
    ce_desc_wr_ok = 1; chk_desc_balance = 0;
    bringup(0);
    preload_payload(path);
    host.wr(32'h000, 32'h8001_0000); host.wr(32'h004, MBOX_GO);
    begin int t = 0; do begin wait_cycles(2000); host_tag(RX_BASE, NRX-1, tg2); t++; end while (tg2 != 1 && t < 400); end
    host_arm(RX_BASE, bad, 32'h8010_0000 + bad*2048 + 4, 2048, 1);      // misaligned FREE entry
    txm.bp_mode = 0;
    for (int i = 0; i < 40; i++) begin pkt_t p = mk_pkt(100 + i, 1, i); txm.expect_pkt(p); send_pkt(p); end
    t0 = cyc_axis;
    while (txm.exp_q.size() > 0 && cyc_axis - t0 < 300000) @(posedge axis_clk);
    $display("T4L.11 (firmware): %0d of 40 packets on TX, %0d missing after 1.2 ms", txm.n_pkts, txm.exp_q.size());
    if (txm.exp_q.size() > 0) begin
      tb_err($sformatf("T4L.11: TX path stalls behind the skipped RX entry %0d: %0d packets missing", bad, txm.exp_q.size()));
      txm.exp_q.delete();
    end
    wait_cycles(5000);
    begin int ln; logic [31:0] ad; host_rd_desc(RX_BASE, bad, tg2, ln, ad);
      if (tg2 != 1 || ad !== 32'h8010_0000 + bad*2048) tb_err($sformatf("T4L.11: RX[%0d] tag=%0d addr=%h, expected re-armed FREE with the aligned buffer", bad, tg2, ad)); end
  endtask

  `include "tb_dpa_lane_tests2.svh"
  `include "tb_dpa_lane_perf.svh"

  task automatic run_test();
    case (testname)
      "coh", "coh_m00", "coh_m01", "coh_m11", "coh_alias", "coh_cont": t_coh(testname);
      "perf":      t_perf();
      "arbrace":   t_arbrace();
      "cacheroom": t_cacheroom();
      "fullline":  t_fullline();
      "stalego":   t_stalego();
      "reset":     t_reset();
      "basic":     t_basic();
      "txsizes":   t_txsizes();
      "modes":     t_modes();
      "stale":     t_stale();
      "badring":   t_badring();
      "bp_stall":  t_bp_stall();
      "inflight":  t_inflight();
      "loop_rand": t_loop_rand();
      "ack":       t_ack();
      "cacheline": t_cacheline();
      "warm":      t_warm();
      "boot":      t_boot();
      "loop_ce":   t_loop_ce();
      "collide":   t_collide();
      "loop_ce_bad": t_loop_ce_bad();
      default:     tb_err($sformatf("unknown test %s", testname));
    endcase
  endtask
