// Main sequence of tb_cache_subsystem (included inside the module; not a standalone file).
  string test_names [$] = '{"t1", "t2", "t3", "t4", "t5", "t6", "t7", "t8", "t9", "t10", "t11",
                            "n1", "n2", "n3", "n4", "n5", "n6", "n7", "n8", "n9", "n10", "n11", "n12", "n13", "n14", "n15", "n16", "n17", "h1", "h2", "n19", "as12"
`ifndef OLD_RTL
                            , "as1", "as2", "as3", "as4", "as5", "as6", "as7", "as8", "as9", "as10"
`endif
                            // lane cache v3 (uarch_cache_v3.md s17); the ones in ooo_only are SKIPPED when the DUT has OOO_EN = 0
                            , "o1", "o2", "o3", "o4", "o5", "o6", "o6c", "o7a", "o7b", "o7c", "o7d", "o8", "o9", "o10", "o11", "o12", "o13", "o14", "o15", "o16", "o17", "o18"
                            };   // n18 (HBM error responses) trips the cache's own sim assertion a_no_rresp_err/a_no_bresp_err by design: run it alone (-t n18)
  // tests whose pass criterion is out-of-order behaviour (F1/F3/P1/P5/Q6/Q7): meaningless on an in-order DUT, never counted as passed there
  string ooo_only [$] = '{"o1", "o2", "o5", "o6", "o7a", "o7c", "o7d", "o18"};
  function automatic bit is_ooo_only(string n); foreach (ooo_only[i]) if (ooo_only[i] == n) return 1; return 0; endfunction
  string res_names [$]; bit res_pass [$]; bit res_skip [$];
  bit body_fin;

  task automatic run_body(string name);
    case (name)
      "t1": t_t1();   "t2": t_t2();   "t3": t_t3();   "t4": t_t4();   "t5": t_t5();   "t6": t_t6();
      "t7": t_t7();   "t8": t_t8();   "t9": t_t9();   "t10": t_t10(); "t11": t_t11();
      "n1": t_n1();   "n2": t_n2();   "n3": t_n3();   "n4": t_n4();   "n5": t_n5();   "n6": t_n6();
      "n7": t_n7();   "n8": t_n8();   "n9": t_n9();   "n10": t_n10(); "n11": t_n11(); "n12": t_n12();
      "n13": t_n13(); "n14": t_n14(); "n15": t_n15(); "n16": t_n16(); "n17": t_n17(); "n18": t_n18(); "h1": t_h1();   "n19": t_n19();   "h2": t_h2();
`ifndef OLD_RTL
      "as1": t_as1();   "as2": t_as2();   "as3": t_as3();   "as4": t_as4();   "as5": t_as5();   "as6": t_as6();
      "as7": t_as7();   "as8": t_as8();   "as9": t_as9();   "as10": t_as10();
`endif
      "as12": t_as12();
      "o1": t_o1();   "o2": t_o2();   "o3": t_o3();   "o4": t_o4();   "o5": t_o5();   "o6": t_o6();   "o6c": t_o6c();
      "o7a": t_o7a(); "o7b": t_o7b(); "o7c": t_o7c(); "o7d": t_o7d(); "o8": t_o8();   "o9": t_o9();   "o10": t_o10();
      "o11": t_o11(); "o12": t_o12(); "o13": t_o13(); "o14": t_o14(); "o15": t_o15(); "o16": t_o16(); "o17": t_o17(); "o18": t_o18();
      default: tb_err($sformatf("unknown test %s", name));
    endcase
  endtask

  task automatic do_test(string name);
    int tmo = tmo_cycles;
    longint unsigned t0 = cyc;
    bit fin = 0;
    test_err = 0;
    if (!OOO_EN && is_ooo_only(name)) begin      // before any reset / stimulus: a skipped test leaves no trace
      res_names.push_back(name); res_pass.push_back(0); res_skip.push_back(1);
      $display("TESTRES %s L=%0d SKIPPED (needs OOO_EN=1; this DUT has OOO_EN=0)", name, L);
      return;
    end
    if (name == "n12" || name == "n17" || name == "n11" || name == "as12" || name == "as1" || name == "o9" || name == "o10" || name == "o14" || name == "o16" || name == "o12" || name == "o8") tmo = 6 * tmo_cycles;
    hbm_defaults();
    do_reset(8);
    wait_ready();
    cov_bp_sample();
    $display("[%0t] ---- test %s (L=%0d) ----", $time, name, L);
    fork
      begin run_body(name); fin = 1; end
      begin repeat (tmo) @(posedge clk); end
    join_any
    disable fork;
    if (!fin) tb_err($sformatf("%s: TIMEOUT after %0d cycles (hang)", name, tmo));
    else begin
      quiesce();
      if (rexp.size() != 0 || bexp.size() != 0) tb_err($sformatf("%s: %0d reads and %0d writes without a response at the end", name, rexp.size(), bexp.size()));
    end
`ifdef CACHE_ORDER_CHK_BIND
    order_chk_inst.assert_drained(name);
`endif
    stop_clients();
    res_names.push_back(name); res_pass.push_back(test_err == 0); res_skip.push_back(0);
    $display("TESTRES %s L=%0d %s (errors %0d, %0d cycles)", name, L, (test_err == 0) ? "PASS" : "FAIL", test_err, cyc - t0);
  endtask

  initial begin
    string tname = "all"; int seed = 1; int npass = 0, nskip = 0;
    void'($value$plusargs("test=%s", tname));
    void'($value$plusargs("seed=%d", seed));
    void'($value$plusargs("tmo=%d", tmo_cycles));
    process::self().srandom(seed);
    $display("tb_cache_subsystem: test=%s seed=%0d L=%0d (OB=%0d NSET=%0d BPL=%0d)", tname, seed, L, OB, NSET, BPL);
    repeat (10) @(posedge clk);
    if (tname == "all") foreach (test_names[i]) do_test(test_names[i]);
    else do_test(tname);
    cov_report();
    fence_cov_report();
    foreach (res_pass[i]) begin if (res_pass[i]) npass++; if (res_skip[i]) nskip++; end
    $display("SUMMARY L=%0d seed=%0d OOO_EN=%0d IDW=%0d N_MSHR=%0d: %0d/%0d tests passed, %0d SKIPPED, %0d errors, HBM AR %0d AW %0d, R ooo %0d B ooo %0d R interleaved %0d",
             L, seed, OOO_EN, IDW, N_MSHR, npass, res_pass.size() - nskip, nskip, err_cnt, hbm.n_ar, hbm.n_aw, n_r_ooo, n_b_ooo, n_r_interleave);
    if (err_cnt == 0 && npass + nskip == res_pass.size() && nskip == res_pass.size() && nskip != 0) $display("TEST SKIPPED: all %0d tests need OOO_EN=1", nskip);
    else if (err_cnt == 0 && npass + nskip == res_pass.size()) $display("TEST PASSED%s", (nskip != 0) ? $sformatf(" (%0d tests SKIPPED: need OOO_EN=1)", nskip) : "");
    else $display("TEST FAILED: %0d errors, %0d/%0d tests passed", err_cnt, npass, res_pass.size() - nskip);
    if (trace_fd != 0) $fclose(trace_fd);
    $finish;
  end
  // absolute watchdog (simulation time), a few seconds of wall clock above the per-test timeouts
  initial begin
    longint unsigned lim = 400_000_000;   // cycles
    void'($value$plusargs("gtmo=%d", lim));
    repeat (10) @(posedge clk);
    while (cyc < lim) @(posedge clk);
    $display("TEST FAILED: global watchdog");
    if (trace_fd != 0) $fclose(trace_fd);
    $finish;
  end
