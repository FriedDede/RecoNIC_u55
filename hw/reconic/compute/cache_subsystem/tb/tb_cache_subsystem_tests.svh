// Tests of tb_cache_subsystem (included inside the module; not a standalone file).
// Conventions: every test starts from a reset (do_test), checks every R beat / B response against the reference as it happens
// (client scoreboard in tb_cache_subsystem.sv), counts HBM ARs / AWs with hb_snap / hb_expect after quiesce().
// Ordering rule of the stimulus: a read of bytes written by an earlier write is submitted after that write's B (AXI gives no other
// guarantee; the cache arbitrates AR against AW); a write to bytes read earlier is submitted after the R. Race tests use race_pair().

  int tmo_cycles = 400000;
  int cur_L_idx = 0;

  // ================================================================ T1..T11: tb_cache_filter.sv TESTs 1-11 (HBM AR = fetch, AW = evict)
  task automatic t_t1();      // TEST 1: read miss, clean line -> one fill
    hb_snap(); rdw(A(1, 1, 0)); quiesce(); hb_expect("T1 clean read miss", 1, 0);
  endtask
  task automatic t_t2();      // TEST 2: read hit (other offset of the same line)
    rdw(A(1, 1, 0)); quiesce();
    hb_snap(); rdw(A(1, 1, (BPL > 1) ? 64 : 8)); quiesce(); hb_expect("T2 read hit", 0, 0);
  endtask
  task automatic t_t3();      // TEST 3: write hit marks the line dirty (no HBM traffic), data read back
    rdw(A(1, 1, 0)); quiesce();
    hb_snap(); wrw(A(1, 1, 0), 3); rdw(A(1, 1, 0)); quiesce(); hb_expect("T3 write hit", 0, 0);
  endtask
  task automatic t_t4();      // TEST 4: read miss of a dirty line -> write-back (AW) and fill (AR); the write-back carries the data
    rdw(A(1, 1, 0)); wrw(A(1, 1, 0), 3); quiesce();
    hb_snap(); evict_set(1, 2); quiesce(); hb_expect("T4 dirty read miss (WAYS new tags: the last one evicts the dirty LRU line)", WAYS, 1);
    chk_hbm_line("T4 write-back data", A(1, 1, 0));
  endtask
  task automatic t_t5();      // TEST 5: read miss and write miss to the same set (different tags) at the same time
    txn r, w;
    hb_snap();
    r = rd_nb(A(3, 2, 0)); w = wr_nb(A(4, 2, 0), 0, 6, 1, 3);
    wait_done(r); wait_done(w); quiesce();
    rdw(A(4, 2, 0)); rdw(A(3, 2, 0)); quiesce();
    $display("[%0t] T5: AR +%0d AW +%0d (no count is specified; data checked by the scoreboard)", $time, hbm.n_ar - snap_ar, hbm.n_aw - snap_aw);
  endtask
  // T6..T8, T11, N9 build invalidation ranges: AR() = raw (unhashed) address {tag, index}; the range is in address space, the cached lines live in the hashed sets
  task automatic t_t6();      // TEST 6: invalidation, range covering a cached line
    int c;
    rdw(AR(5, S(50), 0)); rdw(AR(5, S(50), (BPL > 1) ? 64 : 8)); quiesce();
    invalidate(AR(5, S(49), 0), AR(5, S(51), 0), c); quiesce();
    hb_snap(); rdw(AR(5, S(50), 0)); quiesce(); hb_expect("T6 read after invalidation", 1, 0);
  endtask
  task automatic t_t7();      // TEST 7: invalidation, same index, other tag: the cached line stays
    int c;
    rdw(AR(7, S(60), 0)); quiesce();
    invalidate(AR(8, S(60), 0), AR(8, S(60), 0), c); quiesce();
    hb_snap(); rdw(AR(7, S(60), 0)); quiesce(); hb_expect("T7 tag mismatch not invalidated", 0, 0);
  endtask
  task automatic t_t8();      // TEST 8: malformed range (start after end): acked at once, no-op
    int c;
    rdw(AR(9, S(70), 0)); quiesce();
    invalidate(AR(9, S(71), 0), AR(9, S(69), 0), c);
    if (c > 40) tb_err($sformatf("T8 malformed range took %0d cycles to be acknowledged", c));
    quiesce();
    hb_snap(); rdw(AR(9, S(70), 0)); quiesce(); hb_expect("T8 malformed range is a no-op", 0, 0);
  endtask
  task automatic t_t9();      // TEST 9: stale valid+dirty tag in the last set survives a reset; the first read after the release must miss clean
    logic [31:0] a = A(6, NSET - 1, 0);
`ifndef NO_PROBES
    poke_stale(NSET - 1);
`endif
    do_reset_raw(5);
    hb_snap();
    rdw(a); quiesce();
    hb_expect("T9 stale tag cleared by the reset walk", 1, 0);
  endtask
  task automatic t_t10();     // TEST 10: write hit, then a read of the same set with another tag: the dirty update must be visible (write-back)
    wrw(A(1, S(300), 0), 3); quiesce();
    hb_snap();
    wrw(A(1, S(300), 8), 1);
    evict_set(S(300), 2); quiesce();
    hb_expect("T10 write hit + WAYS reads of other tags", WAYS, 1);
    chk_hbm_line("T10 write-back data", A(1, S(300), 0));
  endtask
  task automatic t_t11();     // TEST 11: flush range wrapping past NUM_SETS, dirty lines at both pages of one index
    int c;
    for (int run = 0; run < 2; run++) begin
      int t_first = (run == 0) ? 4 : 3;
      wrw(AR(t_first, S(100), 0), 3);
      wrw(AR(3, S(101), 0), 3);
      wrw(AR(4, S(99),  0), 3);
      wrw(AR(5, S(200), 0), 3);
      quiesce();
      hb_snap();
      invalidate(AR(3, S(100), 0), AR(4, S(100), 0), c); quiesce();
      rdw(AR(t_first, S(100), 0)); rdw(AR(3, S(101), 0)); rdw(AR(4, S(99), 0)); quiesce();
      hb_expect($sformatf("T11 run %0d covered lines invalidated, no write-back", run), 3, 0);
      hb_snap(); rdw(AR(5, S(200), 0)); quiesce(); hb_expect($sformatf("T11 run %0d line outside the range kept", run), 0, 0);
    end
  endtask

  // ================================================================ N1: full-line write miss -> no HBM AR; dirty victim -> one AW with the old data
  task automatic t_n1();
    for (int k = 0; k < 6; k++) begin
      int s = S(7 + 11 * k);
      logic [31:0] X = A(1, s, 0), Z = A(WAYS + 1, s, 0);
      txn w;
      // WAYS full-line writes fill the set (tags 1..WAYS, X = tag 1 is the LRU line): no AR, no AW
      hb_snap(); for (int t = 1; t <= WAYS; t++) begin w = wr_line_nb(A(t, s, 0), 0); wait_done(w); end
      quiesce(); hb_expect($sformatf("N1.%0d full-line write misses on an empty set", k), 0, 0);
      hb_snap(); w = wr_line_nb(Z, 0); wait_done(w); quiesce(); hb_expect($sformatf("N1.%0d full-line write miss, dirty victim", k), 0, 1);
      chk_hbm_line($sformatf("N1.%0d write-back data of the victim", k), X);
      hb_snap(); rdw(Z); rdw(Z + 64 * (BPL - 1)); quiesce(); hb_expect($sformatf("N1.%0d read of the written line hits", k), 0, 0);
      hb_snap(); w = wr_line_nb(Z, 0); wait_done(w); quiesce(); hb_expect($sformatf("N1.%0d full-line write hit", k), 0, 0);
      // clean victim: WAYS reads of new tags (evict all dirty lines), then a full-line write over a clean victim -> no AR, no AW
      evict_set(s, WAYS + 2); quiesce();
      hb_snap(); w = wr_line_nb(A(2 * WAYS + 2, s, 0), 0); wait_done(w); quiesce(); hb_expect($sformatf("N1.%0d full-line write miss, clean victim", k), 0, 0);
    end
  endtask

  // ================================================================ N2: partial tail -> fill + byte merge
  task automatic t_n2();
    int ks [4] = '{1, 5, 17, 63};
    for (int c = 0; c < 4; c++) begin
      int s = S(20 + 9 * c);
      logic [31:0] X = A(1, s, 0);
      txn w;
      // full-line burst, last beat trimmed to ks[c] bytes (packet tail)
      w = mk_wr(X, BPL - 1, 6, 1, 0);
      w.ws[BPL - 1] = (64'd1 << ks[c]) - 64'd1;
      hb_snap(); launch(w); wait_done(w); quiesce(); hb_expect($sformatf("N2.%0d tail of %0d bytes -> fill", c, ks[c]), 1, 0);
      for (int b = 0; b < BPL; b++) rdw(X + 64 * b);
      // shorter than a line (L >= 128): one beat only
      if (BPL > 1) begin
        hb_snap(); wrw(A(2, s + NSET / 2, 0), 0, 0, 6, 1); quiesce(); hb_expect($sformatf("N2.%0d single full beat of a %0d-beat line -> fill", c, BPL), 1, 0);
        for (int b = 0; b < BPL; b++) rdw(A(2, s + NSET / 2, 0) + 64 * b);
      end
      quiesce();
    end
  endtask

  // ================================================================ N3: multi-beat line with one partial beat -> refill
  task automatic t_n3();
    for (int b = 0; b < BPL; b++) begin
      for (int hole_mode = 0; hole_mode < 2; hole_mode++) begin
        int s = S(40 + 5 * b + 17 * hole_mode);
        logic [31:0] X = A(1 + b + 4 * hole_mode, s, 0);      // distinct line per case (the sets may coincide at 16..32 sets)
        txn w = mk_wr(X, BPL - 1, 6, 1, 0);
        w.ws[b][(hole_mode == 0) ? 0 : 63] = 1'b0;
        hb_snap(); launch(w); wait_done(w); quiesce();
        hb_expect($sformatf("N3 beat %0d/%0d with a byte hole (%0d) -> refill", b, BPL, hole_mode), 1, 0);
        for (int i = 0; i < BPL; i++) rdw(X + 64 * i);
      end
    end
    quiesce();
  endtask

  // ================================================================ N4: 32 misses to different sets, HBM latency 200 -> >= N_MSHR-1 ARs outstanding, R in order
  task automatic t_n4();
    txn ts[$];
    longint unsigned t0, t1;
    // P4: >= N_MSHR-1 ARs outstanding; the 32 read misses reach at most 31 (N_MSHR > 32 sweep points), and the v3 write admission credit is N_WR = 16 partial write misses
    int n4_cap = OOO_EN ? 32 : N_ROB;                                 // v2: the request queue (N_ROB) limits the fills in flight
    int n4_need = ((N_MSHR < n4_cap) ? N_MSHR : n4_cap) - 1;
    int n4_need_wr = (OOO_EN ? ((N_MSHR < N_WR) ? N_MSHR : N_WR) : ((N_MSHR < n4_cap) ? N_MSHR : n4_cap)) - 1;
    int n4_waves = (N_MSHR >= 16) ? 1 : (16 + N_MSHR - 1) / N_MSHR;      // N_MSHR < 16: the 32 misses need more round trips
    hbm.rd_lat_min = 200; hbm.rd_lat_max = 200; cov_bp_sample();
    hbm.clr_max(); hb_snap(); t0 = cyc;
    for (int i = 0; i < 32; i++) ts.push_back(rd_nb(A(1 + i % 3, S(i * 3), 0)));
    wait_all(ts); t1 = cyc; quiesce();
    hb_expect("N4 32 read misses", 32, 0);
    $display("[%0t] N4: max HBM ARs outstanding %0d, 32 misses done in %0d cycles", $time, hbm.max_ar_out_seen, t1 - t0);
    if (hbm.max_ar_out_seen < n4_need) tb_err($sformatf("N4: only %0d ARs outstanding at the HBM (>= %0d expected with latency 200)", hbm.max_ar_out_seen, n4_need));
    if (hbm.max_ar_out_seen > N_MSHR) tb_err($sformatf("N4: %0d ARs outstanding > N_MSHR %0d", hbm.max_ar_out_seen, N_MSHR));
    if (t1 - t0 > n4_waves * (200 + 64 * BPL + 250)) tb_err($sformatf("N4: 32 misses took %0d cycles: the fills are serialized", t1 - t0));
    // 96 misses (more than N_MSHR): the outstanding count must stay <= N_MSHR, everything completes in order with the right data
    ts.delete(); hbm.clr_max(); hb_snap();
    for (int i = 0; i < 96; i++) ts.push_back(rd_nb(A(5 + i / NSET, S(i), 0)));    // distinct lines
    wait_all(ts); quiesce();
    hb_expect("N4 96 read misses", 96, 0);
    if (hbm.max_ar_out_seen > N_MSHR) tb_err($sformatf("N4: %0d ARs outstanding > N_MSHR %0d", hbm.max_ar_out_seen, N_MSHR));
    // writes (partial: fill needed) the same way
    ts.delete(); hbm.clr_max(); hb_snap();
    for (int i = 0; i < 32; i++) ts.push_back(wr_nb(A(40 + (i * 3 + 1) / NSET, S(i * 3 + 1), 0), 0, 6, 1, 3));     // 32 distinct lines
    wait_all(ts); quiesce();
    hb_expect("N4 32 partial write misses", 32, 0);
    if (hbm.max_ar_out_seen < n4_need_wr) tb_err($sformatf("N4: write misses: only %0d ARs outstanding (>= %0d expected)", hbm.max_ar_out_seen, n4_need_wr));
    for (int i = 0; i < 32; i++) rdw(A(40 + (i * 3 + 1) / NSET, S(i * 3 + 1), 0));
  endtask

  // ================================================================ N5: miss then hits: order and wait
  // v3: a hit of ANOTHER id completes before the older miss (F1); a hit of the miss's own id waits for it (F2).
  // v2 / OOO_EN=0: every hit waits (global order). The ids are explicit so that both statements are exact.
  task automatic t_n5();
    txn m, hs[$];
    for (int i = 0; i < 8; i++) rdw(A(1, S(10 + i), 0));
    quiesce();
    hbm.rd_lat_min = 200; hbm.rd_lat_max = 200;
    hb_snap();
    m = rd_nb(A(2, S(100), 0), 0, 6, 1, 1);
    for (int i = 0; i < 8; i++) hs.push_back(rd_nb(A(1, S(10 + i), 0), 0, 6, 1, OOO_EN ? 2 + (i % (IDN - 2)) : -1));   // OOO: ids other than the miss's
    wait_all(hs); wait_done(m); quiesce();
    hb_expect("N5 one miss, 8 hits", 1, 0);
    if (OOO_EN) foreach (hs[i]) begin if (hs[i].t_done >= m.t_done) tb_err($sformatf("N5: hit %0d of another id (cyc %0d) did not complete before the older miss (cyc %0d)", i, hs[i].t_done, m.t_done)); end
    else        foreach (hs[i]) begin if (hs[i].t_done < m.t_done) tb_err($sformatf("N5: hit %0d answered (cyc %0d) before the older miss (cyc %0d)", i, hs[i].t_done, m.t_done)); end
    if (m.t_done - m.t_sub < 200) tb_err($sformatf("N5: the miss was answered after %0d cycles (< latency 200)", m.t_done - m.t_sub));
    // hits, miss, hits: the hits of the miss's id (1) wait for it in both versions
    hs.delete();
    for (int i = 0; i < 4; i++) hs.push_back(rd_nb(A(1, S(10 + i), 0), 0, 6, 1, 1));
    m = rd_nb(A(3, S(101), 0), 0, 6, 1, 1);
    for (int i = 4; i < 8; i++) hs.push_back(rd_nb(A(1, S(10 + i), 0), 0, 6, 1, 1));
    wait_all(hs); wait_done(m); quiesce();
    for (int i = 4; i < 8; i++) if (hs[i].t_done < m.t_done) tb_err($sformatf("N5b: hit %0d of the miss's id overtook the miss", i));
    // N5c (OOO): the same hits with other ids pass the miss
    if (OOO_EN) begin
      hs.delete();
      m = rd_nb(A(4, S(102), 0), 0, 6, 1, 1);
      for (int i = 4; i < 8; i++) hs.push_back(rd_nb(A(1, S(10 + i), 0), 0, 6, 1, 2));
      wait_all(hs); wait_done(m); quiesce();
      foreach (hs[i]) if (hs[i].t_done >= m.t_done) tb_err($sformatf("N5c: hit %0d of another id did not pass the miss", i));
    end
  endtask

  // ================================================================ N6: same set X then Z: the write-back carries X's data
  task automatic t_n6();
    for (int v = 0; v < 3; v++) begin
      int s = S(30 + 13 * v);
      logic [31:0] X = A(1, s, 0);
      txn w, r[$];
      hbm.rd_lat_min = 200; hbm.rd_lat_max = 200;
      hb_snap();
      // X: partial write miss (fill 200 cycles), then WAYS reads of other tags of the same set submitted while X's fill is pending:
      // the last one evicts X (victim with its fill in flight)
      w = (v == 2 && BPL > 1) ? mk_wr(X, BPL - 1, 6, 1, 1) : mk_wr(X + 64 * (v % BPL), 0, 6, 1, 3);
      launch(w);
      repeat (20) @(posedge clk);
      if (w.done) tb_err("N6: precondition: the write miss was already answered (fill pending expected)");
      for (int k = 0; k < WAYS; k++) r.push_back(rd_nb(A(2 + k, s, 0)));
      wait_done(w); wait_all(r); quiesce();
      hb_expect($sformatf("N6.%0d X write miss then WAYS reads of the same set", v), 1 + WAYS, 1);
      chk_hbm_line($sformatf("N6.%0d write-back carries X data (fill merged with the write)", v), X);
      // X again: miss, fetched from HBM; data must be the merged line
      rdw(X + 64 * (v % BPL)); quiesce();
    end
  endtask

  // ================================================================ N7: dirty X evicted then re-read: AR(X) only after B(write-back X), B delayed 500
  task automatic t_n7();
    int s = S(55);
    logic [31:0] X = A(1, s, 0), Z = A(2, s, 0);
    txn r1, r2, rz[$];
    int a_idx = -1, w_idx = -1, b_idx = -1;
    wrw(X, 3); quiesce();                       // X dirty
    hbm.b_dly_min = 500; hbm.b_dly_max = 500; cov_bp_sample();
    hb_snap();
    for (int k = 0; k < WAYS; k++) rz.push_back(rd_nb(A(2 + k, s, 0)));   // the last of WAYS new tags evicts X (write-back, B after 500 cycles)
    r2 = rd_nb(X);                              // then X is read again
    wait_all(rz); wait_done(r2); quiesce();
    hb_expect("N7 evict dirty X, re-read X", WAYS + 1, 1);
    // order at the HBM: the AR of X (second AR, after the snapshot) follows the B of the write-back of X
    for (int i = snap_arlog; i < hbm.ar_log.size(); i++) if (line_of(hbm.ar_log[i].addr) == X) a_idx = i;
    for (int i = snap_awlog; i < hbm.aw_log.size(); i++) if (line_of(hbm.aw_log[i].addr) == X) w_idx = i;
    for (int i = snap_blog;  i < hbm.b_log.size();  i++) if (line_of(hbm.b_log[i].addr) == X) b_idx = i;
    if (a_idx < 0 || w_idx < 0 || b_idx < 0) tb_err($sformatf("N7: missing HBM events (AR(X) %0d, AW(X) %0d, B(X) %0d)", a_idx, w_idx, b_idx));
    else begin
      if (hbm.ar_log[a_idx].cyc <= hbm.b_log[b_idx].cyc) tb_err($sformatf("N7: AR(X) at cycle %0d is not after B(write-back X) at cycle %0d", hbm.ar_log[a_idx].cyc, hbm.b_log[b_idx].cyc));
      if (hbm.b_log[b_idx].cyc - hbm.aw_log[w_idx].cyc < 400) tb_err("N7: the B delay of 500 was not applied");
      $display("[%0t] N7: AW(X) cyc %0d, B(X) cyc %0d, AR(X) cyc %0d", $time, hbm.aw_log[w_idx].cyc, hbm.b_log[b_idx].cyc, hbm.ar_log[a_idx].cyc);
    end
    // more: ping-pong X / Z between two sets with slow B, data checked each time
    for (int k = 0; k < 6; k++) begin
      wrw(X + 64 * (k % BPL), 1); evict_set(s, 2); rdw(X + 64 * (k % BPL));
    end
    quiesce();
  endtask

  // ================================================================ N8: read of a write miss waiting for its fill returns merged data
  task automatic t_n8();
    for (int v = 0; v < 3; v++) begin
      int s = S(60 + 7 * v);
      logic [31:0] X = A(1, s, 0);
      int bi = (v == 0) ? 0 : BPL - 1;
      txn w, ra, rb, rc;
      hbm.rd_lat_min = 200; hbm.rd_lat_max = 200;
      hb_snap();
      w = mk_wr(X + 64 * bi, 0, 6, 1, (v == 2) ? 2 : 3);
      launch(w);
      repeat (20) @(posedge clk);
      if (w.done) tb_err("N8: precondition: the write miss was already answered (fill pending expected)");
      ra = rd_nb(X + 64 * bi);                      // same beat as the write
      rb = rd_nb(X);                                // other beat (L >= 128) / same beat
      rc = rd_line_nb(X);                           // whole line
      wait_done(w); wait_done(ra); wait_done(rb); wait_done(rc); quiesce();
      hb_expect($sformatf("N8.%0d write miss + reads of the pending line", v), 1, 0);
    end
  endtask

  // ================================================================ N9: invalidation with 32 misses in flight
  task automatic t_n9();
    int sb = S(8), c, M = (NSET < 32) ? NSET : 32;           // M sets filled with dirty lines
    int tmax = WAYS + 1 + 31 / NSET;                         // highest tag of the miss stream
    txn ts[$], w;
    longint unsigned done_cyc, aw_at_done; int inflight_at_start;
    logic [31:0] ist = AR(1, 0, 0), ien = AR(tmax, NSET - 1, 0);     // raw pages of tags 1..tmax: every line used below
    // M sets x WAYS dirty lines (tags 1..WAYS, tag 1 the LRU line): full-line writes, no fills
    for (int t = 1; t <= WAYS; t++) for (int i = 0; i < M; i++) begin w = wr_line_nb(A(t, sb + i, 0), 0); ts.push_back(w); end
    wait_all(ts); quiesce(); ts.delete();
    hbm.rd_lat_min = 200; hbm.rd_lat_max = 200; hbm.b_dly_min = 60; hbm.b_dly_max = 60; cov_bp_sample();
    hb_snap();
    // 32 misses: set sb + k % NSET, new tag WAYS+1+k/NSET: each evicts a dirty line (write-back + fill)
    for (int k = 0; k < 32; k++) ts.push_back(rd_nb(A(WAYS + 1 + k / NSET, sb + k % NSET, 0)));
    // the fills wait behind the first write-back (sequence number 0 is also the "never written back" value of the set entries):
    // invalidate when a good part of the misses is in flight
    begin int w = 0; while (hbm.ar_out < ((N_MSHR < 12) ? N_MSHR : 12) && w < 800) begin @(posedge clk); w++; end end
    inflight_at_start = hbm.ar_out + hbm.aw_pend;
    if (inflight_at_start < ((N_MSHR < 8) ? N_MSHR : 8)) tb_err($sformatf("N9: precondition: only %0d HBM transactions in flight at the invalidation", inflight_at_start));
    invalidate(ist, ien, c);
    done_cyc = cyc; aw_at_done = hbm.n_aw;
    if (hbm.ar_out != 0 || hbm.aw_pend != 0 || hbm.rdq.size() != 0 || hbm.bq.size() != 0)
      tb_err($sformatf("N9: invalid_done with HBM work outstanding (AR %0d, writes not acknowledged %0d)", hbm.ar_out, hbm.aw_pend));
    $display("[%0t] N9: invalidation done after %0d cycles with %0d HBM transactions in flight at the start; AW so far %0d", $time, c, inflight_at_start, aw_at_done - snap_aw);
    wait_all(ts); quiesce();
    // no write-back of an invalidated line after the done
    for (int i = snap_awlog; i < hbm.aw_log.size(); i++)
      if (hbm.aw_log[i].cyc > done_cyc && hbm.aw_log[i].addr >= ist && hbm.aw_log[i].addr <= ien + L - 1)
        tb_err($sformatf("N9: AW of an invalidated line %h after the invalidation (cycle %0d > %0d)", hbm.aw_log[i].addr, hbm.aw_log[i].cyc, done_cyc));
    // re-read the invalidated lines: the content is the HBM content (written back before the invalidation, or dropped)
    for (int t = 1; t <= WAYS; t++) for (int i = 0; i < M; i++) rdw(A(t, sb + i, 0));
    quiesce();
    // second round on the now clean lines: WAYS new lines per set evict everything: nothing may be written back (dropped lines are gone)
    hb_snap();
    for (int i = 0; i < M; i++) for (int k = 0; k < WAYS; k++) rdw(A(WAYS + 8 + k, sb + i, 0));
    quiesce();
    hb_expect("N9 evicting the re-read invalidated lines", M * WAYS, 0);
    // part B: dirty lines, then the invalidation starts and 32 reads are submitted right behind it: they are held until the
    // flush is done, so the dirty lines are dropped (no AW at all), the fills come from HBM, the old data is gone
    begin
      int sb2 = S(8 + 48);
      ts.delete();
      hbm.rd_lat_min = 20; hbm.rd_lat_max = 20; hbm.b_dly_min = 2; hbm.b_dly_max = 2;
      for (int i = 0; i < M; i++) ts.push_back(wr_line_nb(A(1, sb2 + i, 0), 0));
      wait_all(ts); ts.delete(); quiesce();
      hb_snap();
      invalid_address_start <= AR(1, 0, 0); invalid_address_end <= AR(1, NSET - 1, 0); invalid_valid <= 1;
      repeat (3) @(posedge clk);
      for (int k = 0; k < 32; k++) ts.push_back(rd_nb(A(2 + k / NSET, sb2 + k % NSET, 0)));
      do @(posedge clk); while (!invalid_done);
      invalid_valid <= 0; ref_drop_range(AR(1, 0, 0), AR(1, NSET - 1, 0));
      wait_all(ts); quiesce();
      hb_expect("N9b reads held behind the invalidation: dirty lines dropped", 32, 0);
      for (int i = 0; i < M; i++) rdw(A(1, sb2 + i, 0));        // the dropped lines read back as the HBM content
      quiesce();
    end
  endtask

  // ================================================================ N10: write then immediate read of the same word
  task automatic t_n10();
    // (a) write, B, read in the next cycle, on words of a few lines (hit and miss mix)
    for (int i = 0; i < 160; i++) begin
      logic [31:0] a = A($urandom_range(WAYS + 2), S(200 + $urandom_range(3)), 64 * $urandom_range(BPL - 1));
      txn w = wr_nb(a, 0, 6, 1, $urandom_range(3)), r;
      wait_done(w);
      r = rd_nb(a); wait_done(r);
    end
    // (b) race: the read and the write of the same word are submitted without ordering: the word is the old or the new one, never mixed
    for (int i = 0; i < 120; i++) begin
      logic [31:0] a = A($urandom_range(WAYS + 1), S(210 + $urandom_range(1)), 64 * $urandom_range(BPL - 1));
      txn w = mk_wr(a, 0, 6, 1, 0), r = mk_rd(a, 0, 6, 1);
      race_pair(w, r, $urandom_range(1));
      wait_done(w); wait_done(r);
      if ((i % 8) == 7) quiesce(4);
    end
    // (c) back to back write-read-write-read chains on one word with no waiting inside the chain: only the final state is checked
    for (int i = 0; i < 40; i++) begin
      logic [31:0] a = A(1, S(220), 0);
      txn w1 = wr_nb(a, 0, 6, 1, 1), w2 = wr_nb(a, 0, 6, 1, 1);
      wait_done(w1); wait_done(w2);
      rdw(a);
    end
    quiesce();
  endtask

  // ================================================================ N11: splitter: len 0..255, line crossings, narrow, FIXED, WRAP
  int n11_cases = 0;
  task automatic n11_case(logic [31:0] a, int len, int size, int burst);
    txn w, r, ts[$];
    longint unsigned klo = 64'hFFFF_FFFF_FFFF_FFFF, khi = 0;
    w = mk_wr(a, len, size, burst, $urandom_range(2));
    launch(w);
    foreach (w.baddr[i]) begin
      if (lkey(w.baddr[i]) < klo) klo = lkey(w.baddr[i]);
      if (lkey(w.baddr[i]) > khi) khi = lkey(w.baddr[i]);
    end
    wait_done(w);
    r = rd_nb(a, len, size, burst); wait_done(r);
    // independent read-back of every touched word with single-beat reads
    for (longint unsigned k = klo; k <= khi; k++) begin
      ts.push_back(rd_nb(32'(k << 6)));
      if (ts.size() >= 16) begin wait_all(ts); ts.delete(); end
    end
    wait_all(ts);
    n11_cases++;
  endtask
  task automatic t_n11();
    int bases [4] = '{32'h0001_0000, 32'h0003_8000, 32'h0010_4000, 32'h0020_0000};
    int lens6 [12] = '{0, 1, 2, BPL - 1, BPL, BPL + 1, 2 * BPL - 1, 7, 15, 16, 31, 63};
    int offs [4] = '{0, 64, 17, 63};
    int bi = 0;
    // INCR, full size: lengths around the line size, aligned / beat-aligned / unaligned starts
    foreach (lens6[li]) begin
      foreach (offs[oi]) begin
        int len = lens6[li]; int off = offs[oi];
        if (len == 63 && off != 0) off = 0;
        if (len < 0) len = 0;
        n11_case(32'(bases[bi % 4]) + 32'(4096 * (li % 3)) + 32'(off), len, 6, 1); bi++;
      end
    end
    // narrow INCR (start offsets aligned and unaligned; the burst stays inside 4 KB)
    for (int sz = 0; sz < 6; sz++) begin
      int ln [6] = '{0, 1, 3, 7, 15, 255};
      foreach (ln[i]) begin
        for (int u = 0; u < 2; u++) begin
          int len = ln[i], off = $urandom_range(63), maxl;
          if (u == 1) off = (off >> sz) << sz;
          maxl = (4096 - ((off >> sz) << sz)) / (1 << sz) - 1;
          if (len > maxl) len = maxl;
          n11_case(32'(bases[bi % 4]) + 32'(8192 + 4096 * u) + 32'(off), len, sz, 1); bi++;
        end
      end
    end
    // FIXED
    for (int sz = 0; sz < 7; sz += (sz < 2) ? 2 : 2) begin
      int ln [4] = '{0, 1, 3, 15};
      foreach (ln[i]) begin n11_case(32'(bases[bi % 4]) + 32'(16384) + 32'($urandom_range(255)), ln[i], sz, 0); bi++; end
    end
    n11_case(32'(bases[0]) + 32'(16384) + 32'd5, 3, 5, 0);
    n11_case(32'(bases[1]) + 32'(16384) + 32'd64, 7, 6, 0);
    // WRAP: sizes 0..6, 2 / 4 / 8 / 16 beats, start inside the region
    for (int sz = 0; sz < 7; sz++) begin
      int ln [4] = '{1, 3, 7, 15};
      foreach (ln[i]) begin
        int wl = (ln[i] + 1) << sz;
        int st = $urandom_range(ln[i]) << sz;
        n11_case(32'(bases[bi % 4]) + 32'(20480) + 32'(wl * 2) + 32'(st), ln[i], sz, 2); bi++;
        n11_case(32'(bases[bi % 4]) + 32'(24576) + 32'(wl) + 32'(((ln[i] << sz)) & (wl - 1)), ln[i], sz, 2); bi++;   // start at the last beat of the region
      end
    end
    // longest burst: 256 beats of 64 B from a 16 KB aligned address (crosses 4 KB boundaries: not AXI legal, the splitter must still split correctly)
    n11_case(32'h0040_0000, 255, 6, 1);
    // 4 KB legal maximum for size 4: len 255
    n11_case(32'h0041_0000, 255, 4, 1);
    // back-to-back bursts of different kinds without waiting (pipelined), then check
    begin
      txn ws[$], rs[$];
      for (int i = 0; i < 12; i++) begin
        logic [31:0] a = 32'h0050_0000 + 32'(i * 2048);
        int len = $urandom_range(BPL * 3);
        ws.push_back(wr_nb(a, len, 6, 1, $urandom_range(2)));
      end
      wait_all(ws);
      for (int i = 0; i < 12; i++) rs.push_back(rd_nb(ws[i].addr, ws[i].len, 6, 1));
      wait_all(rs);
    end
    quiesce();
    $display("[%0t] N11: %0d burst cases written and verified", $time, n11_cases);
  endtask

  // ================================================================ random traffic engine (N12, N17)
  // K owner threads each own pages (4 KB): tags 0..3 x 8 pages = the whole 32 KB way (pages with the same index but other tags
  // conflict in the cache and belong to different owners); read-only readers pipeline reads over tags 4..7 (conflicting sets).
  localparam int K_OWN = 16;
  bit touched [longint unsigned];
  longint unsigned rnd_ops = 0;
  process p_thr[$];

  function automatic logic [31:0] page_base(int t, int pi);
    return 32'(t) * 32'd32768 + 32'(pi) * 32'd4096;
  endfunction

  task automatic rnd_burst(input logic [31:0] pbase, output logic [31:0] addr, output int len, output int size, output int burst);
    int r, nb, off, maxl, pk, wl;
    r = $urandom_range(99);
    size = (r < 70) ? 6 : $urandom_range(5);
    nb = 1 << size;
    r = $urandom_range(99);
    burst = (r < 70) ? 1 : (r < 85) ? 2 : 0;
    if (burst == 0) begin
      len = $urandom_range(7); off = $urandom_range(4095); addr = pbase + 32'(off);
    end else if (burst == 2) begin
      len = (1 << ($urandom_range(3) + 1)) - 1;
      off = $urandom_range(4096 / nb - 1) * nb; addr = pbase + 32'(off);
    end else begin
      off = $urandom_range(4095);
      if ($urandom_range(1)) off = (off >> size) << size;
      maxl = (4096 - ((off >> size) << size)) / nb - 1;
      pk = $urandom_range(99);
      len = (pk < 60) ? $urandom_range(3) : (pk < 90) ? $urandom_range(15) : $urandom_range(63);
      if (len > maxl) len = maxl;
      addr = pbase + 32'(off);
    end
  endtask

  task automatic owner_thread(int o, int nops);
    logic [31:0] pages [$];
    for (int t = 0; t < 4; t++) for (int pi = 0; pi < 8; pi++) if (((5 * t + pi) % K_OWN) == o) pages.push_back(page_base(t, pi));
    if (pages.size() == 0) return;
    for (int k = 0; k < nops; k++) begin
      logic [31:0] pb = pages[$urandom_range(pages.size() - 1)];
      int op = $urandom_range(99);
      logic [31:0] addr; int len, size, burst;
      txn t, g[$];
      touched[pb] = 1;
      if (op < 35) begin
        rnd_burst(pb, addr, len, size, burst);
        t = wr_nb(addr, len, size, burst, $urandom_range(3), -1, $urandom_range(2), $urandom_range(1) * $urandom_range(8));
        t.wgap = ($urandom_range(3) == 0) ? 30 : 0;
        wait_done(t);
      end else if (op < 70) begin
        rnd_burst(pb, addr, len, size, burst);
        t = rd_nb(addr, len, size, burst, -1, $urandom_range(2));
        wait_done(t);
      end else if (op < 85) begin
        int n = $urandom_range(2, 5);
        for (int i = 0; i < n; i++) begin
          rnd_burst(pb, addr, len, size, burst);
          g.push_back(wr_nb(addr, len, size, burst, $urandom_range(3)));
        end
        wait_all(g);
        begin
          int n0 = g.size();
          for (int i = 0; i < n0; i++) begin txn r = rd_nb(g[i].addr, g[i].len, g[i].size, g[i].burst); g.push_back(r); end
        end
        wait_all(g);
      end else begin
        int n = $urandom_range(2, 6);
        for (int i = 0; i < n; i++) begin
          rnd_burst(pb, addr, len, size, burst);
          g.push_back(rd_nb(addr, len, size, burst));
        end
        wait_all(g);
      end
      rnd_ops++;
    end
  endtask

  task automatic ro_thread(int nops, int maxout);
    txn out[$];
    for (int k = 0; k < nops; k++) begin
      logic [31:0] pb = page_base(4 + $urandom_range(3), $urandom_range(7));
      logic [31:0] addr; int len, size, burst;
      rnd_burst(pb, addr, len, size, burst);
      while (1) begin
        int j = 0;
        while (j < out.size()) if (out[j].done) out.delete(j); else j++;
        if (out.size() < maxout) break;
        @(posedge clk);
      end
      out.push_back(rd_nb(addr, len, size, burst));
      rnd_ops++;
    end
    wait_all(out);
  endtask

  // runs the engine to completion: K_OWN owner threads, 2 read-only readers
  task automatic rnd_traffic(int nops_per_owner, int nro);
    process pp[$];
    int fin = 0;
    for (int o = 0; o < K_OWN; o++) begin
      automatic int oo = o;
      fork begin pp.push_back(process::self()); owner_thread(oo, nops_per_owner); fin++; end join_none
    end
    for (int q = 0; q < 2; q++) fork begin pp.push_back(process::self()); ro_thread(nro, 6 + 10 * q); fin++; end join_none
    wait (fin == K_OWN + 2);
  endtask

  // after the traffic: read back every touched page (4 KB) in bursts of 16 beats
  task automatic rnd_sweep();
    txn ts[$]; longint unsigned k;
    quiesce();
    if (touched.first(k)) do begin
      for (int q = 0; q < 4; q++) ts.push_back(rd_nb(32'(k) + 32'(q * 1024), 15, 6, 1));
      if (ts.size() >= 16) begin wait_all(ts); ts.delete(); end
    end while (touched.next(k));
    wait_all(ts); quiesce();
  endtask

  task automatic cfg_random(int round);
    int lc = $urandom_range(3);
    int pcts [3] = '{100, 60, 25};
    case (lc)
      0: begin hbm.rd_lat_min = 2;  hbm.rd_lat_max = 4;   end
      1: begin hbm.rd_lat_min = 20; hbm.rd_lat_max = 60;  end
      2: begin hbm.rd_lat_min = 200; hbm.rd_lat_max = 200; end
      default: begin hbm.rd_lat_min = 5; hbm.rd_lat_max = 120; end
    endcase
    hbm.ar_rdy_pct = pcts[$urandom_range(2)]; hbm.aw_rdy_pct = pcts[$urandom_range(2)]; hbm.w_rdy_pct = pcts[$urandom_range(1)];
    hbm.r_pct = (round % 2) ? 100 : 30 + $urandom_range(60);
    case ($urandom_range(2))
      0: begin hbm.b_dly_min = 2;   hbm.b_dly_max = 4;   end
      1: begin hbm.b_dly_min = 5;   hbm.b_dly_max = 80;  end
      default: begin hbm.b_dly_min = 300; hbm.b_dly_max = 500; end
    endcase
    hbm.b_pct = (round % 3) ? 100 : 60;
    hbm.w_needs_aw = $urandom_range(1);
    r_mode = $urandom_range(2); b_mode = $urandom_range(2); r_pct = 25 + $urandom_range(65); b_pct = 25 + $urandom_range(65);
    vgap_pct = (round % 3 == 0) ? 0 : (round % 3 == 1) ? 20 : 50;
    $display("[%0t] rnd cfg round %0d: lat %0d..%0d arR/awR/wR %0d/%0d/%0d r_pct %0d b_dly %0d..%0d b_pct %0d w_needs_aw %0d client r_mode %0d/%0d%% b_mode %0d/%0d%% vgap %0d%%",
             $time, round, hbm.rd_lat_min, hbm.rd_lat_max, hbm.ar_rdy_pct, hbm.aw_rdy_pct, hbm.w_rdy_pct, hbm.r_pct, hbm.b_dly_min, hbm.b_dly_max, hbm.b_pct, hbm.w_needs_aw, r_mode, r_pct, b_mode, b_pct, vgap_pct);
    cov_bp_sample();
  endtask

  // ================================================================ N12: random ready on client R/B and HBM AR/AW/W, random latencies
  task automatic t_n12();
    int nops = 30, rounds = 5;
    void'($value$plusargs("nops=%d", nops)); void'($value$plusargs("rounds=%d", rounds));
    for (int rd = 0; rd < rounds; rd++) begin
      cfg_random(rd);
      rnd_traffic(nops, nops * 3);
      r_mode = 0; b_mode = 0; vgap_pct = 0;
      rnd_sweep();
    end
    $display("[%0t] N12: %0d operations, %0d reads beats, %0d B responses", $time, rnd_ops, n_r_beats, n_b_resp);
  endtask

  // ================================================================ N13: saturated AR + AW: no starvation
  longint unsigned n13_rd = 0, n13_wr = 0;
  localparam int NRW = (NSET < 32) ? NSET / 2 : 16;     // resident read lines (sets 0..NRW-1) and write lines (sets NRW..2*NRW-1)
  task automatic t_n13();
    process pr, pw;
    int win = 4000;
    longint unsigned r0, b0, maxg_r = 0, maxg_b = 0, lr, lb, t_end;
    int run = 0, maxrun = 0; bit last_w = 0; longint unsigned n_s2 = 0, n_s2w = 0;
    // resident lines: 16 read lines and 16 write lines
    for (int i = 0; i < NRW; i++) begin rdw(A(0, i, 0)); wrw(A(0, NRW + i, 0), 3); end
    quiesce();
    fork begin pr = process::self(); forever begin
      if (arq_c.size() < 6) begin void'(rd_nb(A(0, $urandom_range(NRW - 1), 64 * $urandom_range(BPL - 1)), 0, 6, 1)); end else @(posedge clk);
    end end join_none
    fork begin pw = process::self(); forever begin
      if (awq_c.size() < 6) begin void'(wr_nb(A(0, NRW + $urandom_range(NRW - 1), 64 * $urandom_range(BPL - 1)), 0, 6, 1, 0)); end else @(posedge clk);
    end end join_none
    r0 = n_r_beats; b0 = n_b_resp; lr = cyc; lb = cyc; t_end = cyc + win;
    while (cyc < t_end) begin
      @(posedge clk);
`ifndef NO_PROBES
      if (`CFI.s2_v_q) begin
        n_s2++; if (`CFI.s2_q.is_wr) n_s2w++;
        if (`CFI.s2_q.is_wr == last_w) run++; else begin run = 1; last_w = `CFI.s2_q.is_wr; end
        if (run > maxrun) maxrun = run;
      end
`endif
    end
    pr.kill(); pw.kill();
    n13_rd = n_r_beats - r0; n13_wr = n_b_resp - b0;
    quiesce(200);
    $display("[%0t] N13: in %0d cycles %0d R beats, %0d B; lookups %0d (%0d writes), longest same-direction run %0d", $time, win, n13_rd, n13_wr, n_s2, n_s2w, maxrun);
    if (n13_rd * 100 < (n13_rd + n13_wr) * 30) tb_err($sformatf("N13: reads starved (%0d of %0d completions)", n13_rd, n13_rd + n13_wr));
    if (n13_wr * 100 < (n13_rd + n13_wr) * 30) tb_err($sformatf("N13: writes starved (%0d of %0d completions)", n13_wr, n13_rd + n13_wr));
`ifndef NO_PROBES
    if (maxrun > 4) tb_err($sformatf("N13: %0d consecutive lookups of the same direction while both queues are saturated", maxrun));
`endif
    if (n13_rd + n13_wr < 200) tb_err("N13: too few completions in the window");
  endtask

  // ================================================================ N14: stale tags across reset
  task automatic t_n14();
    int sets [5];
    logic [31:0] addrs [$];
    sets = '{0, 1, NSET / 2, NSET - 2, NSET - 1};
    // warm the cache with dirty lines first, then reset: nothing may be written back or served afterwards
    for (int i = 0; i < 8; i++) wrw(A(1, S(3 * i + 2), 0), 3);
    quiesce();
`ifndef NO_PROBES
    foreach (sets[i]) poke_stale(sets[i]);
`endif
    hb_snap();
    do_reset_raw(5);
    foreach (sets[i]) rdw(A(6, sets[i], 0));
    for (int i = 0; i < 8; i++) rdw(A(1, S(3 * i + 2), 0));    // the dirty lines of before the reset are gone: HBM content is returned
    quiesce();
    hb_expect("N14 reads after the reset: no stale hit, no write-back", 5 + 8, 0);
    // reset again in the middle of the reset walk (tag RAM initialization), with the stale entries re-planted
`ifndef NO_PROBES
    foreach (sets[i]) poke_stale(sets[i]);
`endif
    do_reset_raw(2);
    stop_clients();
    repeat (NSET / 3) @(posedge clk);
    do_reset_raw(1);
    hb_snap();
    foreach (sets[i]) rdw(A(6, sets[i], 0));
    quiesce();
    hb_expect("N14 reset during the reset walk", 5, 0);
  endtask

  // ================================================================ N15: ROB / credit exhaustion
  task automatic t_n15();
    txn ts[$];
    int st0;
    // (a) hits with the client R channel blocked: R FIFO, ROB and the splitter fill, the AR input stalls; then everything completes in order
    for (int i = 0; i < 40; i++) rdw(A(0, i, 0));
    quiesce(); clr_probe_max();
    r_mode = 3; cov_bp_sample(); st0 = ar_stall_cyc;
    for (int i = 0; i < 200; i++) ts.push_back(rd_nb(A(0, i % 40, 64 * (i % BPL)), 0, 6, 1));
    repeat (800) @(posedge clk);
    $display("[%0t] N15a: AR input stalled %0d cycles, max rob_cnt %0d", $time, ar_stall_cyc - st0, max_rob);
    if (ar_stall_cyc - st0 < 100) tb_err("N15a: the AR input was never back-pressured with R blocked and 200 reads queued");
    r_mode = 0; wait_all(ts); ts.delete(); quiesce();
    // (b) misses beyond N_MSHR with HBM latency 200: fills in flight bounded
    hbm.rd_lat_min = 200; hbm.rd_lat_max = 200; cov_bp_sample(); clr_probe_max(); hbm.clr_max();
    for (int i = 0; i < 100; i++) ts.push_back(rd_nb(A(3 + i / NSET, S(i), 0)));   // 100 distinct lines
    wait_all(ts); ts.delete(); quiesce();
    $display("[%0t] N15b: max fills_out %0d (HBM max AR outstanding %0d)", $time, max_fills, hbm.max_ar_out_seen);
    if (hbm.max_ar_out_seen > N_MSHR) tb_err("N15b: more than N_MSHR fills in flight");
`ifndef NO_PROBES
    // v2: exactly the limit. OOO: granted fills leave the S0 read credit (N_RD), so more than N_RD fills can be in flight: at least min(N_MSHR, N_RD), never more than N_MSHR
    if (OOO_EN ? (max_fills < LIM_FILL || max_fills > N_MSHR) : (max_fills != LIM_FILL)) tb_err($sformatf("N15b: fills_out reached %0d, expected %s%0d with 100 misses (N_MSHR %0d)", max_fills, OOO_EN ? "[min(N_MSHR, N_RD), N_MSHR] from " : "the limit ", LIM_FILL, N_MSHR));
`endif
    // (c) dirty victims with slow B: write-back credits exhausted
    hbm.rd_lat_min = 20; hbm.rd_lat_max = 20;
    // the sets 0..min(NSET,100)-1 are filled with WAYS dirty lines (tags 4..3+WAYS, tag 4 oldest); the 100 reads of new lines then each
    // evict a dirty line: round r = i / NSET evicts the tag 4+r line of set i % NSET
    for (int t = 0; t < WAYS; t++) for (int i = 0; i < ((NSET < 100) ? NSET : 100); i++) ts.push_back(wr_line_nb(A(4 + t, S(i), 0), 0));
    wait_all(ts); ts.delete(); quiesce();
    hbm.b_dly_min = 500; hbm.b_dly_max = 500; cov_bp_sample(); clr_probe_max(); hbm.clr_max();
    for (int i = 0; i < 100; i++) ts.push_back(rd_nb(A(4 + WAYS + i / NSET, S(i), 0)));
    wait_all(ts); ts.delete(); quiesce();
    $display("[%0t] N15c: max wb_out %0d (writes not acknowledged: max %0d)", $time, max_wbo, hbm.max_aw_pend_seen);
`ifndef NO_PROBES
    if (max_wbo != LIM_WB) tb_err($sformatf("N15c: wb_out reached %0d, expected the limit %0d with 100 dirty victims (N_MSHR %0d)", max_wbo, LIM_WB, N_MSHR));
`endif
    for (int i = 0; i < 100; i++) chk_hbm_line("N15c write-back data", A(4 + i / NSET, S(i), 0));
    // (d) writes with B blocked at the client: B FIFO / ROB fill
    hbm.b_dly_min = 2; hbm.b_dly_max = 2;
    b_mode = 3; st0 = aw_stall_cyc;
    for (int i = 0; i < 200; i++) ts.push_back(wr_nb(A(0, i % 40, 0), 0, 6, 1, 1));
    repeat (800) @(posedge clk);
    $display("[%0t] N15d: AW input stalled %0d cycles", $time, aw_stall_cyc - st0);
    if (aw_stall_cyc - st0 < 100) tb_err("N15d: the AW input was never back-pressured with B blocked and 200 writes queued");
    b_mode = 0; wait_all(ts); ts.delete(); quiesce();
    for (int i = 0; i < 40; i++) rdw(A(0, i, 0));
    quiesce();
  endtask

  // ================================================================ N16: W before AW, AW before W
  task automatic t_n16();
    txn ts[$], rs[$];
    for (int rnd = 0; rnd < 3; rnd++) begin
      hbm.w_needs_aw = (rnd == 1); hbm.rd_lat_min = (rnd == 2) ? 100 : 20; hbm.rd_lat_max = hbm.rd_lat_min;
      for (int i = 0; i < 60; i++) begin
        int mode = i % 4;
        int len = (mode == 3) ? $urandom_range(BPL * 3) : $urandom_range(BPL);
        logic [31:0] a = 32'h0008_0000 + 32'(i * 1024) + 32'($urandom_range(1) * 64 * $urandom_range(3));
        int adly = (mode == 1 || mode == 3) ? $urandom_range(40, 5) : 0;
        int wdly = (mode == 2) ? $urandom_range(40, 5) : 0;
        txn w = mk_wr(a, len, 6, 1, $urandom_range(3));
        w.adly = adly; w.wdly = wdly; w.wgap = (mode == 3) ? 25 : 0;
        launch(w); ts.push_back(w);
      end
      wait_all(ts);
      foreach (ts[i]) rs.push_back(rd_nb(ts[i].addr, ts[i].len, 6, 1));
      wait_all(rs); ts.delete(); rs.delete(); quiesce();
    end
    // long W-first: all W bursts first, AWs 150 cycles later (W FIFO full before the first AW)
    for (int i = 0; i < 20; i++) begin
      txn w = mk_wr(32'h0009_0000 + 32'(i * 256), $urandom_range(BPL - 1), 6, 1, 0);
      w.adly = (i == 0) ? 150 : 0;
      launch(w); ts.push_back(w);
    end
    wait_all(ts); foreach (ts[i]) rs.push_back(rd_nb(ts[i].addr, ts[i].len, 6, 1)); wait_all(rs); quiesce();
  endtask

  // ================================================================ N17: reset during traffic, then clean traffic
  task automatic t_n17();
    process pt;
    for (int k = 0; k < 4; k++) begin
      int run_cyc = 300 + $urandom_range(1500);
      cfg_random(k);
      p_thr.delete();
      fork begin pt = process::self(); rnd_traffic(60, 200); end join_none
      repeat (run_cyc) @(posedge clk);
      pt.kill();
      $display("[%0t] N17.%0d: reset after %0d cycles; outstanding AR %0d, writes %0d, client R %0d B %0d", $time, k, run_cyc, hbm.ar_out, hbm.aw_pend, rexp.size(), bexp.size());
      hbm_defaults();
      do_reset(1 + $urandom_range(6));
      touched.delete();
      repeat (NSET + 8) @(posedge clk);
      // clean traffic after the reset: the first reads of the old dirty region return the HBM content (the scoreboard compares)
      cfg_random(k + 1);
      rnd_traffic(25, 80);
      r_mode = 0; b_mode = 0; vgap_pct = 0;
      rnd_sweep();
      hbm_defaults();
    end
  endtask

  // ================================================================ N18: HBM error responses are ignored (RRESP/BRESP SLVERR from the HBM)
  task automatic t_n18();
    hbm.inj_err_pct = 25;
    for (int i = 0; i < 40; i++) begin rdw(A(1 + i % 3, S(i * 5), 0)); wrw(A(1 + i % 3, S(i * 5 + 1), 0), 3); end
    for (int i = 0; i < 40; i++) rdw(A(4 + i % 2, S(i * 5 + 1), 0));
    quiesce();
    hbm.inj_err_pct = 0;
    $display("[%0t] N18: %0d error responses injected, all transactions completed", $time, hbm.n_err_inj);
  endtask

  // ================================================================ N19: invalidation across a tag carry whose consecutive pages share a set (index-hash review m1)
  // P = {t, NSET-1}, P+1 = {t+1, 0} with t chosen so that both map to the same physical set (fold(t) ^ fold(t+1) == NSET-1; t = 2**(IB-1)-1 always works,
  // e.g. t = 0xFF at 512 sets). The flush walks P and P+1 in consecutive cycles: each page must clear only its own line (one way per tag, or the
  // single way) and the out-of-range lines P-1 and P+2 (other sets) must survive; the dropped dirty lines must not be written back.
  task automatic t_n19();
    int t = -1, c;
    for (int k = 1; k < (1 << 12); k++) begin
      if (set_of(AR(k, NSET - 1, 0)) == set_of(AR(k + 1, 0, 0))) begin t = k; break; end
    end
    if (t < 0) begin
      if (!cache_ss_pkg::CACHE_INDEX_HASH) $display("[%0t] N19: skipped (CACHE_INDEX_HASH = 0: consecutive pages never share a set)", $time);
      else tb_err("N19: no tag carry with a shared set found");
      return;
    end
    $display("[%0t] N19: pages {%0h,%0h} and {%0h,0} share set %0d", $time, t, NSET - 1, t + 1, set_of(AR(t, NSET - 1, 0)));
    for (int run = 0; run < 2; run++) begin
      logic [31:0] pm1 = AR(t, NSET - 2, 0), p0 = AR(t, NSET - 1, 0), p1 = AR(t + 1, 0, 0), p2 = AR(t + 1, 1, 0);
      txn w;
      int nin = 0;
      // the lines are dirty (full-line writes). One way: P and P+1 cannot both be resident (run 0: P, run 1: P+1); several ways: both
      // (P-1 and P+2 also share a set: with one way only one of them is resident, run 0: P-1, run 1: P+2)
      if (WAYS > 1 || run == 0) begin w = wr_line_nb(pm1, 0); wait_done(w); end
      if (WAYS > 1 || run == 0) begin w = wr_line_nb(p0, 0); wait_done(w); nin++; end
      if (WAYS > 1 || run == 1) begin w = wr_line_nb(p1, 0); wait_done(w); nin++; end
      if (WAYS > 1 || run == 1) begin w = wr_line_nb(p2, 0); wait_done(w); end
      quiesce();
      hb_snap();
      invalidate(p0, p1, c); quiesce();
      hb_expect($sformatf("N19.%0d invalidation of the two pages: dirty lines dropped, no write-back", run), 0, 0);
      hb_snap(); if (WAYS > 1 || run == 0) rdw(pm1); if (WAYS > 1 || run == 1) rdw(p2); quiesce();
      hb_expect($sformatf("N19.%0d out-of-range lines P-1 and P+2 still hit", run), 0, 0);
      hb_snap(); rdw(p0); rdw(p1); quiesce();
      hb_expect($sformatf("N19.%0d the two invalidated pages miss (%0d were resident)", run, nin), 2, 0);
      // reset between the runs (the cache state of run 0 must not matter)
      if (run == 0) begin do_reset_raw(4); wait_ready(); end
    end
  endtask

  // ================================================================ H1: index hash (uarch s17)
  // Pure function checks plus DUT conflict counts (no probes). HASH on: set = idx ^ fold(tag); off: set = idx.
  task automatic t_h1();
    bit seen [int]; int nd; logic [31:0] a0, a1; int cnt;
    localparam logic [31:0] PB = 32'h8010_0000;                 // packet buffers: PB + i * 2 KB, 128 of them
    // (1) bijection: all lines of one tag map to distinct sets, for a few tags
    foreach (seen[i]) seen.delete(i);
    for (int t = 0; t < 6; t++) begin
      int tg = (t < 4) ? t : $urandom_range((1 << TGB) - 1);
      seen.delete(); nd = 0;
      for (int ix = 0; ix < NSET; ix++) begin
        int st = set_of(AR(tg, ix, 0));
        if (st < 0 || st >= NSET) tb_err($sformatf("H1 set %0d out of range", st));
        else if (!seen.exists(st)) begin seen[st] = 1; nd++; end
      end
      if (nd != NSET) tb_err($sformatf("H1 bijection: tag %0d maps %0d lines to %0d sets", tg, NSET, nd));
      // A() inverse: A(tag, set) lands in `set`
      for (int k = 0; k < 16; k++) begin
        int st = $urandom_range(NSET - 1);
        if (set_of(A(tg, st, 0)) != st) tb_err($sformatf("H1 A(%0d,%0d) maps to set %0d", tg, st, set_of(A(tg, st, 0))));
      end
    end
    // (2) the 128 packet buffers (first line of each): hash on -> at most WAYS buffers per set (the whole run fits); off -> 16/WAYS sets
    begin
      int occ [int]; int mx = 0;
      occ.delete(); nd = 0;
      for (int i = 0; i < 128; i++) begin
        int st = set_of(PB + 32'(i * 2048));
        if (!occ.exists(st)) begin occ[st] = 0; nd++; end
        occ[st]++; if (occ[st] > mx) mx = occ[st];
      end
      if (cache_ss_pkg::CACHE_INDEX_HASH) begin
        if (mx > WAYS) tb_err($sformatf("H1 hash on: %0d of the 128 buffers share one set (> WAYS %0d)", mx, WAYS));
      end else begin
        if (nd != 16 / WAYS) tb_err($sformatf("H1 hash off: 128 buffers use %0d sets (exp %0d)", nd, 16 / WAYS));
      end
    end
    // (3) DUT: buffers 0 and 16 (2 KB * 16 = 32 KB apart, other tag): read b0, b16, b0 -> hash on: 2 fills (no conflict), off: 3 fills
    a0 = PB; a1 = PB + 32'd32768;
    hb_snap(); rdw(a0); rdw(a1); rdw(a0); quiesce();
    cnt = (cache_ss_pkg::CACHE_INDEX_HASH || WAYS > 1) ? 2 : 3;
    hb_expect("H1 buffers 32 KB apart: conflict only without the hash and with one way", cnt, 0);
    // (4) all 128 buffers read twice: hash on -> second pass all hits (128 fills in total); off -> only 16 sets, mostly misses
    hb_snap();
    for (int i = 0; i < 128; i++) rdw(PB + 32'(i * 2048) + 32'(L));
    for (int i = 0; i < 128; i++) rdw(PB + 32'(i * 2048) + 32'(L));
    quiesce();
    if (cache_ss_pkg::CACHE_INDEX_HASH) hb_expect("H1 128 buffers, second pass hits", 128, 0);
    else if (hbm.n_ar - snap_ar <= 128) tb_err("H1 hash off: expected conflict misses among the 128 buffers");
  endtask

  // ================================================================ H2: data integrity over many tags (random lines, all sets), scoreboard checks every beat
  task automatic t_h2();
    logic [31:0] seen_a [$];
    localparam logic [31:0] PB = 32'h8010_0000;
    for (int i = 0; i < 2500; i++) begin
      logic [31:0] a = PB + 32'($urandom_range(512 * 1024 / 64 - 1)) * 32'd64;
      int op = $urandom_range(99);
      if (op < 50) begin wrw(a, $urandom_range(3)); seen_a.push_back(a); end
      else rdw(a);
    end
    quiesce();
    foreach (seen_a[i]) rdw(seen_a[i]);
    quiesce();
    // invalidate a range across tags, then re-read everything: the content is the HBM / written-back content
    begin
      int c;
      invalidate(PB + 32'd0, PB + 32'd262143, c); quiesce();
      foreach (seen_a[i]) rdw(seen_a[i]);
      quiesce();
    end
  endtask
