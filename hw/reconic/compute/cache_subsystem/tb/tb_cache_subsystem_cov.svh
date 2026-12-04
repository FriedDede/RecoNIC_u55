// Functional coverage of tb_cache_subsystem (included inside the module; not a standalone file).
// cg_client: what the client sent (sampled on AR/AW handshakes); cg_hbm: HBM side outstanding depth; cg_bp: back-pressure / latency
// configuration of each test; cg_cache / cg_depth / cg_fsm: lookup outcome, credit depths and tag-RAM FSM (probes of uarch s10).

  covergroup cg_client with function sample(bit wr, int sz, int bt, int ln);
    option.per_instance = 1;
    cp_dir:   coverpoint wr { bins rd = {0}; bins wr = {1}; }
    cp_size:  coverpoint sz { bins s0 = {0}; bins s1 = {1}; bins s2 = {2}; bins s3 = {3}; bins s4 = {4}; bins s5 = {5}; bins s6 = {6}; }
    cp_burst: coverpoint bt { bins fixed = {0}; bins incr = {1}; bins wrap = {2}; }
    cp_len:   coverpoint ln { bins one = {0}; bins two = {1}; bins three_to_15 = {[2:15]}; bins l16_63 = {[16:63]}; bins l64_255 = {[64:255]}; }
    x_dir_burst: cross cp_dir, cp_burst;
    x_dir_size:  cross cp_dir, cp_size;
    x_dir_len:   cross cp_dir, cp_len;
  endgroup

  covergroup cg_hbm with function sample(bit wr, int depth);
    option.per_instance = 1;
    cp_dir:   coverpoint wr { bins ar = {0}; bins aw = {1}; }
    cp_depth: coverpoint depth { bins d1 = {1}; bins d2_7 = {[2:7]}; bins d8_15 = {[8:15]}; bins d16_30 = {[16:30]}; bins d31 = {31}; bins d32 = {32}; }
    x_dir_depth: cross cp_dir, cp_depth;
  endgroup

  covergroup cg_bp with function sample(int lat, int rm, int bm, int bdly, int arp, int vg, bit wna);
    option.per_instance = 1;
    cp_lat:  coverpoint lat  { bins lat_le10 = {[0:10]}; bins lat_11_99 = {[11:99]}; bins lat_ge100 = {[100:$]}; }
    cp_rm:   coverpoint rm   { bins r_always = {0}; bins r_random = {1}; bins r_stall = {2}; bins r_blocked = {3}; }
    cp_bm:   coverpoint bm   { bins b_always = {0}; bins b_random = {1}; bins b_stall = {2}; bins b_blocked = {3}; }
    cp_bdly: coverpoint bdly { bins bd_short = {[0:10]}; bins bd_mid = {[11:99]}; bins bd_long = {[100:$]}; }
    cp_arp:  coverpoint arp  { bins hbm_rdy_full = {100}; bins hbm_rdy_part = {[26:99]}; bins hbm_rdy_low = {[1:25]}; }
    cp_vg:   coverpoint vg   { bins no_gap = {0}; bins gaps = {[1:100]}; }
    cp_wna:  coverpoint wna;
    x_lat_rm: cross cp_lat, cp_rm;
    x_lat_bd: cross cp_lat, cp_bdly;
  endgroup

  covergroup cg_cache with function sample(bit wr, bit hit, bit vdirty, bit fill);
    option.per_instance = 1;
    cp_dir:   coverpoint wr { bins rd = {0}; bins wr = {1}; }
    cp_class: coverpoint {hit, vdirty, fill} {
      bins hit              = {3'b100};
      bins miss_clean_fill  = {3'b001};
      bins miss_dirty_fill  = {3'b011};
      bins miss_clean_nofill = {3'b000};
      bins miss_dirty_nofill = {3'b010};
      illegal_bins other    = default;
    }
    x_dir_class: cross cp_dir, cp_class {
      ignore_bins rd_nofill = binsof(cp_dir.rd) && (binsof(cp_class.miss_clean_nofill) || binsof(cp_class.miss_dirty_nofill));
    }
  endgroup

  covergroup cg_depth with function sample(int rob, int fills, int wbo);
    option.per_instance = 1;
    cp_rob:   coverpoint rob   { bins r0 = {0}; bins r1_15 = {[1:15]}; bins r16_63 = {[16:63]}; bins r64 = {64}; }
    cp_fills: coverpoint fills { bins f0 = {0}; bins f1_15 = {[1:15]}; bins f16_31 = {[16:31]}; bins f32 = {32}; }
    cp_wbo:   coverpoint wbo   { bins w0 = {0}; bins w1_15 = {[1:15]}; bins w16_31 = {[16:31]}; bins w32 = {32}; }
  endgroup

  covergroup cg_fsm with function sample(int st);
    option.per_instance = 1;
    cp_st: coverpoint st {
      bins reset = {0}; bins ready = {1}; bins flushing = {2}; bins flush_drain = {3};
      bins t_reset_ready = (0 => 1); bins t_ready_flush = (1 => 2); bins t_flush_drain = (2 => 3); bins t_drain_ready = (3 => 1);
      bins t_ready_reset = (1 => 0);
    }
  endgroup

  cg_client cov_client = new();
  cg_hbm    cov_hbm    = new();
  cg_bp     cov_bp     = new();
  cg_cache  cov_cache  = new();
  cg_depth  cov_depth  = new();
  cg_fsm    cov_fsm    = new();

  always @(posedge clk) if (rstn) begin
    if (s_axi.ar_valid && s_axi.ar_ready) cov_client.sample(0, int'(s_axi.ar_size), int'(s_axi.ar_burst), int'(s_axi.ar_len));
    if (s_axi.aw_valid && s_axi.aw_ready) cov_client.sample(1, int'(s_axi.aw_size), int'(s_axi.aw_burst), int'(s_axi.aw_len));
    if (m_axi_mem.ar_valid && m_axi_mem.ar_ready) cov_hbm.sample(0, hbm.ar_out);
    if (m_axi_mem.aw_valid && m_axi_mem.aw_ready) cov_hbm.sample(1, hbm.aw_pend);
  end
  task automatic cov_bp_sample();
    cov_bp.sample(hbm.rd_lat_max, r_mode, b_mode, hbm.b_dly_max, hbm.ar_rdy_pct, vgap_pct, hbm.w_needs_aw);
  endtask
`ifndef NO_PROBES
  always @(posedge clk) begin
    cov_fsm.sample(int'(`CFI.tag_ram_state));
    if (rstn) begin
      if (`CFI.s2_v_q) cov_cache.sample(`CFI.s2_q.is_wr, `CFI.s2_hit, `CFI.s2_vdirty, `CFI.s2_fill);
      cov_depth.sample(int'(`CFI.rob_cnt), int'(`CFI.fills_out), int'(`CFI.wb_out));
    end
  end
`endif
  task automatic cov_report();
    $display("COVERAGE cg_client %0.1f%% cg_hbm %0.1f%% cg_bp %0.1f%% cg_cache %0.1f%% cg_depth %0.1f%% cg_fsm %0.1f%%",
             cov_client.get_inst_coverage(), cov_hbm.get_inst_coverage(), cov_bp.get_inst_coverage(),
             cov_cache.get_inst_coverage(), cov_depth.get_inst_coverage(), cov_fsm.get_inst_coverage());
  endtask
