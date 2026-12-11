// Lane cache v3 tests of tb_cache_subsystem (uarch_cache_v3.md section 17; included inside the module; not a standalone file).
//
//   o1..o17 : section 17 tests. Tests that check OUT-OF-ORDER behaviour (o1 o2 o5 o6 o7a o7c o7d) are gated on OOO_EN (they are reported
//             SKIPPED on a v2 RTL / OOO_EN=0 and never counted as passed). The others check data, ordering per id, deadlock freedom and
//             credit bounds, which every version must satisfy: they run (and pass) on v2 as well; their OOO-specific sub-checks are
//             guarded by OOO_EN inside.
//   Probe wires tbp_* (section 11 names): hierarchical paths in ONE place (V3_SCH / V3_FLT below). They are bound only with
//   TB_HAS_OOO (the run script defines it when cache_ss_pkg has CACHE_OOO_EN); TB_OOO_STUB ties them to 0 (compile / mechanics check on v2).
//   Paths: V3_SCH = CSI.gen_ooo.cache_sched_ooo_instance (CONFIRMED by the lead); cnt_hit_* / fence_cov / fills_adm / wb_adm are scheduler ports.


  // ---------------------------------------------------------------- CAM liveness monitor (independent of the RTL compare chain)
  // a same-line wait (slm) at S3 needs a VALID RH / WH entry with the S3 set and way right now (an entry that popped after the S1 compare must not
  // be waited for). Catches the "val term removed" mutation (M3), which only adds waits and is invisible to the order checker.
`ifdef TB_HAS_OOO
  `define V3_RT `V3_SCH.route_inst
  always @(posedge clk) if (rstn && `V3_RT.s3_v) begin
    bit lr = 0, lw = 0;
    for (int i = 0; i < N_HQ; i++) begin
      if (`V3_RT.rh_val[i] && `V3_RT.rh_ks[i] == `V3_RT.s3_set && int'(`V3_RT.rh_kw[i]) == int'(`V3_RT.s3_way)) lr = 1;
      if (`V3_RT.wh_val[i] && `V3_RT.wh_ks[i] == `V3_RT.s3_set && int'(`V3_RT.wh_kw[i]) == int'(`V3_RT.s3_way)) lw = 1;
    end
    if (`V3_RT.slm_rh && !lr) tb_err($sformatf("O-CAM: slm_rh set at S3 without a valid RH entry of set %0d way %0d", `V3_RT.s3_set, `V3_RT.s3_way));
    if (`V3_RT.slm_wh && !lw) tb_err($sformatf("O-CAM: slm_wh set at S3 without a valid WH entry of set %0d way %0d", `V3_RT.s3_set, `V3_RT.s3_way));
  end
`endif

  // ---------------------------------------------------------------- v3 probes
  logic [15:0] tbp_mq_cnt, tbp_rh_cnt, tbp_wh_cnt;
  logic [31:0] tbp_cnt_hit_direct, tbp_cnt_hit_hq, tbp_cnt_hit_mq_phit, tbp_cnt_hit_mq_id, tbp_cnt_hit_mq_full, tbp_cnt_hit_not_direct, tbp_cnt_hit_mq_id_parked_pend;
  logic [15:0] tbp_fills_adm, tbp_wb_adm;
  logic [3:0]  tbp_rel_RM, tbp_rel_RW, tbp_rel_WM, tbp_rel_WR;
  logic [8:0]  tbp_fence_cov;       // pulses, see FENCE_COV_NAMES
`ifdef TB_HAS_OOO
  assign tbp_mq_cnt = `V3_SCH.mq_cnt;   assign tbp_rh_cnt = `V3_SCH.rh_cnt;   assign tbp_wh_cnt = `V3_SCH.wh_cnt;
  assign tbp_cnt_hit_direct = `V3_SCH.cnt_hit_direct;           assign tbp_cnt_hit_hq = `V3_SCH.cnt_hit_hq;
  assign tbp_cnt_hit_mq_phit = `V3_SCH.cnt_hit_mq_phit;         assign tbp_cnt_hit_mq_id = `V3_SCH.cnt_hit_mq_id;
  assign tbp_cnt_hit_mq_full = `V3_SCH.cnt_hit_mq_full;         assign tbp_cnt_hit_not_direct = `V3_SCH.cnt_hit_not_direct;
  assign tbp_cnt_hit_mq_id_parked_pend = `V3_SCH.cnt_hit_mq_id_parked_pend;
  assign tbp_rel_RM = `V3_SCH.queues_inst.rel_RM_q; assign tbp_rel_RW = `V3_SCH.queues_inst.rel_RW_q; assign tbp_rel_WM = `V3_SCH.queues_inst.rel_WM_q; assign tbp_rel_WR = `V3_SCH.queues_inst.rel_WR_q;
  assign tbp_fills_adm = `V3_SCH.fills_adm;  assign tbp_wb_adm = `V3_SCH.wb_adm;      // 8 bit scheduler outputs
  assign tbp_fence_cov = `V3_SCH.fence_cov;     // 9-bit pulse vector (see FENCE_COV_NAMES); the RTL ties it to 0 until implemented (then +fencecov_req=1 would fail)
`else
  assign tbp_mq_cnt = '0; assign tbp_rh_cnt = '0; assign tbp_wh_cnt = '0;
  assign tbp_cnt_hit_direct = '0; assign tbp_cnt_hit_hq = '0; assign tbp_cnt_hit_mq_phit = '0; assign tbp_cnt_hit_mq_id = '0;
  assign tbp_cnt_hit_mq_full = '0; assign tbp_cnt_hit_not_direct = '0; assign tbp_cnt_hit_mq_id_parked_pend = '0;
  assign tbp_rel_RM = '0; assign tbp_rel_RW = '0; assign tbp_rel_WM = '0; assign tbp_rel_WR = '0;
  assign tbp_fills_adm = '0; assign tbp_wb_adm = '0; assign tbp_fence_cov = '0;
`endif

  // v3 bounds on the probes (every cycle)
  always @(posedge clk) if (rstn && OOO_EN) begin
    if (int'(tbp_mq_cnt) > N_MQ) tb_err($sformatf("mq_cnt %0d > N_MQ %0d", tbp_mq_cnt, N_MQ));
    if (int'(tbp_rh_cnt) > N_HQ) tb_err($sformatf("rh_cnt %0d > N_HQ %0d", tbp_rh_cnt, N_HQ));
    if (int'(tbp_wh_cnt) > N_HQ) tb_err($sformatf("wh_cnt %0d > N_HQ %0d", tbp_wh_cnt, N_HQ));
  end

  // fence corner cover points (section 17): each required to hit in the random regression (+fencecov_req=1 makes a miss an error)
  string FENCE_COV_NAMES [9] = '{"flag_set_on_popping_tail", "coverage_rule_taken", "coverage_rule_not_taken_tail_moved", "waiter_after_earlier_waiter_popped",
                                 "release_counter_at_N_HQ", "s3_full_empty_after_push_RH", "s3_full_empty_after_push_WH", "direct_with_cur_finishing_bypass",
                                 "grant_into_nxt_while_cur_busy"};
  longint unsigned fence_cov_hits [9];
  initial foreach (fence_cov_hits[i]) fence_cov_hits[i] = 0;
  always @(posedge clk) if (rstn) for (int i = 0; i < 9; i++) if (tbp_fence_cov[i] === 1'b1) fence_cov_hits[i]++;
  task automatic fence_cov_report();
    int req = 0, miss = 0;
    void'($value$plusargs("fencecov_req=%d", req));
    if (!OOO_EN) begin $display("FENCECOV skipped (OOO_EN=0)"); return; end
    foreach (FENCE_COV_NAMES[i]) begin
      $display("FENCECOV %-40s %0d%s", FENCE_COV_NAMES[i], fence_cov_hits[i], (fence_cov_hits[i] == 0) ? "  <-- NOT HIT" : "");
      if (fence_cov_hits[i] == 0) miss++;
    end
    if (req != 0 && miss != 0) tb_err($sformatf("%0d fence cover points not hit in this run", miss));
  endtask

  // S0 accepts seen (probe `accept`; same name in v2 and v3): lets a test launch the next request after the previous one was looked up
  longint unsigned n_s0_accept = 0;
`ifndef NO_PROBES
  always @(posedge clk) if (rstn && `CFI.accept) n_s0_accept++;
`endif
  // launch t, and return when its lookup (S0 accept) has happened (lookup order == launch order; one accept per single-line request)
  longint unsigned ord_base = 0; int ord_n = 0;
  task automatic ord_begin(); ord_base = n_s0_accept; ord_n = 0; endtask
  task automatic ord_wait_accept();
    ord_n++;
`ifndef NO_PROBES
    begin int w = 0; while (n_s0_accept < ord_base + ord_n && w < 400) begin @(posedge clk); w++; end
      if (w >= 400) tb_err("ordered launch: no S0 accept within 400 cycles"); end
`else
    repeat (16) @(posedge clk);
`endif
  endtask

  // ---------------------------------------------------------------- helpers
  // ids are taken modulo the id space (IDW = 2 variant); the tests that need 'another id' use distinct small ids or HID / WID
  function automatic txn rdi(logic [31:0] a, int id, int adly = 0);            return rd_nb(a, 0, 6, 1, id % IDN, adly); endfunction
  function automatic txn wri(logic [31:0] a, int id, int smode = 0, int adly = 0);  return wr_nb(a, 0, 6, 1, smode, id % IDN, adly); endfunction
  function automatic txn wli(logic [31:0] a, int id, int adly = 0);            return wr_nb(line_of(a), BPL - 1, 6, 1, 0, id % IDN, adly); endfunction   // full-line write
  function automatic int lat_of(txn t); return int'(t.t_done - t.t_acc); endfunction
  function automatic bit all_done(ref txn q[$]); foreach (q[i]) if (!q[i].done) return 0; return 1; endfunction
  function automatic int n_done(ref txn q[$]); int c = 0; foreach (q[i]) if (q[i].done) c++; return c; endfunction
  function automatic longint unsigned max_done(ref txn q[$]); longint unsigned m = 0; foreach (q[i]) if (q[i].t_done > m) m = q[i].t_done; return m; endfunction
  function automatic longint unsigned min_done(ref txn q[$]); longint unsigned m = 64'hFFFF_FFFF_FFFF_FFFF; foreach (q[i]) if (q[i].t_done < m) m = q[i].t_done; return m; endfunction
  task automatic wait_cycles_or_done(ref txn q[$], input int n);
    int w = 0; while (!all_done(q) && w < n) begin @(posedge clk); w++; end
  endtask
  task automatic warm_lines(logic [31:0] a [$]);     // make the lines resident (read once)
    foreach (a[i]) rdw(a[i]);
    quiesce();
  endtask
  function automatic int min2(int a, int b); return (a < b) ? a : b; endfunction

  // ================================================================ O1 (F1, P1): a hit of another id is not held by a miss
  // quiet latency (queues empty) of a read hit and a full-line write hit is measured first; with a long miss of id 1 outstanding the hits
  // of other ids must take exactly the same time (P1 +0) and finish before the miss; a hit of the miss's own id waits (F2).
  task automatic t_o1();
    logic [31:0] hr = A(1, S(10), 0), hw = A(1, S(11), 0), hs = A(1, S(12), 0);
    txn m, r, w, s, q;
    int lat_r, lat_w;
    longint unsigned d0, h0, n0;
    warm_lines('{hr, hw, hs});
    q = rdi(hr, 2); wait_done(q); lat_r = lat_of(q);
    q = wli(hw, 3); wait_done(q); lat_w = lat_of(q); quiesce();
    $display("[%0t] O1: quiet latencies read hit %0d, full-line write hit %0d (L=%0d)", $time, lat_r, lat_w, L);
    hbm.rd_lat_min = 200; hbm.rd_lat_max = 200; cov_bp_sample();
    d0 = tbp_cnt_hit_direct; h0 = tbp_cnt_hit_not_direct; n0 = tbp_cnt_hit_hq;
    m = rdi(A(2, S(100), 0), 1);
    r = rdi(hr, 2, 4);                  // other id, hit
    w = wli(hw, 3, 8);                  // other id, write hit
    wait_done(r); wait_done(w);
    if (lat_of(r) != lat_r) tb_err($sformatf("O1: read hit of another id took %0d cycles with a miss outstanding, quiet %0d (P1 +0)", lat_of(r), lat_r));
    if (lat_of(w) != lat_w) tb_err($sformatf("O1: write hit of another id took %0d cycles with a miss outstanding, quiet %0d (P1 +0)", lat_of(w), lat_w));
    if (m.done) tb_err("O1: precondition: the miss was answered before the hits");
    if (OOO_EN) begin
      if (tbp_cnt_hit_direct - d0 < 2) tb_err($sformatf("O1: cnt_hit_direct +%0d, expected >= 2 (the two hits)", tbp_cnt_hit_direct - d0));
      if (tbp_cnt_hit_not_direct != h0) tb_err($sformatf("O1: cnt_hit_not_direct +%0d, expected 0", tbp_cnt_hit_not_direct - h0));
      if (tbp_cnt_hit_hq != n0) tb_err($sformatf("O1: cnt_hit_hq +%0d, expected 0 (quiet hits go direct)", tbp_cnt_hit_hq - n0));
    end
    s = rdi(hs, 1);                     // the miss's own id: must wait (F2)
    wait_done(m); wait_done(s);
    if (s.t_done < m.t_done) tb_err("O1: a hit of the miss's own id completed before the miss (F2)");
    quiesce();
  endtask

  // ================================================================ O2 (F3, P5): R and B are independent
  task automatic t_o2();
    logic [31:0] hl [$]; txn rs[$], ws[$];
    for (int i = 0; i < 16; i++) hl.push_back(A(1, S(10 + i), 0));
    warm_lines(hl);
    // a) bready = 0: reads keep flowing
    b_mode = 3; cov_bp_sample();
    for (int i = 0; i < 8; i++) rs.push_back(rdi(hl[i], 1 + i));
    for (int i = 0; i < 2; i++) ws.push_back(wri(hl[8 + i], 9 + i));
    wait_cycles_or_done(rs, 600);
    if (!all_done(rs)) tb_err("O2a: reads did not complete while bready = 0");
    if (ws[0].done || ws[1].done) tb_err("O2a: precondition: B accepted with bready = 0");
    b_mode = 0; wait_all(ws); wait_all(rs); rs.delete(); ws.delete(); quiesce();
    // b) rready = 0: B of other ids keep flowing
    r_mode = 3; cov_bp_sample();
    for (int i = 0; i < 48; i++) rs.push_back(rdi(hl[i % 10], 1 + (i % 4)));
    repeat (200) @(posedge clk);                                    // the reads are looked up and stuck at the R path; the writes come behind them
    for (int i = 0; i < 6; i++) ws.push_back(wri(hl[10 + i], 9 + i, 0, 2));      // other lines than the reads (no AR / AW race)
    wait_cycles_or_done(ws, 800);
    if (!all_done(ws)) tb_err("O2b: write responses did not complete while rready = 0 (B held back by R: P5)");
    r_mode = 0; wait_all(rs); wait_all(ws); quiesce();
  endtask

  // ================================================================ O3 (F4, Q1, Q2): hits on the new line and on the victim line during the fill window
  task automatic t_o3();
    int st = S(20);
    txn m1, h1, h2, h3, m2, m3, w1, w2, ts[$];
    for (int k = 1; k <= WAYS; k++) rdw(A(k, st, 0));
    for (int k = 1; k <= WAYS; k++) wrw(A(k, st, 8 * k % L), 1);      // every way dirty
    quiesce();
    hbm.rd_lat_min = 200; hbm.rd_lat_max = 200; cov_bp_sample();
    m1 = rdi(A(WAYS + 1, st, 0), 1);               // new line: evicts the LRU way (dirty: write-back + fill)
    h1 = rdi(A(WAYS + 1, st, 0), 2, 4);            // pending hit on the new line: must see the filled data, not an old way
    h2 = rdi(A(1, st, 0), 3, 8);                   // the victim line (tag 1, LRU): now a miss again; its refetch waits for the write-back's B
    h3 = rdi(A(2, st, 0), 4, 12);                  // another resident line of the set
    m2 = rdi(A(WAYS + 2, st, 0), 5, 16);           // second miss of the set while the first is pending (WAYS=2: every way pending)
    m3 = rdi(A(WAYS + 3, st, 0), 6, 20);           // third: every way pending -> reuse of a pending way (Q2)
    ts = '{m1, h1, h2, h3, m2, m3};
    wait_all(ts); quiesce(); ts.delete();
    // writes: a partial write miss and a pending-hit write to the same new line, then a read back of everything
    w1 = wri(A(WAYS + 4, st, 0), 1, 3);            // partial write miss (fill + merge)
    w2 = wri(A(WAYS + 4, st, 0), 2, 1);            // write to the line while its fill is pending
    wait_done(w1); wait_done(w2); quiesce();
    for (int k = 1; k <= WAYS + 4; k++) rdw(A(k, st, 0));
    quiesce();
    for (int k = 1; k <= 3; k++) chk_hbm_line($sformatf("O3 victim tag %0d", k), A(k, st, 0));
  endtask

  // ================================================================ O4 (F6): a miss touches its {way,set} only after the older requests to it
  // R never ready and the R path full: older reads of every resident line of a set stay unexecuted; a read miss and a partial write
  // miss of the same set (they evict those lines) are submitted behind them. The older reads must return the OLD data (WAYS=1: the spec scenario).
  task automatic t_o4();
    int st = S(40);
    txn olds[$], blk[$], m, wm;
    logic [31:0] hl [$];
    for (int k = 1; k <= WAYS; k++) rdw(A(k, st, 0));
    for (int k = 1; k <= WAYS; k++) wrw(A(k, st, 0), 0);               // dirty, known data
    for (int i = 0; i < 24; i++) hl.push_back(A(1, S(60 + i), 0));
    warm_lines(hl);
    hbm.rd_lat_min = 20; hbm.rd_lat_max = 20;
    r_mode = 3; cov_bp_sample();
    foreach (hl[i]) blk.push_back(rdi(hl[i], 12 + (i % 3)));            // fill the R path: the following reads cannot be executed
    repeat (40) @(posedge clk);
    for (int k = 1; k <= WAYS; k++) olds.push_back(rdi(A(k, st, 0), 1 + k));       // older reads of every resident line of the set
    m = rdi(A(WAYS + 1, st, 0), 14);                                   // read miss: evicts one of them
    wm = wri(A(WAYS + 2, st, 0), 13, 3);                               // partial write miss of the same set
    repeat (400) @(posedge clk);                                       // fills arrive; the eviction must not happen before the old reads executed
    r_mode = 0;
    wait_all(olds); wait_all(blk); wait_done(m); wait_done(wm); quiesce();
    for (int k = 1; k <= WAYS + 2; k++) rdw(A(k, st, 0));
    quiesce();
  endtask

  // ================================================================ O5 (Q6): a write hit overtakes a partial write miss of another id
  task automatic t_o5();
    logic [31:0] hw = A(1, S(71), 0);
    txn pw, w, w2;
    warm_lines('{hw});
    hbm.rd_lat_min = 200; hbm.rd_lat_max = 200; cov_bp_sample();
    pw = wri(A(2, S(70), 0), 1, 3);                // partial write miss: waits for its fill
    w  = wri(hw, 2, 0, 4);                         // write hit, other id
    wait_done(w);
    if (pw.done) tb_err("O5: precondition: the partial write miss completed before the hit");
    w2 = wri(hw, 1, 0, 2);                         // write hit of the miss's id: behind it (F2)
    wait_done(pw); wait_done(w2);
    if (w2.t_done < pw.t_done) tb_err("O5: a write hit of the miss's own id completed before the miss (F2)");
    quiesce(); rdw(hw); rdw(A(2, S(70), 0));
  endtask

  // ================================================================ O6 (Q7)
  // a) clean-victim full-line write completes out of order; b) dirty-victim full-line write is granted in MQ order
  task automatic t_o6();
    txn m, fw, f2;
    int ar_at = -1, aw_at = -1, lat_q;
    logic [31:0] vict;
    begin txn q0 = wli(A(3, S(83), 0), 6); wait_done(q0); lat_q = lat_of(q0); quiesce(); end     // quiet latency of the clean-victim full-line write
    hbm.rd_lat_min = 200; hbm.rd_lat_max = 200; cov_bp_sample();
    m  = rdi(A(2, S(80), 0), 5);
    fw = wli(A(3, S(81), 0), 6, 4);                // empty set: the victim is invalid (clean)
    wait_done(fw);
    if (lat_of(fw) != lat_q) tb_err($sformatf("O6a: clean-victim full-line write took %0d cycles behind an older miss of another id, quiet %0d (out of order, +0 expected)", lat_of(fw), lat_q));
    if (m.done) tb_err("O6a: precondition: the miss was answered before the write");
    wait_done(m); quiesce();
    // b) the dirty-victim write waits behind the older miss in the miss queue
    for (int k = 1; k <= WAYS; k++) void'(wli(A(k, S(90), 0), 7));
    quiesce();
    hbm.rd_lat_min = 200; hbm.rd_lat_max = 200;
    hb_snap();
    m  = rdi(A(2, S(82), 0), 5);
    f2 = wli(A(WAYS + 1, S(90), 0), 6, 4);        // evicts the dirty LRU line of set S(90)
    wait_done(m); wait_done(f2); quiesce();
    vict = line_of(A(1, S(90), 0));
    for (int i = snap_arlog; i < hbm.ar_log.size(); i++) if (hbm.ar_log[i].addr == longint'(line_of(A(2, S(82), 0))) && ar_at < 0) ar_at = int'(hbm.ar_log[i].cyc);
    for (int i = snap_awlog; i < hbm.aw_log.size(); i++) if (hbm.aw_log[i].addr == longint'(vict) && aw_at < 0) aw_at = int'(hbm.aw_log[i].cyc);
    if (ar_at < 0 || aw_at < 0) tb_err($sformatf("O6b: AR/AW of the scenario not found (ar %0d aw %0d)", ar_at, aw_at));
    else if (aw_at < ar_at + 200) tb_err($sformatf("O6b: the dirty-victim write-back (AW cycle %0d) left before the older miss was granted (its AR cycle %0d + 200): MQ order broken", aw_at, ar_at));
    chk_hbm_line("O6b", vict);
  endtask
  // c) two write-backs of one line, B delayed 500: the refetch waits for each B (F7), the HBM holds the last data (not OOO-gated)
  task automatic t_o6c();
    int st = S(95);
    hbm.b_dly_min = 500; hbm.b_dly_max = 500; cov_bp_sample();
    for (int rep = 0; rep < 2; rep++) begin
      wrw(A(1, st, 0), 0);                                          // X dirty
      for (int k = 2; k <= WAYS + 1; k++) rdw(A(k, st, 0));         // evicts X: write-back (B in 500 cycles)
      rdw(A(1, st, 0));                                             // refetch of X: must wait for the B
    end
    wrw(A(1, st, 0), 0);
    for (int k = 2; k <= WAYS + 1; k++) rdw(A(k, st, 0));
    quiesce();
    chk_hbm_line("O6c", A(1, st, 0));
    if (hbm.n_aw < 3) tb_err($sformatf("O6c: only %0d write-backs", hbm.n_aw));
  endtask

  // ================================================================ O7 (P5, decision 16)
  // a) 32 long-latency misses + 16 hits (= the 48 read credits) (id 15, no miss of that id): the hits complete first
  task automatic t_o7a();
    logic [31:0] hl [$]; txn ms[$], hs[$];
    for (int i = 0; i < 16; i++) hl.push_back(A(1, S(10 + i), 0));
    warm_lines(hl);
    hbm.rd_lat_min = 300; hbm.rd_lat_max = 300; cov_bp_sample();
    for (int i = 0; i < 32; i++) ms.push_back(rdi(A(2, S(100 + i), 0), i % HID));      // 32 + 16 = N_RD: no hit is held by the S0 read credit (decision 16)
    for (int i = 0; i < 16; i++) hs.push_back(rdi(hl[i], HID, (i == 0) ? 20 : 0));      // adly is cumulative in the AR driver
    wait_all(hs);
    if (all_done(ms)) tb_err("O7a: precondition: misses done before the hits");
    wait_all(ms); quiesce();
    foreach (hs[i]) $display("[%0t] O7a hit %0d: acc %0d done %0d (lat %0d)  miss0 done %0d", $time, i, hs[i].t_acc, hs[i].t_done, lat_of(hs[i]), ms[0].t_done);
    if (max_done(hs) >= min_done(ms)) tb_err($sformatf("O7a: the 16 hits finished at cycle %0d, the first miss at %0d: hits were held by misses", max_done(hs), min_done(ms)));
  endtask
  // b) more than 48 reads offered: the S0 read credit stalls, no deadlock (all versions)
  task automatic t_o7b();
    txn ts[$];
    hbm.rd_lat_min = 100; hbm.rd_lat_max = 100; cov_bp_sample();
    for (int i = 0; i < 70; i++) ts.push_back(rdi(A(2 + i / NSET, S(100 + i % NSET), 0), $urandom_range((1 << IDW) - 1)));
    wait_all(ts); quiesce();
    if (OOO_EN && max_rob > N_RD + N_WR) tb_err($sformatf("O7b: rob_cnt reached %0d > %0d", max_rob, N_RD + N_WR));
  endtask
  // c) rready = 0 until RH holds 8, an MQ fill waits for a fill credit: other-id write hits still complete (WH), all complete afterwards
  task automatic t_o7c();
    logic [31:0] hl [$]; txn ms[$], hs[$], ws[$];
    int nm = (N_MSHR + 4 <= 20) ? N_MSHR + 4 : 18;      // reads admitted and not granted <= N_RD = 48 (decision 16): 30 hits + nm misses must fit,
                                                         // so with N_MSHR > 16 the fill credit itself is not exhausted here (O7c keeps the RH-full / WH-free checks)
    longint unsigned f0;
    logic [31:0] wl [$];
    for (int i = 0; i < 30; i++) hl.push_back(A(1, S(10 + i), 0));
    for (int i = 0; i < 4; i++) wl.push_back((WAYS >= 2) ? A(5, S(10 + i), 0) : A(1, S(60 + i), 0));   // other lines (no AR / AW race); W = 1: another set (a tag-5 line would evict the read-hit line)
    warm_lines(hl); warm_lines(wl);
    hbm.rd_lat_min = 500; hbm.rd_lat_max = 500; cov_bp_sample();
    f0 = tbp_cnt_hit_mq_full;
    r_mode = 3;
    for (int i = 0; i < nm; i++) ms.push_back(rdi(A(2 + i / NSET, S(100 + i), 0), 0));
    for (int i = 0; i < 30; i++) hs.push_back(rdi(hl[i], HID, (i == 0) ? 2 : 0));
    for (int i = 0; i < 4; i++) ws.push_back(wri(wl[i], WID, 0, (i == 0) ? 300 : 0));      // after the hits are held (adly is cumulative)
    wait_cycles_or_done(ws, 1200);
    if (!all_done(ws)) tb_err("O7c: write hits of another id did not complete while R is blocked and a fill waits for a credit");
    if (all_done(hs)) tb_err("O7c: precondition: the reads completed with rready = 0");
    if (OOO_EN && tbp_cnt_hit_mq_full == f0) tb_err("O7c: no read hit went to MQ because RH was full (cnt_hit_mq_full unchanged)");
    r_mode = 0;
    wait_all(ms); wait_all(hs); quiesce();
  endtask
  // d) N_MSHR write-backs outstanding (HBM B withheld), a dirty-victim full-line write waits for a write-back credit: other-id write hits
  //    complete through WH; a same-id write hit queues behind it
  task automatic t_o7d();
    logic [31:0] hl [$]; txn fws[$], ow[$], sw, ts[$];
    int nv = N_MSHR + 1, nsets = (NSET < 80) ? NSET - 20 : 80;
    if (nv > nsets) begin $display("[%0t] O7d: only %0d sets, N_MSHR+1 = %0d victims needed: part skipped", $time, nsets, nv); return; end
    for (int i = 0; i < 6; i++) hl.push_back(A(1, S(10 + i), 0));
    warm_lines(hl);
    for (int t = 1; t <= WAYS; t++) for (int i = 0; i < nv; i++) ts.push_back(wli(A(t, S(20 + i), 0), 1));      // every way of nv sets dirty
    wait_all(ts); quiesce(); ts.delete();
    hbm.b_pct = 0; cov_bp_sample();                                    // no write-back is acknowledged
    for (int i = 0; i < nv; i++) fws.push_back(wli(A(WAYS + 1, S(20 + i), 0), 1, (i < 17) ? i : 0));   // adly is cumulative: spread only the first 17         // nv dirty-victim full-line writes (id 1)
    repeat (300 + 8 * nv) @(posedge clk);
    for (int i = 0; i < 4; i++) ow.push_back(wri(hl[i], WID, 0, 2 * i));  // write hits of another id
    sw = wri(A(WAYS + 1, S(20), 0), 1, 0, 20);                         // write hit of id 1 (the line the first full-line write allocated)
    wait_cycles_or_done(ow, 800);
    $display("[%0t] O7d state: mq_cnt %0d wh_cnt %0d wb_out %0d wb_adm %0d fws done %0d/%0d ow done %0d", $time, tbp_mq_cnt, tbp_wh_cnt, `PRB_WBO, tbp_wb_adm, n_done(fws), nv, n_done(ow));
    if (!all_done(ow)) tb_err("O7d: write hits of another id did not complete while a dirty-victim write waits for a write-back credit");
    if (sw.done && !fws[nv - 1].done) tb_err("O7d: a write hit of id 1 completed before the older write of id 1 that waits for the credit (F2)");
    hbm.b_pct = 100;
    wait_all(fws); wait_done(sw); quiesce();
  endtask

  // ================================================================ O8: chain of read/write requests to the lines of one set, issued in lookup order, fences
  task automatic t_o8();
    int st = S(30), nl = 3, n = 48;
    txn ts[$];
    for (int rd = 0; rd < 4; rd++) begin
      r_mode = (rd % 2) ? 2 : 1; b_mode = (rd / 2) ? 2 : 1; r_pct = 30 + 20 * rd; b_pct = 40 + 15 * rd; cov_bp_sample();
      hbm.rd_lat_min = (rd < 2) ? 20 : 120; hbm.rd_lat_max = hbm.rd_lat_min;
      for (int k = 1; k <= nl; k++) rdw(A(k, st, 0));
      ord_begin();
      for (int i = 0; i < n; i++) begin
        logic [31:0] a = A(1 + $urandom_range(nl - 1), st, 64 * $urandom_range(BPL - 1));
        int id = $urandom_range((1 << IDW) - 1);
        if ($urandom_range(1)) ts.push_back(wri(a, id, $urandom_range(3)));
        else ts.push_back(rdi(a, id));
        ord_wait_accept();
      end
      wait_all(ts); ts.delete(); r_mode = 0; b_mode = 0; quiesce();
      for (int k = 1; k <= nl; k++) rdw(A(k, st, 0));
    end
  endtask

  // ================================================================ O9 / O10 / O16 / O14: random traffic engines under special back-pressure
  task automatic o_random(string nm, int rounds, int nops);
    for (int rd = 0; rd < rounds; rd++) begin
      cfg_random(rd);
      case (nm)
        "o9":  begin r_mode = 1 + (rd % 2); b_mode = 1 + (rd % 2); r_pct = 20 + 10 * rd; b_pct = 20 + 10 * rd; end         // credit bounds under random R/B ready
        "o10": begin hbm.r_pct = 20 + 15 * (rd % 3); hbm.rd_lat_min = 2; hbm.rd_lat_max = 120; end                        // HBM R gaps
        "o14": begin hbm.rd_lat_min = 200; hbm.rd_lat_max = 200; hbm.ar_rdy_pct = 100; vgap_pct = 0; end                 // many fills in flight (N_MSHR build)
        "o16": begin hbm.rd_lat_min = 100; hbm.rd_lat_max = 150; end                                                     // N_MSHR = 2 bounds
        default: ;
      endcase
      cov_bp_sample();
      rnd_traffic(nops, nops * 3);
      r_mode = 0; b_mode = 0; vgap_pct = 0;
      rnd_sweep();
    end
    $display("[%0t] %s: %0d operations, max fills_out %0d (N_MSHR %0d), max rob %0d, R ooo %0d B ooo %0d interleaved R %0d", $time, nm, rnd_ops, max_fills, N_MSHR, max_rob, n_r_ooo, n_b_ooo, n_r_interleave);
  endtask
  task automatic t_o9();  o_random("o9", 4, 20); endtask
  task automatic t_o10(); o_random("o10", 3, 20); endtask
  task automatic t_o14();
    o_random("o14", 3, 25);
    if (OOO_EN && N_MSHR > 16 && max_fills <= 16) tb_err($sformatf("O14: only %0d fills outstanding with N_MSHR %0d", max_fills, N_MSHR));
  endtask
  task automatic t_o16(); o_random("o16", 3, 20); endtask

  // ================================================================ O11: bready = 0 for 2000 cycles: read hits keep flowing, no deadlock, everything completes afterwards
  task automatic t_o11();
    logic [31:0] hl [$]; txn rs[$], ws[$], os[$];
    logic [31:0] wl [$];                                 // lines of the writes: disjoint from the lines the reads use (AR / AW are not ordered against each other)
    for (int i = 0; i < 16; i++) begin hl.push_back(A(1, S(10 + i), 0)); wl.push_back(A(5, S(30 + i), 0)); end
    warm_lines(hl); warm_lines(wl);
    hbm.rd_lat_min = 40; hbm.rd_lat_max = 40;
    b_mode = 3; cov_bp_sample();
    for (int i = 0; i < 24; i++) ws.push_back($urandom_range(1) ? wri(A(6 + $urandom_range(1), S(120 + i), 0), 8 + (i % 4), 3) : wri(wl[i % 16], 8 + (i % 4)));
    for (int i = 0; i < 16; i++) rs.push_back(rdi(hl[i], 2 + (i % (IDN - 2)), 8 + 2 * i));      // read hits of other ids
    for (int i = 0; i < 8; i++) os.push_back(rdi(A(3, S(150 + i), 0), 1, 60));  // read misses (id 1)
    repeat (2000) @(posedge clk);
    if (OOO_EN) begin
      foreach (rs[i]) if (!rs[i].done) tb_err($sformatf("O11: read hit %0d did not complete while bready = 0 (R independent of B)", i));
    end
    b_mode = 0;
    wait_all(ws); wait_all(rs); wait_all(os); quiesce();
  endtask

  // ================================================================ O12: write-back sequence bound: dirty misses queued + N_MSHR write-backs outstanding with B delayed
  task automatic t_o12();
    int nsets = (NSET < 64) ? NSET - 16 : 64;
    txn ts[$], rf[$];
    for (int t = 1; t <= WAYS; t++) for (int i = 0; i < nsets; i++) ts.push_back(wli(A(t, S(16 + i), 0), $urandom_range((1 << IDW) - 1)));
    wait_all(ts); quiesce(); ts.delete();
    hbm.b_dly_min = 3000; hbm.b_dly_max = 3000; hbm.rd_lat_min = 40; hbm.rd_lat_max = 40; cov_bp_sample();
    hb_snap();
    for (int i = 0; i < nsets; i++) ts.push_back(rdi(A(WAYS + 1, S(16 + i), 0), $urandom_range((1 << IDW) - 1)));      // dirty-victim read misses
    repeat (200) @(posedge clk);
    for (int i = 0; i < 6; i++) rf.push_back(rdi(A(1, S(16 + i), 0), 3 + i));                                          // refetch of evicted dirty lines: must wait for the B
    wait_all(ts); wait_all(rf); quiesce();
    for (int i = 0; i < 6; i++) chk_hbm_line($sformatf("O12 set %0d", i), A(1, S(16 + i), 0));
    if (int'(hbm.n_aw - snap_aw) < nsets) tb_err($sformatf("O12: %0d write-backs for %0d dirty victims", hbm.n_aw - snap_aw, nsets));
  endtask

  // ================================================================ O13: invalidation with traffic of many ids in flight
  task automatic t_o13();
    int c;
    txn ts[$];
    logic [31:0] ist = AR(1, 0, 0), ien = AR(3, NSET - 1, 0);
    for (int rd = 0; rd < 3; rd++) begin
      hbm.rd_lat_min = 20 + 60 * rd; hbm.rd_lat_max = hbm.rd_lat_min; hbm.b_dly_min = 2 + 40 * rd; hbm.b_dly_max = hbm.b_dly_min; cov_bp_sample();
      ord_begin();
      for (int i = 0; i < 40; i++) begin
        // reads and writes use disjoint sets (AR / AW are not ordered against each other: no race pairs); the writes make dirty lines the flush drops
        int wr = ($urandom_range(2) == 0);
        logic [31:0] a = A(1 + $urandom_range(2), S($urandom_range(((NSET < 64) ? NSET / 2 : 32) - 1) + (wr ? ((NSET < 64) ? NSET / 2 : 32) : 0)), 64 * $urandom_range(BPL - 1));
        int id = $urandom_range((1 << IDW) - 1);
        ts.push_back(wr ? wri(a, id, $urandom_range(3)) : rdi(a, id));
      end
      // requests not yet through S0 when invalid_valid rises are held until the flush is done (S0 gate), but the reference (snapshot at launch)
      // cannot know that: wait until every request of the burst has been looked up (S0 accept), then invalidate while they are in flight
`ifndef NO_PROBES
      begin int w = 0; while (n_s0_accept < ord_base + 40 && w < 3000) begin @(posedge clk); w++; end end
`else
      repeat (400) @(posedge clk);
`endif
      repeat (3 + 12 * rd) @(posedge clk);
      invalidate(ist, ien, c);                       // starts while requests are in flight: flushes when drained
      wait_all(ts); ts.delete(); quiesce();
      for (int i = 0; i < 40; i++) rdw(A(1 + $urandom_range(2), S($urandom_range(63)), 0));    // the range reads back as the HBM content
      quiesce();
    end
  endtask

  // ================================================================ O15: more than 16 fills in flight, HBM latency 500 (N_MSHR = 64: >= 31 AR outstanding)
  task automatic t_o15();
    txn ts[$];
    int need = min2(N_MSHR, 32) - 1;
    hbm.rd_lat_min = 500; hbm.rd_lat_max = 500; cov_bp_sample();
    hbm.clr_max(); hb_snap();
    for (int i = 0; i < 80; i++) ts.push_back(rdi(A(2 + i / NSET, S(i * 3 % NSET), 64 * (i % BPL)), $urandom_range((1 << IDW) - 1)));
    wait_all(ts); quiesce();
    $display("[%0t] O15: max HBM ARs outstanding %0d (N_MSHR %0d), max fills_out %0d", $time, hbm.max_ar_out_seen, N_MSHR, max_fills);
    if (hbm.max_ar_out_seen > N_MSHR) tb_err($sformatf("O15: %0d ARs outstanding > N_MSHR %0d", hbm.max_ar_out_seen, N_MSHR));
    if (OOO_EN && hbm.max_ar_out_seen < need) tb_err($sformatf("O15: only %0d ARs outstanding at the HBM, expected >= %0d", hbm.max_ar_out_seen, need));
  endtask

  // ================================================================ O17: section 7.2 scenarios (S3 flags of the previous cycle), swept over the request offsets
  task automatic t_o17();
    logic [31:0] hl [$]; txn ts[$], m, r1, r2, a1, a2;
    for (int i = 0; i < 16; i++) hl.push_back(A(1, S(10 + i), 0));
    warm_lines(hl);
    // 1) RH overflow: R never ready, > 8 + R-path-depth read hits of one id, then release
    hbm.rd_lat_min = 20; hbm.rd_lat_max = 20;
    r_mode = 3; cov_bp_sample();
    for (int i = 0; i < 40; i++) ts.push_back(rdi(hl[i % 16], 4, i % 2));
    repeat (300) @(posedge clk);
    if (OOO_EN && int'(tbp_rh_cnt) > N_HQ) tb_err($sformatf("O17.1: rh_cnt %0d > %0d", tbp_rh_cnt, N_HQ));
    r_mode = 0; wait_all(ts); ts.delete(); quiesce();
    // 2) same-id write after a write hit: back to back at every offset (the second is a partial miss: fill + wait)
    hbm.rd_lat_min = 60; hbm.rd_lat_max = 60;
    for (int d = 0; d < 12; d++) begin
      a1 = wri(hl[d], 5, 0);
      a2 = wri(A(2, S(40 + d), 0), 5, 3, d);
      wait_done(a1); wait_done(a2);
      if (a2.t_done < a1.t_done) tb_err($sformatf("O17.2 offset %0d: B of the second write of id 5 came before the first", d));
      quiesce();
    end
    // 3) direct after a push: miss of another id, then two read hits of one id at every offset; the id-A reads must keep their order (data checked)
    hbm.rd_lat_min = 12; hbm.rd_lat_max = 12;
    for (int d = 0; d < 40; d++) begin
      m  = rdi(A(2, S(60 + d % 20), 0), 9);
      r1 = rdi(hl[d % 16], 4, d);
      r2 = rdi(hl[(d + 1) % 16], 4, 0);
      wait_done(m); wait_done(r1); wait_done(r2);
      if (r2.t_done < r1.t_done) tb_err($sformatf("O17.3 offset %0d: second read of id 4 finished before the first", d));
      quiesce(48);
    end
  endtask

  // ================================================================ O18: release counter at N_HQ (fence cover point "release_counter_at_N_HQ")
  // rel_RM reaches N_HQ = 8 when 8 flagged RH entries pop while the MQ waiters behind them cannot pop. Setup: R path closed (rready = 0) and filled with
  // hits until one lands in RH (it is pair 0); MQ head = a very slow miss L (id 2, 1500 cycles); then pair i = read hit R_i (id_i, into RH) followed by a
  // read miss M_i with the same id (goes to MQ behind L, waits on R_i: flags the RH tail). RH = 8 flagged entries. R opened: RH pops 8 flagged entries
  // while L still holds the MQ head, so the release counter reaches 8. Lookup order = launch order (ord_*).
  logic o18_dbg = 0;
  task automatic t_o18();
    logic [31:0] hx [$], hf [$], hm [$]; txn rs[$], ms[$], fl[$], ls[$]; txn lt;
    int pid;
    if (IDN < 16) begin $display("[%0t] O18: part skipped: needs 10 distinct AXI ids (IDW %0d has %0d)", $time, IDW, IDN); return; end
    for (int i = 0; i < 7; i++) hx.push_back(A(1, S(10 + i), 0));
    for (int i = 0; i < 8; i++) hf.push_back(A(2, S(40 + i), 0));
    for (int i = 0; i < 8; i++) hm.push_back(A(3, S(60 + i), 0));          // cold lines: the misses
    warm_lines(hx); warm_lines(hf);
    r_mode = 3; hbm.rd_lat_min = 1500; hbm.rd_lat_max = 1500; cov_bp_sample();
    lt = rdi(A(4, S(90), 0), 2); ls.push_back(lt);                           // L: MQ head, 1500 cycles
    repeat (30) @(posedge clk);
    for (int k = 0; k < 80 && tbp_rh_cnt == 0; k++) begin fl.push_back(rdi(hf[k % 8], 1)); repeat (30) @(posedge clk); end   // the last filler sits in RH
    o18_dbg = 1;
    ord_begin();
    ms.push_back(rdi(hm[0], 1)); ord_wait_accept();                         // pair 0: the filler (id 1) and its waiter
    for (int i = 0; i < 7; i++) begin
      pid = 4 + i;
      rs.push_back(rdi(hx[i], pid)); ord_wait_accept();
      ms.push_back(rdi(hm[i + 1], pid)); ord_wait_accept();
    end
    repeat (50) @(posedge clk);
    $display("[%0t] O18: pairs queued, rh_cnt %0d mq_cnt %0d", $time, tbp_rh_cnt, tbp_mq_cnt);
    r_mode = 0;
    repeat (150) @(posedge clk);
    o18_dbg = 0;
    $display("[%0t] O18: rels RM %0d RW %0d WM %0d WR %0d  rh_cnt %0d mq_cnt %0d", $time, tbp_rel_RM, tbp_rel_RW, tbp_rel_WM, tbp_rel_WR, tbp_rh_cnt, tbp_mq_cnt);
    if (OOO_EN && tbp_rel_RM != 4'(N_HQ) && fence_cov_hits[4] == 0) tb_err($sformatf("O18: release counter RM %0d, expected N_HQ %0d", tbp_rel_RM, N_HQ));
    wait_all(fl); wait_all(rs); wait_all(ms); wait_all(ls); quiesce();
  endtask
