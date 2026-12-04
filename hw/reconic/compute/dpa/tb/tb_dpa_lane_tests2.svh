// Additional lane tests (included inside tb_dpa_lane after tb_dpa_lane_tests.svh; not a standalone file).
//  coh, coh_m00, coh_m01, coh_m11, coh_alias, coh_cont : F9 coherence with the real CE (sw/dpa/payloads/coherence_test)
//  cacheroom (+force_cache_room defeats the gate)      : dm_control cache_room circular-wait guard
//  stalego                                             : stale mailbox GO left in desc_mem across a lane reset is cleared (C6/D23)

  // ---------------------------------------------------------------- F9: model of coherence_test/main.c handle()
  function automatic bytes_t coh_xform(bytes_t o, int unsigned seq);
    bytes_t d = o; int len = o.size();
    logic [31:0] s1 = 0, s2 = 0, chk;
    int bnd [5] = '{63, 127, 255, 511, 1023};
    foreach (o[k]) begin s1 += o[k]; s2 += s1; end
    chk = s2 ^ (s1 << 7) ^ 32'(len);
    d[4] = chk[7:0]; d[5] = chk[15:8]; d[6] = chk[23:16]; d[7] = chk[31:24];
    d[8] = seq[7:0]; d[9] = seq[15:8];
    for (int k = 16; k < 24; k++) d[k] = d[k] ^ 8'h5A;
    foreach (bnd[k]) if (bnd[k] + 1 < len) begin d[bnd[k]] = d[bnd[k]] ^ 8'h11; d[bnd[k]+1] = d[bnd[k]+1] ^ 8'h22; end
    d[len >> 1] = d[len >> 1] ^ 8'hFF;
    d[len-1] = ~d[len-1];
    return d;
  endfunction

  // aliasing buffers (32 KB apart: the same sets): more than CACHE_WAYS of them are needed to force evictions (4 for the direct-mapped cache);
  // a power of two (it must divide the 256 RX ring entries: the buffer of entry i is i % nbuf)
  localparam int NB_ALIAS = (cache_ss_pkg::CACHE_WAYS < 4) ? 4 : 2 * cache_ss_pkg::CACHE_WAYS;

  // boot the coherence payload with job parameters; returns once the RX ring is armed
  task automatic coh_boot(string path, int unsigned base, int unsigned stride, int nbuf, int cap, int conf);
    ce_desc_wr_ok = 1; chk_desc_balance = 0;
    bringup(0);
    preload_payload(path);
    host.wr(32'h080, base); host.wr(32'h084, stride); host.wr(32'h088, nbuf); host.wr(32'h08C, cap); host.wr(32'h090, conf);
    host.wr(32'h094, 0); host.wr(32'h098, 0);
    host.wr(32'h000, 32'h8001_0000); host.wr(32'h004, MBOX_GO);
    begin
      int t = 0; int tg2;
      do begin wait_cycles(2000); host_tag(RX_BASE, NRX-1, tg2); t++; end while (tg2 != 1 && t < 400);
      if (tg2 != 1) tb_err("coh: RX ring not armed by the payload within the timeout");
    end
  endtask

  // preset = test name. +npkts=<n> overrides the packet count.
  task automatic t_coh(string preset);
    int npk = 160, mode_sel = -1, nbuf = 256, conf = 0, win = 0, minsz = 43, maxsz = 2000, bp = 0, gap = 0;
    int unsigned stride = 2048, base = 32'h8010_0000;
    int hdrs [6] = '{42, 64, 65, 100, 128, 300};
    int modes_[3] = '{0, 1, 3};
    string path; longint unsigned t0; logic [31:0] d;
    pkt_t p;
    case (preset)
      "coh":       begin npk = 200; bp = 1; end
      "coh_m00":   begin mode_sel = 0; nbuf = NB_ALIAS; stride = 32'h8000; conf = 4; win = 4; npk = 120; maxsz = 1200; end
      "coh_m01":   begin mode_sel = 1; nbuf = NB_ALIAS; stride = 32'h8000; conf = 4; win = 4; npk = 120; maxsz = 1200; end
      "coh_m11":   begin mode_sel = 3; nbuf = NB_ALIAS; stride = 32'h8000; conf = 4; win = 4; npk = 120; maxsz = 1200; end
      "coh_alias": begin nbuf = NB_ALIAS; stride = 32'h8000; conf = 6; win = 4; npk = 150; maxsz = 1500; end
      "coh_cont":  begin nbuf = 16; stride = 32'h8000; conf = 12; win = 16; npk = 120; minsz = 500; maxsz = 1500; bp = 1; end
      default: ;
    endcase
    void'($value$plusargs("npkts=%d", npk)); void'($value$plusargs("mode=%d", mode_sel));
    void'($value$plusargs("conf=%d", conf)); void'($value$plusargs("maxsz=%d", maxsz));
    if (!$value$plusargs("payload=%s", path)) path = "dpa_coh.hex";
    coh_boot(path, base, stride, nbuf, 2048, conf);
    if (bp) begin txm.bp_mode = 3; txm.bp_pct = 70; end
    t0 = cyc_axis;
    for (int i = 0; i < npk; i++) begin
      int mm = (mode_sel >= 0) ? mode_sel : modes_[$urandom_range(2)];
      int sz = (i % 23 == 0) ? 43 : (i % 23 == 1) ? maxsz : (i % 23 == 2) ? 64 : (i % 23 == 3) ? 65 : (i % 23 == 4) ? 128 : (i % 23 == 5) ? 129 : $urandom_range(minsz, maxsz);
      int hd = (mm == 1) ? hdrs[$urandom_range(5)] : 42;
      if (sz < minsz) sz = minsz;
      if (sz > maxsz) sz = maxsz;
      if (hd >= sz) hd = 42;
      p = mk_pkt(sz, mm, i, 0, hd);
      // window: a buffer is reused only after its previous packet left on the TX port
      while (win > 0 && (i - int'(txm.n_pkts)) >= win) begin
        @(posedge axis_clk);
        if (cyc_axis - t0 > 60000000) begin tb_err("coh: window wait timeout"); return; end
      end
      txm.expect_pkt('{data: coh_xform(p.data, i), id: i, mode: mm, hdr: hd, grp: 0});
      send_pkt(p, gap);
    end
    tx_wait_empty(40000000, "coh drain");
    $display("COH %s: %0d packets transformed by the CE and seen on TX in %0d axis cycles", preset, npk, cyc_axis - t0);
    host.rd(32'h094, d); if (d !== 0) tb_err($sformatf("coh: CE self-check (read-back through the cache after its own writes) failed %0d times", d));
    host.rd(32'h098, d); if (d !== npk) tb_err($sformatf("coh: CE handled %0d packets, expected %0d", d, npk));
    if (txm.n_pkts != npk) tb_err($sformatf("coh: %0d packets on TX, expected %0d", txm.n_pkts, npk));
  endtask

  // ---------------------------------------------------------------- cache_filter AR/AW arbitration guard
  // Loopback with a small window of buffers that alias in the 32 KB cache (stride 32 KB; NB_ALIAS > CACHE_WAYS of them): while the PW writes
  // buffer k+1 (mode 11, through the cache) the PR reads buffer k back for TX, line for line on the same sets with other
  // tags. A write hit racing a read miss of the same set (both accepted in one cycle) loses data, seen at the TX port.
  // The TB counts the dangerous ties (arb: line of the stats output).
  task automatic t_arbrace();
    int npk = 400, nbuf = NB_ALIAS, bp = 0, mm;
    int szs [4] = '{1472, 2000, 1000, 1536};
    void'($value$plusargs("npkts=%d", npk)); void'($value$plusargs("bp=%d", bp));
    void'($value$plusargs("nbuf=%d", nbuf));
    bringup(0);
    ring_cap = 4096;
    for (int i = 0; i < NRX; i++) begin ring_addr[i] = alias_addr(32'h8040_0000, i % nbuf); host_arm(RX_BASE, i, ring_addr[i], ring_cap, 1); end
    start_agent(1);
    agent_poll_gap = 1;
    if (bp) begin txm.bp_mode = 1; txm.bp_pct = 60; end
    for (int i = 0; i < npk; i++) begin
      pkt_t p;
      mm = (i % 5 == 4) ? 1 : 3;
      p = mk_pkt(szs[$urandom_range(3)], mm, i, 0, (mm == 1) ? 128 : 42);
      while ((i - int'(txm.n_pkts)) >= nbuf) @(posedge axis_clk);
      sent_q.push_back(p); send_pkt(p);
    end
    wait_agent(npk, 40000000, "arbrace"); wait_tx_drained(4000000, "arbrace"); stop_agent();
    $display("ARB arbrace: %0d packets looped back, dangerous ties %0d", npk, arb_tie_harm);
  endtask

  // ---------------------------------------------------------------- dm_control cache_room: circular-wait guard
  // Circular wait (without the gate): the mem DM holds the hbm_mux W lane (MAX_W_TRANS = 1) waiting for payload beats, the beats
  // are stuck behind this packet's header beats in a full cache stream FIFO, the cache DM that would drain that FIFO is blocked in
  // WAIT_EVICT (dirty victim write-back) and needs the same W lane.
  // Stimulus: (1) mode-11 packets leave dirty lines in the cache; (2) back-to-back mode-01 packets whose header (cache part) is
  // 112 beats (of 128 FIFO beats) go to buffers 32 KB apart, so every header line evicts a dirty line of the previous packet;
  // HBM writes are slow (long W latency, low ready probability) so evictions are slow. +force_cache_room forces dm_control's
  // cache_room to 1 (TB-side force): the same run must then hang (watchdog), proving the stimulus builds the circular wait.
  task automatic t_cacheroom();
    int npre = (cache_ss_pkg::CACHE_WAYS > 2) ? cache_ss_pkg::CACHE_WAYS : 2, nm01 = 6, hdr = 7680, pay = 1024, wlat = 400, wrdy = 5;
    bit frc = $test$plusargs("force_cache_room");
    pkt_t p, ps[$];
    void'($value$plusargs("nm01=%d", nm01)); void'($value$plusargs("wlat=%d", wlat)); void'($value$plusargs("wrdy=%d", wrdy));
    void'($value$plusargs("npre=%d", npre)); void'($value$plusargs("hdr=%d", hdr));
    bringup(0);
    ring_cap = hdr + pay + 1024;   // hdr: max the gate lets through (cache stream FIFO 128 beats = 8 KB). v2 cache absorbs it at L >= 128 (W FIFO 64 beats + 32 write-back lines), so the force_cache_room hang only forms at L = 64
    agent_check_hbm = 0;
    for (int i = 0; i < NRX; i++) begin ring_addr[i] = alias_addr(32'h8100_0000, i); host_arm(RX_BASE, i, ring_addr[i], ring_cap, 1); end
    start_agent(0);
    if (frc) begin
      force dut.pw_inst.dm_control_instance.cache_room = 1'b1;
      $display("CROOM: cache_room FORCED to 1 (gate defeated): this run is expected to hang (watchdog)");
    end
    hbm.wr_lat_max = wlat; hbm.arw_rdy_pct = wrdy;
    for (int i = 0; i < npre; i++) begin p = mk_pkt(8000, 3, i); ps.push_back(p); sent_q.push_back(p); send_pkt(p); end
    for (int i = 0; i < nm01; i++) begin p = mk_pkt(hdr + pay, 1, 100 + i, 0, hdr); ps.push_back(p); sent_q.push_back(p); send_pkt(p); end
    wait_agent(npre + nm01, 20000000, "cacheroom");
    hbm.wr_lat_max = 12; hbm.arw_rdy_pct = 60;
    // read every buffer back through the cache (TX): the content must be the packet just written
    foreach (ps[i]) tx_readback(ring_addr[i], ps[i].data, $sformatf("cacheroom: buffer %0d readback", i));
    stop_agent();
    $display("CROOM: %0d mode-11 + %0d mode-01 packets (cache part %0d B = %0d beats) written and read back, t=%0t", npre, nm01, hdr, hdr / 64, $time);
  endtask

  // ---------------------------------------------------------------- fullline: cache v2 skips the refill of full-line writes
  // Mode-11 packets (written through the cache) into line-aligned buffers. A line that the PW writes completely (all strobes) is allocated
  // without an HBM read; only a partial line (the packet tail, tkeep-trimmed) is filled. The AR count of the cache m_axi_mem is exact:
  //   64*k bytes : one fill when 64*k is not a multiple of L (the last line is half written), none otherwise (always none at L = 64)
  //   other sizes: one fill for the tail line (sizes 65, 127, 129, ... : exactly one per packet)
  // Buffers 32 KB apart alias in the 32 KB cache (dirty victims are written back: AW traffic is expected, AR must stay at the number above).
  longint unsigned fl_ar = 0;
  if (EC) begin : g_fl_mon
    always @(posedge axis_clk) if (axis_rstn && dut.rx_cache[0].gen_cache.cache_axi_wrapper_instance.m_axi_mem.ar_valid && dut.rx_cache[0].gen_cache.cache_axi_wrapper_instance.m_axi_mem.ar_ready) fl_ar++;
  end
  task automatic t_fullline();
    int sizes [$] = '{64, 128, 192, 256, 512, 1024, 1536, 64*23, 65, 127, 129, 191, 257, 1025, 1471};
    int npk = 0; longint unsigned a0; int exp_fill, tot_exp = 0; longint unsigned tot_got = 0;
    pkt_t p;
    bringup(0);
    ring_cap = 4096; agent_check_hbm = 0;
    for (int i = 0; i < NRX; i++) begin ring_addr[i] = alias_addr(32'h8100_0000, i); host_arm(RX_BASE, i, ring_addr[i], ring_cap, 1); end
    start_agent(0);
    foreach (sizes[i]) begin
      p = mk_pkt(sizes[i], 3, 500 + i);
      exp_fill = (sizes[i] % L) != 0 ? 1 : 0;
      wait_cycles(400);
      a0 = fl_ar;
      sent_q.push_back(p); send_pkt(p); npk++;
      wait_agent(npk, 400000, "fullline");
      wait_cycles(600);
      tot_exp += exp_fill; tot_got += fl_ar - a0;
      if (fl_ar - a0 != exp_fill)
        tb_err($sformatf("fullline: packet of %0d B (L=%0d): %0d cache HBM reads, expected %0d (full lines must not be refilled, the partial tail line exactly once)", sizes[i], L, fl_ar - a0, exp_fill));
    end
    stop_agent();
    $display("FULLLINE: %0d packets, cache HBM ARs %0d (expected %0d)", npk, tot_got, tot_exp);
  endtask

  // ---------------------------------------------------------------- stale mailbox GO across a lane reset (C6/D23)
  // Sequence: the host wrote GO (word0 = entry, word1 = 0xB007_0001) into the lane mailbox and the lane was reset before the CE
  // acknowledged it. desc_mem keeps its contents across the reset, but rtl_bram (CLR_WORDS) zeroes the mailbox (words 0..15) in the
  // 16 cycles after the reset release, stalling the memory port: the bootrom poll cannot see the stale GO. Checked:
  //  - the CE does not boot (no CE desc write, no payload fetch from HBM);
  //  - during the reset, non-zero backdoor patterns are written to all 16 mailbox words, the job word (byte 0x080) and the first
  //    RX ring word (byte 0x400): afterwards the mailbox reads 0 and the other two words are unchanged (not cleared on purpose);
  //  - +drv_clear: the driver clear over AXI-L (all 1024 words) afterwards, as before (default off: it would wipe the job/RX words).
  task automatic t_stalego();
    string path; longint unsigned t_rel, t_done, t_ack = 0, t_pay = 0; logic [31:0] d, dh;
    logic [63:0] pat_job = 64'hA5A5_0001_5A5A_0002, pat_rx = 64'hC3C3_0003_3C3C_0004;
    bit stop_mon = 0; int n_err0;
    if (!$value$plusargs("payload=%s", path)) path = "dpa_loopback.hex";
    chk_desc_balance = 0;
    bringup(0);
    preload_payload(path);                               // the image of the previous boot is still in HBM
    // lane reset with the GO already in the mailbox (host wrote it; the CE did not ack before the reset hit)
    axis_rstn <= 0; axil_rstn <= 0;
    repeat (24) @(posedge axis_clk);
    for (int w = 0; w < 16; w++) dut.desc_mem.mem[w] = {32'hDEAD_0000 + w, 32'hBEEF_0000 + w};
    dut.desc_mem.mem[0]   = {MBOX_GO, 32'h8001_0000};   // word1 = GO, word0 = entry
    dut.desc_mem.mem[16]  = pat_job;                     // byte 0x080: job area
    dut.desc_mem.mem[RX_BASE >> 3] = pat_rx;             // RX ring base (byte 0x400)
    @(posedge axis_clk); axis_rstn <= 1;
    @(posedge axil_clk); axil_rstn <= 1;
    t_rel = cyc_axis;
    reset_lane_state();
    ce_desc_wr_ok = 1;                                   // report the CE writes in the trace below instead of as TB errors
    n_err0 = err_cnt;
    fork : stalego_mon
      begin
        while (!stop_mon) begin
          @(posedge axis_clk);
          if (t_ack == 0 && ce_aw_cnt != 0) t_ack = cyc_axis;
          if (t_pay == 0 && hbm.n_pay_acc != 0) t_pay = cyc_axis;
        end
      end
    join_none
    wait_lane_up(); t_done = cyc_axis;
    wait_cycles(2000);
    // the mailbox (16 words = byte 0x00..0x7F) is zero, the job and RX words are untouched
    for (int a = 0; a < 128; a += 4) begin
      host.rd(a, d);
      if (d !== 32'h0) tb_err($sformatf("STALEGO: mailbox byte %h = %h after the lane reset, expected 0", a, d));
    end
    host.rd(32'h080, d); host.rd(32'h084, dh);
    if ({dh, d} !== pat_job) tb_err($sformatf("STALEGO: job word 0x080 = %h, expected %h (not part of the cleared mailbox)", {dh, d}, pat_job));
    host.rd(RX_BASE, d); host.rd(RX_BASE + 32'd4, dh);
    if ({dh, d} !== pat_rx) tb_err($sformatf("STALEGO: RX ring word 0x400 = %h, expected %h (not part of the cleared mailbox)", {dh, d}, pat_rx));
    if ($test$plusargs("drv_clear")) for (int a = 0; a < 4096; a += 4) host.wr(a, 32'h0);
    wait_cycles(5000);
    stop_mon = 1; @(posedge axis_clk);
    $display("STALEGO trace (axis cycles after lane reset release): lane_rst_done +%0d, CE ack write (mailbox word1 -> 0) %s, first CE fetch of the payload from HBM %s",
             t_done - t_rel, (t_ack == 0) ? "never" : $sformatf("+%0d", t_ack - t_rel), (t_pay == 0) ? "never" : $sformatf("+%0d", t_pay - t_rel));
    if (t_pay != 0 || t_ack != 0)
      tb_err($sformatf("STALEGO: the CE booted from the stale mailbox GO left across the lane reset (ack write at +%0d, payload fetch at +%0d cycles after reset release)",
                       t_ack - t_rel, t_pay - t_rel));
    $display("STALEGO: hbm payload-window accesses = %0d, CE desc writes = %0d, errors %0d", hbm.n_pay_acc, ce_aw_cnt, err_cnt - n_err0);
  endtask
