// Associativity tests AS1..AS10, AS12 of tb_cache_subsystem (uarch_cache_ways.md A14; included inside the module; not a standalone file).
// AS11 (WAYS=1 equivalence against the pre-ways RTL) is a script: run_as11_equiv.sh (+trace=<file> of this bench).
// A(tag, set, off) builds an address of the given tag in the given physical set. The way of a line is read from the DUT probe s2_way
// (lkway[], recorded at S2). All tests start from a reset (do_test).
`ifndef OLD_RTL
  function automatic int way_of(int tag, int st);
    longint k = lk(tag, st);
    if (!lkway.exists(k)) begin tb_err($sformatf("no lookup recorded for tag %0d set %0d", tag, st)); return -1; end
    return lkway[k];
  endfunction
  function automatic int hb_dar(); return int'(hbm.n_ar - snap_ar); endfunction
  function automatic int hb_daw(); return int'(hbm.n_aw - snap_aw); endfunction

  // ================================================================ AS1: LRU order
  // fill the WAYS ways of a set (tags tb..tb+W-1 -> ways 0..W-1), touch them in a permutation (read or write hits), then miss with a new
  // tag: the allocated way is the way of the least recently touched line; re-reading that line costs 1 HBM AR, the others 0.
  // via_wr: the new line is allocated by a full-line write (no fill, dirty): it must become MRU, i.e. survive WAYS-1 further misses.
  task automatic as1_one(int st, int tb, int ord [], bit via_wr);
    bit dirty [int];
    int lru = ord[0], ex_way, c;
    txn w;
    for (int k = 0; k < WAYS; k++) begin rdw(A(tb + k, st, 0)); dirty[k] = 0; end
    for (int k = 0; k < WAYS; k++) if (way_of(tb + k, st) != k) tb_err($sformatf("AS1 set %0d: line %0d allocated way %0d (invalid-first expects %0d)", st, k, way_of(tb + k, st), k));
    ex_way = way_of(tb + lru, st);
    foreach (ord[i]) begin
      logic [31:0] a = A(tb + ord[i], st, 64 * $urandom_range(BPL - 1));
      if ($urandom_range(1)) rdw(a);
      else begin wrw(a, 3); dirty[ord[i]] = 1; end
    end
    quiesce();
    hb_snap();
    if (via_wr) begin w = wr_line_nb(A(tb + WAYS, st, 0), 0); wait_done(w); end
    else rdw(A(tb + WAYS, st, 0));
    quiesce();
    if (way_of(tb + WAYS, st) != ex_way) tb_err($sformatf("AS1 set %0d order %p: new line allocated way %0d, LRU way is %0d", st, ord, way_of(tb + WAYS, st), ex_way));
    hb_expect($sformatf("AS1 set %0d miss evicting the LRU line (%s)", st, via_wr ? "full-line write" : "read"), via_wr ? 0 : 1, dirty[lru] ? 1 : 0);
    if (via_wr) begin
      // the line written by the full-line write is MRU: WAYS-1 further misses (evicting ord[1..]) do not evict it
      hb_snap(); for (int k = 1; k < WAYS; k++) rdw(A(tb + WAYS + k, st, 0));
      c = hb_dar();
      rdw(A(tb + WAYS, st, 0)); quiesce();
      if (hb_dar() != c) tb_err($sformatf("AS1 set %0d: the line allocated by the full-line write was evicted after %0d later misses (not MRU)", st, WAYS - 1));
    end else begin
    hb_snap();
    for (int i = 1; i < WAYS; i++) rdw(A(tb + ord[i], st, 0));
    quiesce(); hb_expect($sformatf("AS1 set %0d the other lines still hit", st), 0, 0);
      hb_snap(); rdw(A(tb + lru, st, 0)); quiesce();
      if (hb_dar() != 1) tb_err($sformatf("AS1 set %0d: re-read of the evicted LRU line cost %0d ARs (exp 1)", st, hb_dar()));
    end
  endtask

  task automatic t_as1();
    int ord [];
    int cnt = 0;
    ord = new[WAYS];
    if (WAYS <= 4) begin
      // all permutations (heap-free: enumerate by index decoding)
      int nf = 1; for (int k = 2; k <= WAYS; k++) nf *= k;
      for (int p = 0; p < nf; p++) begin
        int avail [$]; int code = p;
        for (int k = 0; k < WAYS; k++) avail.push_back(k);
        for (int k = 0; k < WAYS; k++) begin
          int f = 1; for (int q = 2; q <= WAYS - 1 - k; q++) f *= q;
          ord[k] = avail[code / f]; avail.delete(code / f); code = code % f;
        end
        as1_one(S(cnt), 1 + NSET * 0 + 4 * WAYS * (cnt / NSET), ord, p % 2);
        cnt++;
      end
    end else begin
      for (int p = 0; p < ((NSET < 24) ? NSET : 24); p++) begin      // one fresh set per order
        int avail [$];
        for (int k = 0; k < WAYS; k++) avail.push_back(k);
        for (int k = 0; k < WAYS; k++) begin int q = $urandom_range(avail.size() - 1); ord[k] = avail[q]; avail.delete(q); end
        as1_one(S(cnt), 1 + 4 * WAYS * (cnt / NSET), ord, p % 2);
        cnt++;
      end
    end
    $display("[%0t] AS1: %0d orders checked", $time, cnt);
  endtask

  // ================================================================ AS2: all ways dirty, then a miss: exactly 1 AW with the LRU line's data
  task automatic t_as2();
    for (int v = 0; v < 4; v++) begin
      int st = S(5 + 3 * v);
      for (int k = 0; k < WAYS; k++) begin rdw(A(1 + k, st, 0)); wrw(A(1 + k, st, 0), 3); end
      quiesce();
      hb_snap(); rdw(A(WAYS + 1, st, 0)); quiesce();
      hb_expect($sformatf("AS2.%0d miss with all ways dirty", v), 1, 1);
      chk_hbm_line($sformatf("AS2.%0d write-back carries the LRU line", v), A(1, st, 0));
      hb_snap(); for (int k = 1; k < WAYS; k++) rdw(A(1 + k, st, 0)); quiesce();
      hb_expect($sformatf("AS2.%0d the other %0d dirty lines still hit", v, WAYS - 1), 0, 0);
    end
  endtask

  // ================================================================ AS3: WAYS lines in one set, two passes: the second gives 0 AR, 0 AW
  task automatic t_as3();
    for (int v = 0; v < 4; v++) begin
      int st = S(11 + 7 * v);
      hb_snap();
      for (int k = 0; k < WAYS; k++) begin
        if (v % 2) wrw(A(1 + k, st, 0), 3); else rdw(A(1 + k, st, 0));
      end
      quiesce(); hb_expect($sformatf("AS3.%0d first pass", v), (v % 2) ? WAYS : WAYS, 0);
      hb_snap();
      for (int k = 0; k < WAYS; k++) begin
        if (k % 2) wrw(A(1 + k, st, 0), 1); else rdw(A(1 + k, st, 0));
      end
      for (int k = WAYS - 1; k >= 0; k--) rdw(A(1 + k, st, 0));
      quiesce(); hb_expect($sformatf("AS3.%0d second pass: all hit", v), 0, 0);
    end
  endtask

  // ================================================================ AS4: WAYS+1 conflicting lines cyclic: every access misses
  task automatic t_as4();
    for (int v = 0; v < 2; v++) begin
      int st = S(9 + 5 * v), n = 0;
      txn w;
      hb_snap();
      for (int rnd = 0; rnd < 3; rnd++) for (int k = 0; k <= WAYS; k++) begin
        if ((rnd + k + v) % 3 == 0) begin w = wr_nb(A(1 + k, st, 0), 0, 6, 1, 3); wait_done(w); end
        else rdw(A(1 + k, st, 0));
        n++;
      end
      quiesce();
      if (hb_dar() != n) tb_err($sformatf("AS4.%0d: %0d accesses to WAYS+1 lines cyclic gave %0d fills (every access must miss)", v, n, hb_dar()));
      else $display("[%0t] CHECK ok: AS4.%0d %0d cyclic accesses, %0d fills, %0d write-backs", $time, v, n, hb_dar(), hb_daw());
      for (int k = 0; k <= WAYS; k++) rdw(A(1 + k, st, 0));     // data check of the final state
      quiesce();
    end
  endtask

  // ================================================================ AS5: invalid ways are allocated first
  task automatic t_as5();
    int st = S(21), k = (WAYS > 1) ? WAYS - 1 : 0, c;
    int exw;
    for (int i = 0; i < WAYS; i++) begin rdw(A(1 + i, st, 0)); wrw(A(1 + i, st, 0), 3); end   // ways 0..W-1, all dirty
    for (int i = 0; i < WAYS; i++) if (way_of(1 + i, st) != i) tb_err($sformatf("AS5: after reset miss %0d allocated way %0d (exp %0d)", i, way_of(1 + i, st), i));
    quiesce();
    exw = way_of(1 + k, st);
    hb_snap();
    invalidate(A(1 + k, st, 0), A(1 + k, st, 0), c); quiesce();     // not the LRU line (way 0) when WAYS > 1
    hb_expect("AS5 invalidate one dirty line: dropped, no write-back", 0, 0);
    hb_snap(); rdw(A(WAYS + 1, st, 0)); quiesce();
    hb_expect("AS5 next miss takes the invalid way: no write-back", 1, 0);
    if (way_of(WAYS + 1, st) != exw) tb_err($sformatf("AS5: new line allocated way %0d, the invalidated way is %0d", way_of(WAYS + 1, st), exw));
    hb_snap();
    for (int i = 0; i < WAYS; i++) if (i != k) rdw(A(1 + i, st, 0));
    quiesce(); hb_expect("AS5 the other lines still hit", 0, 0);
    // two invalid ways: the lowest first
    if (WAYS > 2) begin
      int st2 = S(23);
      for (int i = 0; i < WAYS; i++) rdw(A(1 + i, st2, 0));
      quiesce();
      invalidate(A(2, st2, 0), A(2, st2, 0), c); invalidate(A(1 + WAYS - 1, st2, 0), A(1 + WAYS - 1, st2, 0), c); quiesce();
      rdw(A(20, st2, 0)); rdw(A(21, st2, 0)); quiesce();
      if (way_of(20, st2) != 1 || way_of(21, st2) != WAYS - 1) tb_err($sformatf("AS5: two invalid ways taken in order %0d, %0d (exp 1, %0d)", way_of(20, st2), way_of(21, st2), WAYS - 1));
    end
  endtask

  // ================================================================ AS6: same-set back-to-back across ways
  task automatic t_as6();
    txn ts[$], a, b, w, r1, r2;
    int st = S(13), gmin = 99, gmax = 0, ng = 0;
    // resident lines of the set (all ways), then a stream of hits to alternating ways: exactly 3 bubbles between same-set accepts
    for (int k = 0; k < WAYS; k++) rdw(A(1 + k, st, 0));
    quiesce();
    acc_cyc_q.delete(); acc_set_q.delete(); acc_rec = 1;
    for (int i = 0; i < 24; i++) ts.push_back(rd_nb(A(1 + (i % WAYS), st, 0)));
    wait_all(ts); acc_rec = 0; ts.delete();
    for (int i = 1; i < acc_cyc_q.size(); i++) begin
      int g = int'(acc_cyc_q[i] - acc_cyc_q[i-1]);
      if (acc_set_q[i] == acc_set_q[i-1]) begin ng++; if (g < gmin) gmin = g; if (g > gmax) gmax = g; end
    end
    if (ng < 20 || gmin != 4 || gmax != 4) tb_err($sformatf("AS6: same-set accept gaps min %0d max %0d over %0d pairs (exp 4 = 3 bubbles)", gmin, gmax, ng));
    else $display("[%0t] CHECK ok: AS6 same-set accepts %0d cycles apart (3 bubbles) over %0d pairs", $time, gmin, ng);
    // hit on way A while way B's fill is pending: the hit answers after the older miss (in order)
    hbm.rd_lat_min = 200; hbm.rd_lat_max = 200;
    // v2 / OOO_EN=0: the hit answers after the older miss (global order). v3: per id: the same id waits (F2), another id passes the miss (F1)
    a = rd_nb(A(30, st, 0), 0, 6, 1, 1); b = rd_nb(A(1 + (23 % WAYS), st, 0), 0, 6, 1, 1);      // b: the MRU line of the stream above (a hit for WAYS > 1)
    wait_done(a); wait_done(b);
    if (b.t_done < a.t_done) tb_err("AS6: hit of the miss's id overtook the older miss of the same set");
    quiesce();
    if (OOO_EN && WAYS > 1) begin
      a = rd_nb(A(31, st, 0), 0, 6, 1, 1); b = rd_nb(A(1 + (23 % WAYS), st, 0), 0, 6, 1, 2);    // other id, resident (non-pending) line of the set: passes the miss
      wait_done(a); wait_done(b);
      if (b.t_done >= a.t_done) tb_err("AS6: hit of another id did not pass the older miss of the same set (v3 F1)");
      quiesce();
    end
    // write X then read Z (other way) while X's fill is pending
    for (int v = 0; v < 3; v++) begin
      int s2 = S(17 + v);
      w = wr_nb(A(40, s2, 0), 0, 6, 1, 3);
      repeat (10) @(posedge clk);
      r1 = rd_nb(A(41, s2, 0));
      wait_done(w); wait_done(r1);
      rdw(A(40, s2, 0));
    end
    quiesce();
    // AR / AW tie in one set
    hbm.rd_lat_min = 20; hbm.rd_lat_max = 20;
    for (int v = 0; v < 6; v++) begin
      int s3 = S(60 + v);
      r1 = rd_nb(A(50, s3, 0)); w = wr_nb(A(51, s3, 0), 0, 6, 1, 3); r2 = rd_nb(A(52, s3, 0));
      wait_done(r1); wait_done(w); wait_done(r2);
    end
    quiesce();
  endtask

  // ================================================================ AS7: victim with its fill in flight
  task automatic t_as7();
    txn ts[$];
    for (int v = 0; v < 3; v++) begin
      int st = S(31 + 9 * v);
      hbm.rd_lat_min = 200; hbm.rd_lat_max = 200;
      hb_snap();
      for (int k = 0; k <= WAYS; k++) ts.push_back(rd_nb(A(1 + k, st, 64 * (k % BPL))));
      wait_all(ts); ts.delete(); quiesce();
      hb_expect($sformatf("AS7.%0d WAYS+1 back-to-back misses of one set", v), WAYS + 1, 0);
    end
  endtask

  // ================================================================ AS8: re-fetch after a dirty eviction (set with several write-backs), B delayed 500
  task automatic t_as8();
    int st = S(55);
    logic [31:0] X = A(1, st, 0);
    txn n1, n2, n3;
    int a_idx = -1, w_idx = -1, b_idx = -1;
    for (int k = 0; k < WAYS; k++) begin rdw(A(1 + k, st, 0)); wrw(A(1 + k, st, 0), 3); end    // all dirty, X the LRU line
    quiesce();
    hbm.b_dly_min = 500; hbm.b_dly_max = 500; cov_bp_sample();
    hb_snap();
    // n1, n2 evict X and the next dirty line (WAYS=1: n1 is a partial write so that n2 evicts a dirty line too; the AW/AR arbitration
    // may swap n1 and n2, the totals do not change)
    n1 = (WAYS == 1) ? wr_nb(A(WAYS + 1, st, 0), 0, 6, 1, 3) : rd_nb(A(WAYS + 1, st, 0));
    n2 = rd_nb(A(WAYS + 2, st, 0));               // evicts the next dirty line (WAYS=1: n1)
    n3 = rd_nb(X);                                // X again: its fill waits for the B of the write-back of X
    wait_done(n1); wait_done(n2); wait_done(n3); quiesce();
    hb_expect("AS8 dirty evictions of one set (X, the next one, and the one X's re-read evicts), then re-read of X", 3, (WAYS <= 2) ? 2 : 3);
    for (int i = snap_arlog; i < hbm.ar_log.size(); i++) if (line_of(hbm.ar_log[i].addr) == X) a_idx = i;
    for (int i = snap_awlog; i < hbm.aw_log.size(); i++) if (line_of(hbm.aw_log[i].addr) == X) w_idx = i;
    for (int i = snap_blog;  i < hbm.b_log.size();  i++) if (line_of(hbm.b_log[i].addr) == X) b_idx = i;
    if (a_idx < 0 || w_idx < 0 || b_idx < 0) tb_err($sformatf("AS8: missing HBM events (AR(X) %0d, AW(X) %0d, B(X) %0d)", a_idx, w_idx, b_idx));
    else begin
      if (hbm.ar_log[a_idx].cyc <= hbm.b_log[b_idx].cyc) tb_err($sformatf("AS8: AR(X) at cycle %0d is not after B(write-back X) at cycle %0d", hbm.ar_log[a_idx].cyc, hbm.b_log[b_idx].cyc));
      $display("[%0t] AS8: AW(X) cyc %0d, B(X) cyc %0d, AR(X) cyc %0d", $time, hbm.aw_log[w_idx].cyc, hbm.b_log[b_idx].cyc, hbm.ar_log[a_idx].cyc);
    end
    chk_hbm_line("AS8 write-back of X carries its data", X);
  endtask

  // ================================================================ AS9: invalidation with several ways in one set
  task automatic t_as9();
    int c;
    for (int v = 0; v < 3; v++) begin
      int st = S(70 + 5 * v);
      int nin = (WAYS > 1) ? WAYS - 1 : 1;         // tags 1..nin are inside the range, the tag nin+1 line stays (WAYS=1: it lives in the next set)
      int st_out = (WAYS > 1) ? st : S(70 + 5 * v + 1);
      for (int k = 1; k <= nin; k++) begin rdw(A(k, st, 0)); wrw(A(k, st, 0), 3); end
      rdw(A(nin + 1, st_out, 0)); wrw(A(nin + 1, st_out, 0), 3);
      quiesce();
      hb_snap();
      invalidate(AR(1, 0, 0), AR(nin, NSET - 1, 0), c); quiesce();
      hb_expect($sformatf("AS9.%0d invalidation drops the dirty lines of %0d ways: no write-back", v, nin), 0, 0);
      hb_snap(); rdw(A(nin + 1, st_out, 0)); quiesce();
      hb_expect($sformatf("AS9.%0d the out-of-range line of the same set still hits", v), 0, 0);
      hb_snap(); for (int k = 1; k <= nin; k++) rdw(A(k, st, 0)); quiesce();
      hb_expect($sformatf("AS9.%0d the invalidated lines miss (HBM content)", v), nin, 0);
      // the out-of-range line is still dirty: evicting the whole set writes it back
      hb_snap(); evict_set(st_out, 100); quiesce();
      if (hb_daw() < 1) tb_err($sformatf("AS9.%0d: the out-of-range dirty line was lost", v));
      chk_hbm_line($sformatf("AS9.%0d out-of-range line written back", v), A(nin + 1, st_out, 0));
    end
  endtask

  // ================================================================ AS10: reset with stale valid+dirty entries in all ways and a non-permutation rank
  task automatic t_as10();
    int sets [4];
    sets = '{0, 1, NSET / 2, NSET - 1};
    for (int i = 0; i < 6; i++) wrw(A(1, S(2 * i + 3), 0), 3);
    quiesce();
`ifndef NO_PROBES
    foreach (sets[i]) poke_stale(sets[i]);
`endif
    hb_snap();
    do_reset_raw(5);
    foreach (sets[i]) for (int w = 0; w < WAYS; w++) rdw(A(6 + w, sets[i], 0));      // the stale tags: must all miss
    quiesce();
    hb_expect("AS10 stale valid+dirty ways after the reset: all miss, no write-back", 4 * WAYS, 0);
    foreach (sets[i]) for (int w = 0; w < WAYS; w++) if (way_of(6 + w, sets[i]) != w) tb_err($sformatf("AS10 set %0d: miss %0d took way %0d (rank init expects way %0d)", sets[i], w, way_of(6 + w, sets[i]), w));
  endtask

`endif
  // ================================================================ AS12: random integrity, hot sets x 2*WAYS tags plus a uniform mix, random readies, interleaved invalidations
  localparam int K_AS = 6;
  bit as12_t [longint unsigned];
  bit as12_hold = 0; int as12_busy = 0; int as12_nset = 3;
  int as12_sets [4];
  function automatic int as12_owner(int tag, int st); return (tag * 131 + st) % K_AS; endfunction
  task automatic as12_pick(int o, output int tag, output int st);
    forever begin
      if ($urandom_range(99) < 70) begin tag = $urandom_range(2 * WAYS - 1); st = as12_sets[$urandom_range(as12_nset - 1)]; end
      else begin tag = $urandom_range(255); st = $urandom_range(NSET - 1); end
      if (as12_owner(tag, st) == o) return;
    end
  endtask
  task automatic as12_owner_thread(int o, int nops);
    for (int k = 0; k < nops; k++) begin
      int tag, st, op = $urandom_range(99);
      logic [31:0] a;
      txn t;
      while (as12_hold) @(posedge clk);
      as12_busy++;
      as12_pick(o, tag, st);
      a = A(tag, st, 64 * $urandom_range(BPL - 1));
      as12_t[64'(line_of(a))] = 1;
      if (op < 30) begin t = wr_nb(a, 0, 6, 1, $urandom_range(3), -1, $urandom_range(2)); wait_done(t); end
      else if (op < 40) begin t = wr_line_nb(a, $urandom_range(1) ? 0 : 3); wait_done(t); end
      else if (op < 75) begin t = rd_nb(a, 0, 6, 1, -1, $urandom_range(2)); wait_done(t); end
      else begin
        txn g[$]; int n = $urandom_range(2, 4);
        for (int i = 0; i < n; i++) g.push_back(rd_nb(A(tag, st, 64 * $urandom_range(BPL - 1))));
        wait_all(g);
      end
      as12_busy--;
      rnd_ops++;
    end
  endtask
  task automatic t_as12();
    int rounds = 4, nops = 150, fin, noinv = 0;
    void'($value$plusargs("rounds=%d", rounds)); void'($value$plusargs("nops=%d", nops)); void'($value$plusargs("noinv=%d", noinv));
    for (int rd = 0; rd < rounds; rd++) begin
      process pp [$];
      bit stop = 0;
      cfg_random(rd);
      as12_nset = 2 + (rd % 3);
      for (int i = 0; i < as12_nset; i++) as12_sets[i] = $urandom_range(NSET - 1);
      fin = 0; as12_hold = 0; as12_busy = 0;
      for (int o = 0; o < K_AS; o++) begin
        automatic int oo = o;
        fork begin pp.push_back(process::self()); as12_owner_thread(oo, nops); fin++; end join_none
      end
      // invalidation controller: stop the owners, wait until nothing is in flight, invalidate a range of tags, resume
      fork begin
        pp.push_back(process::self());
        while (fin < K_AS) begin
          int c, ta, tb;
          repeat ($urandom_range(300, 100)) @(posedge clk);
          if (fin >= K_AS) break;
          as12_hold = 1;
          while (as12_busy != 0 && fin < K_AS) @(posedge clk);
          if (as12_busy == 0 && !noinv) begin
            ta = $urandom_range(2 * WAYS - 1); tb = ta + $urandom_range(WAYS);
            invalidate(AR(ta, 0, 0), AR(tb, NSET - 1, 0), c);
          end
          as12_hold = 0;
        end
      end join_none
      wait (fin == K_AS);
      foreach (pp[i]) pp[i].kill();       // the invalidation controller of this round (it must not outlive the round: `fin` is reused)
      as12_hold = 0;
      r_mode = 0; b_mode = 0; vgap_pct = 0;
      quiesce();
      begin
        txn ts [$]; longint unsigned k;
        if (as12_t.first(k)) do begin
          ts.push_back(rd_nb(32'(k), BPL - 1, 6, 1));
          if (ts.size() >= 16) begin wait_all(ts); ts.delete(); end
        end while (as12_t.next(k));
        wait_all(ts); quiesce();
      end
      as12_t.delete();
    end
`ifndef OLD_RTL
    $display("[%0t] AS12: %0d operations, %0d invalidations, %0d lookups (%0d took an invalid way)", $time, rnd_ops, n_inv, n_lookups, n_vict_inv);
`else
    $display("[%0t] AS12: %0d operations, %0d invalidations", $time, rnd_ops, n_inv);
`endif
  endtask
