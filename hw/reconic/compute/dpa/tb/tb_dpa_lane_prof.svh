// Profiling probes of tb_dpa_lane (included by tb_dpa_lane_perf.svh inside the module; not a standalone file).
// Read-only hierarchical probes, active only with +perf. They add, on top of the perf probes of tb_dpa_lane_perf.svh:
//   [A] CE core-cycle classification (core clock): retire / flush stall / load waits for older store B / D$ refill / uncached read /
//       I$ refill / store back-pressure / fence stall / other. One class per core cycle (priority in the always block).
//   [B] CE event latencies: uncached reads by ring region, stores AW->B by region (TX post, RX re-arm, other desc, DRAM), I$ refills.
//   [C] lane cache v2 (cache_filter, pipelined): busy = lookups in S2 by owner (I$ / D$ / PW+PR), hit / miss / dirty victim by owner (s2_hit, s2_vdirty),
//       fills / full-line-skip misses (s2_fill), ROB depth, fills and write-backs in flight (rob_cnt, fills_out, wb_out), flush / invalidation cycles,
//       CE requests waiting at the cache input split by why (flush/invalidation, filter accepts others, credits or hazard).
//   [D] hbm_mux master side (AR/AW/W/R busy), desc_mux per master (grants, wait cycles) and desc_mem port, packet_reader in-flight
//       histogram, dm_control stage state histograms, RX input blocking, TX beats.
//   [E] per-packet end-to-end latency and its stage split (RX first beat -> PW VALID write -> CE sees VALID -> CE TX post ->
//       PR reads VALID -> first TX beat), min/avg/p99.
// CE_VEX2 (VexiiRiscv): [A] retire = core cycles with >= 1 commit (PerformanceCounterPlugin commitCount; retired counts both lanes), no flush / fence /
//   rdhaz classes (the load-after-store wait is not observable on the bus); flush = no commit while a cbo's write-backs are pending (cmbTrap:
//   loads / fences replayed); store = an iobus store or a D$ write-back outstanding;
//   [B] uncached reads / stores are on the iobus, dram stores = D$ write-backs (dbus AW -> B); [F] write-back, write-allocate D$: refill reasons
//   cold / evicted / flushed (a refill of a line the shadow still holds: only cbo.inval removes a line without a refill); flush_single = effective
//   cbo.inval, flush_dropped_line = the same (an effective inval always drops a line), flush_whole = effective cbo.clean (write-backs).
// Report lines: "PROF[tag] <group>: key=value ..." (parsed by sim/dpa_profiling/plot_profile.py). Times in ns, cycles are 4 ns (axis) / core clock.

  `define PF_CF  `LCF
  `define PF_CF_SCOPE dut.rx_cache[0].gen_cache.cache_axi_wrapper_instance.cache_subsystem_instance
  `define PF_DRAM dut.axim_dpa_to_dram[0]
  `define PF_DM  dut.pw_inst.dm_control_instance

  // ---------------------------------------------------------------- [F] CE D$ shadow model: why does a line get refilled?
  // VexRiscv D$: write-through, NO write-allocate, 1 way, 32 B lines, 256 sets; flush = invalidate the line at INDEX lineId (any tag) or all.
  // VexiiRiscv D$ (CE_VEX2): write-back, write-allocate, 1 way, 64 B lines, 128 sets (PF_DC_LB / PF_DC_NSET); only refills are tracked.
  // The shadow follows the bus events (refill = AR len 3 ... R last, flush ops, stores) and, for every refill, records why the line was
  // missing: cold (never loaded), evicted (an earlier refill of another line with the same index replaced it), flushed (an invalidate
  // op hit its index), or store_absent (a store went to the line while it was absent: no allocate, the next load refills it).
  typedef struct { int kind; real t; logic [31:0] by; int cls; } dce_t;    // kind 0 none, 1 evicted, 2 flushed, 3 store_absent
  logic [26:0] dc_line [PF_DC_NSET]; bit dc_val [PF_DC_NSET];   // line address = byte address >> PF_DC_LB
  dce_t dc_last [logic [26:0]];
  longint unsigned pd_n [4][4], pd_evby [4][4];     // [class stack/glob/pkt/other][reason cold/evicted/flushed/store_absent], [class][evictor class]
  longint unsigned pd_idx [PF_DC_NSET][4];          // per D$ index and reason
  longint unsigned pd_idx_cls [PF_DC_NSET][4];      // per D$ index and refill class
  longint unsigned pd_walk_sp = 0, pd_walk_cyc = 0;
  longint unsigned pd_fl_single = 0, pd_fl_whole = 0, pd_fl_coll = 0;   // flush ops; single-line flushes that dropped a line
  int pd_trace_n = 0; bit pd_trace = 0; int pd_trace_max = 60;
  initial begin pd_trace = $test$plusargs("dctrace"); void'($value$plusargs("dctrace_n=%d", pd_trace_max)); for (int i = 0; i < PF_DC_NSET; i++) dc_val[i] = 0; end
  function automatic void pd_clear();
    for (int a = 0; a < 4; a++) for (int r = 0; r < 4; r++) begin pd_n[a][r] = 0; pd_evby[a][r] = 0; end
    for (int i = 0; i < PF_DC_NSET; i++) for (int r = 0; r < 4; r++) begin pd_idx[i][r] = 0; pd_idx_cls[i][r] = 0; end
    pd_fl_single = 0; pd_fl_whole = 0; pd_fl_coll = 0; pd_walk_sp = 0; pd_walk_cyc = 0;
  endfunction
  initial pd_clear();
  string pd_rname [4] = '{"cold", "evicted", "flushed", "store_absent"};

  function automatic void pd_refill(logic [31:0] raddr);
      automatic logic [26:0] ln = 27'(raddr >> PF_DC_LB);
      automatic int ix = int'(ln) % PF_DC_NSET;
      automatic int ac = pf_class(raddr);
      automatic int rs = 0;
      automatic string why = "cold";
      if (dc_last.exists(ln)) begin rs = dc_last[ln].kind; why = pd_rname[rs]; end
`ifdef CE_VEX2
      // the shadow still holds the line: it can only have been dropped by a cbo.inval (not tracked by address)
      if (dc_val[ix] && dc_line[ix] == ln) begin rs = 2; why = pd_rname[rs]; end
`endif
      if (perf_run) begin
        pd_n[ac][rs]++; pd_idx[ix][rs]++; pd_idx_cls[ix][ac]++;
        if (rs == 1) pd_evby[ac][dc_last[ln].cls]++;
      end
      if (pd_trace && perf_run && pd_trace_n < pd_trace_max) begin
        pd_trace_n++;
        $display("DCTR t=%0.0f REFILL addr=%h idx=%02h class=%0d reason=%s%s", $realtime, raddr, ix, ac, why,
                 (rs == 1) ? $sformatf(" (evicted by refill of %h class %0d at t=%0.0f)", dc_last[ln].by, dc_last[ln].cls, dc_last[ln].t) :
                 (rs == 2) ? $sformatf(" (%s at t=%0.0f)", (dc_last[ln].by == 32'hFFFF_FFFE) ? "spurious whole-D$ flusher walk" : $sformatf("flush of index %02h", dc_last[ln].by[7:0]), dc_last[ln].t) :
                 (rs == 3) ? $sformatf(" (store to the absent line at t=%0.0f)", dc_last[ln].t) : "");
      end
`ifdef CE_VEX2
      if (perf_run && rs == 2) pd_fl_coll++;
`endif
      if (dc_val[ix] && dc_line[ix] != ln) begin       // the victim of this refill
        automatic dce_t e; e.kind = 1; e.t = $realtime; e.by = raddr; e.cls = ac;
        dc_last[dc_line[ix]] = e;
      end
      dc_line[ix] = ln; dc_val[ix] = 1;
      if (dc_last.exists(ln)) dc_last.delete(ln);
  endfunction

`ifndef CE_VEX2
  always @(posedge core_clk) if (perf_en) begin
    // flush op accepted
    if (`PF_VEX.dataCache_1_io_cpu_flush_valid && `PF_VEX.dataCache_1_io_cpu_flush_ready) begin
      if (`PF_VEX.dataCache_1_io_cpu_flush_payload_singleLine) begin
        automatic int ix = int'(`PF_VEX.dataCache_1_io_cpu_flush_payload_lineId);
        if (dc_val[ix]) begin
          automatic dce_t e; e.kind = 2; e.t = $realtime; e.by = 32'(ix); e.cls = 0;
          dc_last[dc_line[ix]] = e; dc_val[ix] = 0;
          if (perf_run) pd_fl_coll++;
          if (pd_trace && perf_run && pd_trace_n < pd_trace_max) begin pd_trace_n++; $display("DCTR t=%0.0f FLUSH idx=%02h drops line %h (class %0d)", $realtime, ix, {dc_line[ix], 5'b0}, pf_class({dc_line[ix], 5'b0})); end
        end
        if (perf_run) pd_fl_single++;
      end else begin
        for (int i = 0; i < 256; i++) if (dc_val[i]) begin
          automatic dce_t e; e.kind = 2; e.t = $realtime; e.by = 32'hFFFF_FFFF; e.cls = 0;
          dc_last[dc_line[i]] = e; dc_val[i] = 0;
        end
        if (perf_run) pd_fl_whole++;
      end
    end
    // store: write-through, no allocate
    if (`PF_CORE.axi_vex[1].aw_valid && `PF_CORE.axi_vex[1].aw_ready && `PF_CORE.axi_vex[1].aw_addr[31]) begin
      automatic logic [26:0] ln = `PF_CORE.axi_vex[1].aw_addr[31:5];
      automatic int ix = int'(ln[7:0]);
      if (!(dc_val[ix] && dc_line[ix] == ln)) begin
        automatic dce_t e; e.kind = 3; e.t = $realtime; e.by = `PF_CORE.axi_vex[1].aw_addr; e.cls = 0;
        dc_last[ln] = e;
      end
    end
  end
`endif  // CE_VEX2


`ifndef CE_VEX2   // VexRiscv D$ / flusher internals (tag writes, flusher walks)
  // +tagdbg=<lo>[,<hi>]: print every D$ tag-array write (hex idx range, default f0..ff) of the window with its source (refill done / flusher walk) and the valid bit
  int pd_tg_lo = 'hF0, pd_tg_hi = 'hFF, pd_tg_n = 0; bit pd_tagdbg = 0;
  initial begin string a; pd_tagdbg = $test$plusargs("tagdbg"); if ($value$plusargs("tagdbg=%s", a)) void'($sscanf(a, "%h,%h", pd_tg_lo, pd_tg_hi)); end
  always @(posedge core_clk) if (perf_en && perf_run && pd_tagdbg && pd_tg_n < 4000) begin
    if (`PF_VEX.dataCache_1.tagsWriteCmd_valid && int'(`PF_VEX.dataCache_1.tagsWriteCmd_payload_address) >= pd_tg_lo && int'(`PF_VEX.dataCache_1.tagsWriteCmd_payload_address) <= pd_tg_hi) begin
      pd_tg_n++;
      $display("TGW t=%0.0f idx=%02h valid=%b tag=%h src=%s kill=%b", $realtime, `PF_VEX.dataCache_1.tagsWriteCmd_payload_address, `PF_VEX.dataCache_1.tagsWriteCmd_payload_data_valid,
               `PF_VEX.dataCache_1.tagsWriteCmd_payload_data_address, `PF_VEX.dataCache_1.loader_done ? "refill" : "flusher", `PF_VEX.dataCache_1.loader_killReg);
    end
  end

  // flusher start events (the D$ flusher starts one cycle after the flush instruction is seen; if the instruction has left the execute
  // stage by then, the walk starts at 0 and invalidates the WHOLE D$ even for a single-line flush)
  logic pd_fs_q = 0; int pd_fs_n = 0;
  always @(posedge core_clk) if (perf_en && perf_run && pd_tagdbg) begin
    pd_fs_q <= `PF_VEX.dataCache_1.stageB_flusher_start;
    if (`PF_VEX.dataCache_1.stageB_flusher_start && !pd_fs_q && pd_fs_n < 300) begin
      pd_fs_n++;
      $display("FLST t=%0.0f flush_valid=%b single=%b lineId=%02h exec_valid=%b exec_instr=%08h exec_pc=%08h wb_instr=%08h", $realtime, `PF_VEX.dataCache_1_io_cpu_flush_valid, `PF_VEX.dataCache_1_io_cpu_flush_payload_singleLine,
               `PF_VEX.dataCache_1_io_cpu_flush_payload_lineId, `PF_VEX.execute_arbitration_isValid, `PF_VEX.execute_INSTRUCTION, `PF_VEX.execute_PC, `PF_VEX.writeBack_INSTRUCTION);
    end
  end

  // flusher walk accounting (always on with +perf): a "spurious" walk = flusher start when the flush instruction has left the execute stage
  logic pd_fs2_q = 0;
  always @(posedge core_clk) if (perf_en) begin
    pd_fs2_q <= `PF_VEX.dataCache_1.stageB_flusher_start;
    if (`PF_VEX.dataCache_1.stageB_flusher_start && !pd_fs2_q && !`PF_VEX.dataCache_1_io_cpu_flush_valid) begin
      // counter restarts at 0 and walks all 256 sets: every line of the D$ is invalidated
      for (int i = 0; i < 256; i++) if (dc_val[i]) begin
        automatic dce_t e; e.kind = 2; e.t = $realtime; e.by = 32'hFFFF_FFFE; e.cls = 0;
        dc_last[dc_line[i]] = e; dc_val[i] = 0;
      end
      if (perf_run) pd_walk_sp++;
    end
    if (perf_run && !`PF_VEX.dataCache_1.stageB_flusher_counter[8]) pd_walk_cyc++;
  end

  // +flushtrace: when a spurious whole-D$ flusher walk starts (flusher start while the flush instruction has left execute), print the 20 core
  // cycles before and the 4 after it (first 2 occurrences of the window): flush instruction / flusher handshake
  bit pd_ft = 0; initial pd_ft = $test$plusargs("flushtrace");
  string pd_ft_buf [20]; int pd_ft_ptr = 0, pd_ft_post = 0, pd_ft_cnt = 0;
  always @(posedge core_clk) if (perf_en && pd_ft && perf_run) begin
    automatic string l;
    l = $sformatf("FTR t=%0.0f flush_valid=%b ready=%b start=%b waitDone=%b cnt=%03h exec_valid=%b exec_stuck=%b exec_instr=%08h exec_pc=%08h mem_valid=%b wb_valid=%b",
      $realtime, `PF_VEX.dataCache_1_io_cpu_flush_valid, `PF_VEX.dataCache_1_io_cpu_flush_ready, `PF_VEX.dataCache_1.stageB_flusher_start, `PF_VEX.dataCache_1.stageB_flusher_waitDone,
      `PF_VEX.dataCache_1.stageB_flusher_counter, `PF_VEX.execute_arbitration_isValid, `PF_VEX.execute_arbitration_isStuck, `PF_VEX.execute_INSTRUCTION, `PF_VEX.execute_PC,
      `PF_VEX.memory_arbitration_isValid, `PF_VEX.writeBack_arbitration_isValid);
    pd_ft_buf[pd_ft_ptr] = l; pd_ft_ptr = (pd_ft_ptr + 1) % 20;
    if (pd_ft_post > 0) begin $display("%s", l); pd_ft_post--; end
    if (`PF_VEX.dataCache_1.stageB_flusher_start && !`PF_VEX.dataCache_1_io_cpu_flush_valid && pd_ft_cnt < 2) begin
      pd_ft_cnt++; $display("FTR ---- spurious whole-D$ walk #%0d: the 20 cycles up to the flusher start ----", pd_ft_cnt);
      for (int k = 0; k < 20; k++) $display("%s", pd_ft_buf[(pd_ft_ptr + k) % 20]);
      pd_ft_post = 4;
    end
  end
`endif  // CE_VEX2

  // ---------------------------------------------------------------- [A] core cycle classes
  localparam int NCLS = 9;
  localparam int C_RET = 0, C_FLUSH = 1, C_RDHAZ = 2, C_DREF = 3, C_DUNC = 4, C_IREF = 5, C_STORE = 6, C_FENCE = 7, C_OTHER = 8;
  longint unsigned pc_cls [NCLS];
  longint unsigned pc_retired = 0, pc_fence_ret = 0;
  bit pc_db_act = 0, pc_db_ref = 0, pc_ib_act = 0;
  real pc_db_t0, pc_ib_t0;
  logic [31:0] pc_db_addr;
  // CE_VEX2: uncached reads (iobus AR -> R last), iobus stores and D$ write-backs outstanding
  bit pc_ub_act = 0; real pc_ub_t0; logic [31:0] pc_ub_addr;
  int pc_st_out = 0, pc_wb_out = 0;

  // [B] event latency accumulators (core cycles): unc reads by region, stores by region
  localparam int NUR = 4, NST = 4;   // unc: 0 RX ring, 1 TX ring, 2 other desc, 3 other ; stores: 0 TX ring, 1 RX ring, 2 other desc, 3 DRAM
  longint unsigned pe_ur_n [NUR], pe_st_n [NST], pe_st_tagpost_n = 0;
  real pe_ur_lat [NUR], pe_st_lat [NST], pe_st_tagpost_lat = 0, pe_st_lat_max [NST];
  longint unsigned pe_ir_n = 0; real pe_ir_lat = 0;
  typedef struct { real t; int reg_; bit tagpost; } stw_t;
  stw_t pe_stq [$];
  real  pe_wbq [$];                 // CE_VEX2: D$ write-backs, AW hs times (dbus, in order)

  function automatic int pf_ur_reg(logic [31:0] a);
    if (a >= 32'h1000_0400 && a < 32'h1000_0C00) return 0;
    if (a >= 32'h1000_0C00 && a < 32'h1000_1000) return 1;
    if (a >= 32'h1000_0000 && a < 32'h1000_1000) return 2;
    return 3;
  endfunction
  function automatic int pf_st_reg(logic [31:0] a);
    if (a >= 32'h1000_0C00 && a < 32'h1000_1000) return 0;
    if (a >= 32'h1000_0400 && a < 32'h1000_0C00) return 1;
    if (a >= 32'h1000_0000 && a < 32'h1000_1000) return 2;
    return 3;
  endfunction

  function automatic void pp_clear();
    for (int i = 0; i < NCLS; i++) pc_cls[i] = 0;
    pc_retired = 0; pc_fence_ret = 0;
    pd_clear();
    for (int i = 0; i < NUR; i++) begin pe_ur_n[i] = 0; pe_ur_lat[i] = 0; end
    for (int i = 0; i < NST; i++) begin pe_st_n[i] = 0; pe_st_lat[i] = 0; pe_st_lat_max[i] = 0; end
    pe_st_tagpost_n = 0; pe_st_tagpost_lat = 0; pe_ir_n = 0; pe_ir_lat = 0;
  endfunction
  initial pp_clear();

  real pp_cp = 4.0;
`ifdef CE_VEX2
  always @(posedge core_clk) if (perf_en) begin
    // bus state tracking (always, so the state is right when the window opens)
    // dbus: D$ refills only (one at a time)
    if (`PF_DBUS.ar_valid && !pc_db_act) begin pc_db_act = 1; pc_db_t0 = $realtime; pc_db_addr = `PF_DBUS.ar_addr; end
    if (pc_db_act && `PF_DBUS.r_valid && `PF_DBUS.r_ready && `PF_DBUS.r_last) begin pd_refill(pc_db_addr); pc_db_act = 0; end
    // iobus reads: uncached (desc_mem rings, job area, CLINT)
    if (`PF_UBUS.ar_valid && !pc_ub_act) begin pc_ub_act = 1; pc_ub_t0 = $realtime; pc_ub_addr = `PF_UBUS.ar_addr; end
    if (pc_ub_act && `PF_UBUS.r_valid && `PF_UBUS.r_ready && `PF_UBUS.r_last) begin
      if (perf_run) begin automatic int rg = pf_ur_reg(pc_ub_addr); pe_ur_n[rg]++; pe_ur_lat[rg] += ($realtime - pc_ub_t0) / pp_cp; end
      pc_ub_act = 0;
    end
    if (`PF_IBUS.ar_valid && !pc_ib_act) begin pc_ib_act = 1; pc_ib_t0 = $realtime; end
    if (pc_ib_act && `PF_IBUS.r_valid && `PF_IBUS.r_ready && `PF_IBUS.r_last) begin
      if (perf_run) begin pe_ir_n++; pe_ir_lat += ($realtime - pc_ib_t0) / pp_cp; end
      pc_ib_act = 0;
    end
    // iobus stores: AW handshake -> B handshake (id 0: in order)
    if (`PF_UBUS.aw_valid && `PF_UBUS.aw_ready) begin
      automatic stw_t e; e.t = $realtime; e.reg_ = pf_st_reg(`PF_UBUS.aw_addr);
      e.tagpost = (e.reg_ == 0) && (`PF_UBUS.aw_addr[2:0] == 3'd0) && (`PF_UBUS.aw_size == 3'd1);
      pe_stq.push_back(e); pc_st_out++;
    end
    if (`PF_UBUS.b_valid && `PF_UBUS.b_ready && pe_stq.size() > 0) begin
      automatic stw_t e; automatic real l;
      e = pe_stq.pop_front(); l = ($realtime - e.t) / pp_cp; pc_st_out--;
      if (perf_run) begin
        pe_st_n[e.reg_]++; pe_st_lat[e.reg_] += l; if (l > pe_st_lat_max[e.reg_]) pe_st_lat_max[e.reg_] = l;
        if (e.tagpost) begin pe_st_tagpost_n++; pe_st_tagpost_lat += l; end
      end
    end
    // D$ write-backs: dbus AW -> B, region 3 (dram)
    if (`PF_DBUS.aw_valid && `PF_DBUS.aw_ready) begin pe_wbq.push_back($realtime); pc_wb_out++; end
    if (`PF_DBUS.b_valid && `PF_DBUS.b_ready && pe_wbq.size() > 0) begin
      automatic real l = ($realtime - pe_wbq.pop_front()) / pp_cp; pc_wb_out--;
      if (perf_run) begin pe_st_n[3]++; pe_st_lat[3] += l; if (l > pe_st_lat_max[3]) pe_st_lat_max[3] = l; end
    end
    // effective cbo ops (one per L1 doCbm outside a freeze): inval -> flush_single, clean -> flush_whole (dcwhy columns)
    if (perf_run && `PF_VEX.LsuL1Plugin_logic_lsu_ctrl_doCbm && !`PF_VEX.execute_freeze_valid) begin
      if (`PF_VEX.execute_ctrl3_down_LsuL1_INVALID_lane0) pd_fl_single++; else pd_fl_whole++;
    end
    // class of this core cycle: retire = at least one commit (dual issue: up to 2 per cycle)
    if (perf_run) begin
      automatic int nc = int'(`PF_VEX.PerformanceCounterPlugin_logic_commitCount);
      pc_retired += nc;
      if (nc > 0)                              pc_cls[C_RET]++;
      else if (`PF_VEX.LsuPlugin_logic_onCtrl_cmbTrap_pending) pc_cls[C_FLUSH]++;
      else if (pc_db_act)                      pc_cls[C_DREF]++;
      else if (pc_ub_act || `PF_UBUS.ar_valid) pc_cls[C_DUNC]++;
      else if (pc_ib_act)                      pc_cls[C_IREF]++;
      else if (pc_st_out > 0 || pc_wb_out > 0 || `PF_UBUS.aw_valid || `PF_DBUS.aw_valid) pc_cls[C_STORE]++;
      else                                     pc_cls[C_OTHER]++;
    end
  end
`else
  always @(posedge core_clk) if (perf_en) begin
    // bus state tracking (always, so the state is right when the window opens)
    if (`PF_CORE.axi_vex[1].ar_valid && !pc_db_act) begin
      pc_db_act = 1; pc_db_t0 = $realtime; pc_db_addr = `PF_CORE.axi_vex[1].ar_addr;
      pc_db_ref = (`PF_CORE.axi_vex[1].ar_len == 8'd3 && `PF_CORE.axi_vex[1].ar_addr[31]);
    end
    if (pc_db_act && `PF_CORE.axi_vex[1].r_valid && `PF_CORE.axi_vex[1].r_ready && `PF_CORE.axi_vex[1].r_last) begin
      if (pc_db_ref) pd_refill(pc_db_addr);
      if (perf_run && !pc_db_ref) begin
        automatic int rg = pf_ur_reg(pc_db_addr);
        pe_ur_n[rg]++; pe_ur_lat[rg] += ($realtime - pc_db_t0) / pp_cp;
      end
      pc_db_act = 0;
    end
    if (`PF_CORE.axi_vex[0].ar_valid && !pc_ib_act) begin pc_ib_act = 1; pc_ib_t0 = $realtime; end
    if (pc_ib_act && `PF_CORE.axi_vex[0].r_valid && `PF_CORE.axi_vex[0].r_ready && `PF_CORE.axi_vex[0].r_last) begin
      if (perf_run) begin pe_ir_n++; pe_ir_lat += ($realtime - pc_ib_t0) / pp_cp; end
      pc_ib_act = 0;
    end
    // stores: AW handshake -> B handshake (dbus id is always 0: in order)
    if (`PF_CORE.axi_vex[1].aw_valid && `PF_CORE.axi_vex[1].aw_ready) begin
      automatic stw_t e; e.t = $realtime; e.reg_ = pf_st_reg(`PF_CORE.axi_vex[1].aw_addr);
      // the tag store of a TX post: 16-bit store at offset 0 of a TX ring entry
      e.tagpost = (e.reg_ == 0) && (`PF_CORE.axi_vex[1].aw_addr[2:0] == 3'd0) && (`PF_CORE.axi_vex[1].aw_size == 3'd1);
      pe_stq.push_back(e);
    end
    if (`PF_CORE.axi_vex[1].b_valid && `PF_CORE.axi_vex[1].b_ready && pe_stq.size() > 0) begin
      automatic stw_t e; automatic real l;
      e = pe_stq.pop_front(); l = ($realtime - e.t) / pp_cp;
      if (perf_run) begin
        pe_st_n[e.reg_]++; pe_st_lat[e.reg_] += l; if (l > pe_st_lat_max[e.reg_]) pe_st_lat_max[e.reg_] = l;
        if (e.tagpost) begin pe_st_tagpost_n++; pe_st_tagpost_lat += l; end
      end
    end
    // class of this core cycle
    if (perf_run) begin
      automatic bit fence_ex = `PF_VEX.execute_arbitration_isValid && (`PF_VEX.execute_INSTRUCTION[6:0] == 7'h0F) && (`PF_VEX.execute_INSTRUCTION[14:12] == 3'b000);
      if (`PF_VEX.writeBack_arbitration_isFiring) begin
        pc_cls[C_RET]++; pc_retired++;
        if (`PF_VEX.writeBack_INSTRUCTION[6:0] == 7'h0F && `PF_VEX.writeBack_INSTRUCTION[14:12] == 3'b000) pc_fence_ret++;
      end
      else if (`PF_VEX.io_cpu_flush_isStall)                                                                                  pc_cls[C_FLUSH]++;
      else if (`PF_VEX.dBus_cmd_valid && !`PF_VEX.dBus_cmd_payload_wr && `PF_VEX.dBusToAxi4Shared_pendingWrites_value != 3'd0) pc_cls[C_RDHAZ]++;
      else if (pc_db_act && pc_db_ref)                                                                                        pc_cls[C_DREF]++;
      else if (pc_db_act || (`PF_VEX.dBus_cmd_valid && !`PF_VEX.dBus_cmd_payload_wr))                                         pc_cls[C_DUNC]++;
      else if (pc_ib_act)                                                                                                      pc_cls[C_IREF]++;
      else if (`PF_VEX.dBus_cmd_valid && `PF_VEX.dBus_cmd_payload_wr && !`PF_VEX.dBus_cmd_ready)                              pc_cls[C_STORE]++;
      else if (fence_ex && `PF_VEX.execute_arbitration_isStuck)                                                               pc_cls[C_FENCE]++;
      else                                                                                                                     pc_cls[C_OTHER]++;
    end
  end
`endif  // CE_VEX2

  // ---------------------------------------------------------------- [C]/[D] axis-domain probes
  longint unsigned pa_cyc = 0;
  // cache_filter
  longint unsigned pf_cf_busy [3][2];          // owner 0 I$, 1 D$, 2 PW/PR ; 0 read, 1 write
  longint unsigned pf_cf_any = 0, pf_cf_idle_rdy = 0;
  longint unsigned pf_cf_occ [2][16];
  longint unsigned pf_cf_chk [3][2][3];        // owner, rw, 0 hit / 1 clean miss / 2 dirty miss (evict)
  longint unsigned pf_cf_rob_sum = 0, pf_cf_fill_sum = 0, pf_cf_wbo_sum = 0;
  longint unsigned pf_cf_rob_ne = 0, pf_cf_fill_ne = 0, pf_cf_wb_ne = 0;   // cycles with rob_cnt / fills_out / wb_out > 0
  // lane cache v3 (uarch_cache_v3.md s11, s14): OOO mode is detected from the package (PF_OOO = cache_ss_pkg::CACHE_OOO_EN, no define needed; PF_HAS_OOO is not used).
  // In OOO mode cache_filter's rob_cnt / fills_out / wb_out are tied to 0: the credit probes come from the scheduler
  // (...cache_subsystem_instance.gen_ooo.cache_sched_ooo_instance), as do the v3 counters. The columns of cfdepth / cfocc keep their v2 meaning:
  //   rob   = scheduler rob_cnt (admitted at S0, not yet granted: up to 2 less than the v2 view),
  //   fills / wb = scheduler fills_adm / wb_adm (the v2 bookkeeping: S0 accept ... fill retire / B), same meaning as v2 fills_out / wb_out;
  // the v3 AR-in-flight / write-backs-not-acked (scheduler fills_out / wb_out) and the queue occupancies / hit routing are reported in the cfv3 line.
  // A pending hit (s2_phit) is a hit for the classes below.
  localparam bit PF_OOO = cache_ss_pkg::CACHE_OOO_EN;
  `define PF_SCH `PF_CF_SCOPE.gen_ooo.cache_sched_ooo_instance
  logic [15:0] pf_rob, pf_fills, pf_wbo, pf_fills_ar, pf_wb_ar, pf_mq, pf_rh, pf_wh;
  logic        pf_phit;
  int unsigned pf_hc [7];                  // scheduler cnt_hit_{direct, hq, mq_phit, mq_id, mq_full, not_direct, mq_id_parked_pend} (cumulative)
  if (EC) begin : gen_pf_probe
    if (PF_OOO) begin : gen_ooo
      assign pf_rob = 16'(`PF_SCH.rob_cnt); assign pf_fills = 16'(`PF_SCH.fills_adm); assign pf_wbo = 16'(`PF_SCH.wb_adm);
      assign pf_fills_ar = 16'(`PF_SCH.fills_out); assign pf_wb_ar = 16'(`PF_SCH.wb_out);
      assign pf_mq = 16'(`PF_SCH.mq_cnt); assign pf_rh = 16'(`PF_SCH.rh_cnt); assign pf_wh = 16'(`PF_SCH.wh_cnt);
      assign pf_phit = `PF_CF.s2_phit;
      assign pf_hc[0] = `PF_SCH.cnt_hit_direct; assign pf_hc[1] = `PF_SCH.cnt_hit_hq; assign pf_hc[2] = `PF_SCH.cnt_hit_mq_phit;
      assign pf_hc[3] = `PF_SCH.cnt_hit_mq_id; assign pf_hc[4] = `PF_SCH.cnt_hit_mq_full; assign pf_hc[5] = `PF_SCH.cnt_hit_not_direct;
      assign pf_hc[6] = `PF_SCH.cnt_hit_mq_id_parked_pend;
    end else begin : gen_v2
      assign pf_rob = 16'(`PF_CF.rob_cnt); assign pf_fills = 16'(`PF_CF.fills_out); assign pf_wbo = 16'(`PF_CF.wb_out);
      assign pf_fills_ar = '0; assign pf_wb_ar = '0; assign pf_mq = '0; assign pf_rh = '0; assign pf_wh = '0; assign pf_phit = 1'b0;
      for (genvar k = 0; k < 7; k++) begin : gen_hc0 assign pf_hc[k] = 0; end
    end
  end else begin : gen_pf_noec
    assign pf_rob = '0; assign pf_fills = '0; assign pf_wbo = '0; assign pf_fills_ar = '0; assign pf_wb_ar = '0; assign pf_mq = '0; assign pf_rh = '0; assign pf_wh = '0; assign pf_phit = 1'b0;
    for (genvar k = 0; k < 7; k++) begin : gen_hc0 assign pf_hc[k] = 0; end
  end
  `define PF_HITV (`PF_CF.s2_hit || pf_phit)
  longint unsigned pf_cf_phit = 0, pf_cf_fadm_sum = 0, pf_cf_wadm_sum = 0, pf_cf_far_sum = 0, pf_cf_war_sum = 0, pf_cf_mq_sum = 0, pf_cf_rh_sum = 0, pf_cf_wh_sum = 0;
  longint unsigned pf_hc_n [7] = '{default: 0}; int unsigned pf_hc_q [7];
  longint unsigned pf_cf_fill = 0, pf_cf_nofill = 0, pf_cf_vict = 0;       // lookups: fills issued, misses without fill (full-line write skip), dirty victims
  longint unsigned pf_cf_flush_cyc = 0, pf_cf_invv_cyc = 0, pf_cf_blk_inv = 0;
  // per-set use of the lane cache (CACHE_WAYS-way set associative, PF_NSET sets): lookups by owner (I$ / D$ / PW+PR), misses, distinct tags seen per set,
  // lookups per way (s2_way: hit way or allocated way)
  localparam int PF_NSET = cache_ss_pkg::CACHE_SIZE / (L * cache_ss_pkg::CACHE_WAYS);
  longint unsigned pf_set_way [PF_NSET][cache_ss_pkg::CACHE_WAYS];
  longint unsigned pf_set_lk [3][PF_NSET];
  longint unsigned pf_set_miss [PF_NSET];
  bit              pf_set_tags [PF_NSET][int unsigned];
  longint unsigned pf_ce_wait [2][4];          // [ar/aw][holder: 0 no accept (credits/hazard/burst wait) 1 filter accepts PW/PR 2 filter accepts CE 3 inval/flush]
  // hbm_mux master side
  longint unsigned pf_hb_ar = 0, pf_hb_aw = 0, pf_hb_w = 0, pf_hb_r = 0, pf_hb_arst = 0, pf_hb_awst = 0, pf_hb_wst = 0, pf_hb_rst = 0, pf_hb_bhs = 0;
  // desc_mux
  longint unsigned pf_dm_ar [4], pf_dm_aw [4], pf_dm_arw [4], pf_dm_aww [4], pf_dm_rb [4];   // per slave port: 0 CE, 1 host, 2 PW, 3 PR
  longint unsigned pf_dmem_busy = 0;
  // packet reader / dm_control / RX / TX
  longint unsigned pf_pr_hist [0:64];
  longint unsigned pf_al_hist [8], pf_s3_hist [8], pf_cm_hist [8];
  longint unsigned pf_rx_beats = 0, pf_rx_blk_md = 0, pf_rx_blk_fifo = 0, pf_rx_idle = 0, pf_tx_beats = 0, pf_tx_stall = 0, pf_tx_idle_cyc = 0;
  longint unsigned pf_inv_pre = 0, pf_inv_post = 0;
  longint unsigned pa_win_cyc = 0;

  function automatic void pa_clear();
    for (int o = 0; o < 3; o++) for (int r = 0; r < 2; r++) begin pf_cf_busy[o][r] = 0; for (int k = 0; k < 3; k++) pf_cf_chk[o][r][k] = 0; end
    for (int r = 0; r < 2; r++) begin for (int s = 0; s < 16; s++) pf_cf_occ[r][s] = 0; for (int h = 0; h < 4; h++) pf_ce_wait[r][h] = 0; end
    pf_cf_rob_sum = 0; pf_cf_fill_sum = 0; pf_cf_wbo_sum = 0; pf_cf_rob_ne = 0; pf_cf_fill_ne = 0; pf_cf_wb_ne = 0;
    pf_cf_fill = 0; pf_cf_nofill = 0; pf_cf_vict = 0;
    pf_cf_phit = 0; pf_cf_fadm_sum = 0; pf_cf_wadm_sum = 0; pf_cf_far_sum = 0; pf_cf_war_sum = 0; pf_cf_mq_sum = 0; pf_cf_rh_sum = 0; pf_cf_wh_sum = 0;
    for (int k = 0; k < 7; k++) pf_hc_n[k] = 0;
    for (int i = 0; i < PF_NSET; i++) begin for (int o = 0; o < 3; o++) pf_set_lk[o][i] = 0; pf_set_miss[i] = 0; pf_set_tags[i].delete(); for (int w = 0; w < cache_ss_pkg::CACHE_WAYS; w++) pf_set_way[i][w] = 0; end
    pf_cf_any = 0; pf_cf_flush_cyc = 0; pf_cf_invv_cyc = 0; pf_cf_blk_inv = 0;
    pf_hb_ar = 0; pf_hb_aw = 0; pf_hb_w = 0; pf_hb_r = 0; pf_hb_arst = 0; pf_hb_awst = 0; pf_hb_wst = 0; pf_hb_rst = 0; pf_hb_bhs = 0;
    for (int p = 0; p < 4; p++) begin pf_dm_ar[p] = 0; pf_dm_aw[p] = 0; pf_dm_arw[p] = 0; pf_dm_aww[p] = 0; pf_dm_rb[p] = 0; end
    pf_dmem_busy = 0;
    for (int i = 0; i <= 64; i++) pf_pr_hist[i] = 0;
    for (int i = 0; i < 8; i++) begin pf_al_hist[i] = 0; pf_s3_hist[i] = 0; pf_cm_hist[i] = 0; end
    pf_rx_beats = 0; pf_rx_blk_md = 0; pf_rx_blk_fifo = 0; pf_rx_idle = 0; pf_tx_beats = 0; pf_tx_stall = 0; pa_win_cyc = 0;
    pf_inv_pre = 0; pf_inv_post = 0;
  endfunction
  initial pa_clear();

  // window edge detector (perf_run is set by the CE TX-post counter of tb_dpa_lane_perf.svh)
  bit pa_run_q = 0; real pa_t0 = 0, pa_t1 = 0;
  longint unsigned pa_tx_pk0 = 0, pa_tx_pk1 = 0, pa_tx_by0 = 0, pa_tx_by1 = 0, pa_rx_pk0 = 0, pa_rx_pk1 = 0;
  always @(posedge axis_clk) if (perf_en) begin
    pa_run_q <= perf_run;
    if (perf_run && !pa_run_q) begin pa_clear(); pp_clear(); pa_t0 = $realtime; pa_tx_pk0 = txm.n_pkts; pa_tx_by0 = txm.n_bytes; pa_rx_pk0 = pkts_sent; pp_cp = core_period_ns > 0 ? core_period_ns : 4.0; end
    if (!perf_run && pa_run_q) begin pa_t1 = $realtime; pa_tx_pk1 = txm.n_pkts; pa_tx_by1 = txm.n_bytes; pa_rx_pk1 = pkts_sent; end
  end

  // pa_owner(cache input id): 0 CE I$, 1 CE D$, 2 PW/PR; defined with the ID map in tb_dpa_lane_perf.svh

  // v2 cache: "busy" = a lookup in S2 (one request per cycle, owner = s2_q.id); occupancy slots 1..8 now histogram rob_cnt (r1..r8 = 0, 1-3, 4-7, 8-15,
  // 16-31, 32-47, 48-63, 64) and fills_out (w1..w8 = 0, 1-3, 4-7, 8-11, 12-15, 16-23, 24-31, 32); cfocc keeps its key names.
  function automatic int pf_bkt_rob(int v);
    return (v == 0) ? 1 : (v < 4) ? 2 : (v < 8) ? 3 : (v < 16) ? 4 : (v < 32) ? 5 : (v < 48) ? 6 : (v < 64) ? 7 : 8;
  endfunction
  function automatic int pf_bkt_fill(int v);
    return (v == 0) ? 1 : (v < 4) ? 2 : (v < 8) ? 3 : (v < 12) ? 4 : (v < 16) ? 5 : (v < 24) ? 6 : (v < 32) ? 7 : 8;
  endfunction
  if (EC) begin : gen_pa_cf
    // why a CE request is stuck at the cache input (its 2-deep AR/AW queue is full): flush/invalidation, or the filter is accepting others, or no accept
    function automatic int pf_holder();
      if (`PF_CF.tag_ram_state != 2'd1 || `PF_CF.invalid_valid) return 3;
      if (`PF_CF.accept) return pa_owner(`PF_CF.s0_req.id) == 2 ? 1 : 2;
      return 0;
    endfunction
    always @(posedge axis_clk) for (int k = 0; k < 7; k++) pf_hc_q[k] <= pf_hc[k];
    always @(posedge axis_clk) if (perf_en && perf_run) begin
      automatic bit lk = `PF_CF.s2_v_q;
      automatic bit lw = `PF_CF.s2_q.is_wr;
      automatic int own = lk ? pa_owner(`PF_CF.s2_q.id) : 0;
      pf_cf_occ[0][pf_bkt_rob(int'(pf_rob))]++; pf_cf_occ[1][pf_bkt_fill(int'(pf_fills))]++;
      pf_cf_rob_sum += int'(pf_rob); pf_cf_fill_sum += int'(pf_fills); pf_cf_wbo_sum += int'(pf_wbo);
      if (lk && pf_phit) pf_cf_phit++;
      pf_cf_far_sum += int'(pf_fills_ar); pf_cf_war_sum += int'(pf_wb_ar);
      pf_cf_mq_sum += int'(pf_mq); pf_cf_rh_sum += int'(pf_rh); pf_cf_wh_sum += int'(pf_wh);
      for (int k = 0; k < 7; k++) pf_hc_n[k] += longint'(pf_hc[k] - pf_hc_q[k]);
      if (pf_rob != 0) pf_cf_rob_ne++;
      if (pf_fills != 0) pf_cf_fill_ne++;
      if (pf_wbo != 0) pf_cf_wb_ne++;
      if (lk) begin
        if (`PF_CF.s2_fill) pf_cf_fill++; else if (!`PF_HITV) pf_cf_nofill++;
        if (`PF_CF.s2_vdirty) pf_cf_vict++;
        begin
          automatic int unsigned ix = int'(`PF_CF.s2_q.idx);
          pf_set_lk[own][ix]++; if (!`PF_HITV) pf_set_miss[ix]++; pf_set_tags[ix][int'(`PF_CF.s2_q.tag)] = 1;
          pf_set_way[ix][int'(`PF_CF.s2_way)]++;
        end
        pf_cf_any++; pf_cf_busy[own][lw ? 1 : 0]++;
        pf_cf_chk[own][lw ? 1 : 0][`PF_HITV ? 0 : (`PF_CF.s2_vdirty ? 2 : 1)]++;
      end
      if (`PF_CF.tag_ram_state == 2'd2 || `PF_CF.tag_ram_state == 2'd3) pf_cf_flush_cyc++;
      if (`PF_CF.invalid_valid) pf_cf_invv_cyc++;
      // CE request waiting at the cache input, by what is in the lookup
      if (dut.axim_ce_to_cache[0].ar_valid && !dut.axim_ce_to_cache[0].ar_ready) begin
        pf_ce_wait[0][pf_holder()]++;
      end
      if (dut.axim_ce_to_cache[0].aw_valid && !dut.axim_ce_to_cache[0].aw_ready) begin
        pf_ce_wait[1][pf_holder()]++;
      end
    end
  end

  always @(posedge axis_clk) if (perf_en && perf_run) begin
    pa_win_cyc++;
    // hbm_mux master side
    if (`PF_DRAM.ar_valid && `PF_DRAM.ar_ready) pf_hb_ar++; else if (`PF_DRAM.ar_valid) pf_hb_arst++;
    if (`PF_DRAM.aw_valid && `PF_DRAM.aw_ready) pf_hb_aw++; else if (`PF_DRAM.aw_valid) pf_hb_awst++;
    if (`PF_DRAM.w_valid && `PF_DRAM.w_ready)   pf_hb_w++;  else if (`PF_DRAM.w_valid)  pf_hb_wst++;
    if (`PF_DRAM.r_valid && `PF_DRAM.r_ready)   pf_hb_r++;  else if (`PF_DRAM.r_valid)  pf_hb_rst++;
    if (`PF_DRAM.b_valid && `PF_DRAM.b_ready)   pf_hb_bhs++;
    // desc_mux slave ports (CE 0, host 1, PW 2, PR 3) and the memory-side port
    if ((dut.axi_cdc2desc_mem.ar_valid && dut.axi_cdc2desc_mem.ar_ready) || (dut.axi_cdc2desc_mem.w_valid && dut.axi_cdc2desc_mem.w_ready)) pf_dmem_busy++;
    // packet reader / dm_control
    pf_pr_hist[int'(dut.pr_inst.inflight)]++;
    pf_al_hist[int'(`PF_DM.alloc_state)]++; pf_s3_hist[int'(`PF_DM.s3_state)]++; pf_cm_hist[int'(`PF_DM.cmpl_state)]++;
    if (dut.pw_invalid_valid && dut.pw_invalid_done) begin if (`PF_DM.s3_state == 3'd4) pf_inv_pre++; else pf_inv_post++; end
    // RX input / TX output
    if (lane_tvalid && rx_tready) pf_rx_beats++;
    else if (drv_valid && drv_first && !md_ready) pf_rx_blk_md++;
    else if (drv_valid && !rx_tready) pf_rx_blk_fifo++;
    else if (!drv_valid) pf_rx_idle++;
    if (tx_tvalid && tx_tready) pf_tx_beats++; else if (tx_tvalid) pf_tx_stall++;
  end

  for (genvar gp = 0; gp < 4; gp++) begin : gen_pa_dmux
    always @(posedge axis_clk) if (perf_en && perf_run) begin
      if (dut.axi_cdc2mux_desc[gp].ar_valid && dut.axi_cdc2mux_desc[gp].ar_ready) pf_dm_ar[gp]++; else if (dut.axi_cdc2mux_desc[gp].ar_valid) pf_dm_arw[gp]++;
      if (dut.axi_cdc2mux_desc[gp].aw_valid && dut.axi_cdc2mux_desc[gp].aw_ready) pf_dm_aw[gp]++; else if (dut.axi_cdc2mux_desc[gp].aw_valid) pf_dm_aww[gp]++;
      if (dut.axi_cdc2mux_desc[gp].r_valid && dut.axi_cdc2mux_desc[gp].r_ready) pf_dm_rb[gp]++;
    end
  end

  // ---------------------------------------------------------------- [E] packet latency and its stage split
  // Events are stored per ring slot (the PW and CE walk the 256-entry RX ring, the CE post and PR the 128-entry TX ring, all in order); the first TX beat
  // of the k-th packet belongs to RX slot k % 256 and TX slot k % 128. RX accept / presentation times are FIFOs (they run ahead of the ring).
  real pl_t_pwv [256], pl_t_ce [256], pl_t_post [128], pl_t_pr [128];
  real pl_acc_q[$], pl_in_q[$];
  real pl_s [6][$];      // 0 e2e (accept -> first TX beat), 1 RX->PW VALID, 2 VALID->CE sees, 3 CE handle->post, 4 post->PR VALID, 5 PR VALID->first TX beat
  real pl_off [$];       // offered (first beat presented) -> first TX beat
  longint unsigned pl_txk = 0;
  logic [31:0] pl_pw_aw_a = 0, pl_pr_a = 0; int pl_pr_beat = 0;
  bit pl_tx_in_pkt = 0, pl_pres = 0; real pl_pres_t;
  always @(posedge axis_clk) if (perf_en && axis_rstn) begin
    if (drv_valid && drv_first && !pl_pres) begin pl_pres = 1; pl_pres_t = $realtime; end
    if (md_valid) begin pl_in_q.push_back(pl_pres ? pl_pres_t : $realtime); pl_acc_q.push_back($realtime); pl_pres = 0; end
    // PW writes the VALID descriptor of slot (aw_addr - RX ring base) / 8
    if (dut.axim_pw_to_desc.aw_valid && dut.axim_pw_to_desc.aw_ready) pl_pw_aw_a = dut.axim_pw_to_desc.aw_addr;
    if (dut.axim_pw_to_desc.w_valid && dut.axim_pw_to_desc.w_ready) begin
      automatic desc_pkg::desc_t d; d = dut.axim_pw_to_desc.w_data;
      if (d.tag == desc_pkg::VALID) pl_t_pwv[((pl_pw_aw_a - 32'h400) >> 3) & 255] = $realtime;
    end
    // PR fetches a VALID TX descriptor (burst of sequential 8 B beats)
    if (dut.axim_pr_to_desc.ar_valid && dut.axim_pr_to_desc.ar_ready) begin pl_pr_a = dut.axim_pr_to_desc.ar_addr; pl_pr_beat = 0; end
    if (dut.axim_pr_to_desc.r_valid && dut.axim_pr_to_desc.r_ready) begin
      automatic desc_pkg::desc_t d; d = dut.axim_pr_to_desc.r_data;
      if (d.tag == desc_pkg::VALID) pl_t_pr[(((pl_pr_a - 32'hC00) >> 3) + pl_pr_beat) & 127] = $realtime;
      pl_pr_beat++;
    end
    // first TX beat of packet pl_txk
    if (tx_tvalid && tx_tready) begin
      if (!pl_tx_in_pkt) begin
        automatic int sl = int'(pl_txk % 256), st = int'(pl_txk % 128);   // RX slot, TX slot
        automatic real t = $realtime;
        if (pl_acc_q.size() > 0) begin
          automatic real ta = pl_acc_q.pop_front(), tin = pl_in_q.pop_front();
          if (perf_run) begin
            pl_s[0].push_back(t - ta); pl_off.push_back(t - tin);
            pl_s[1].push_back(pl_t_pwv[sl] - ta); pl_s[2].push_back(pl_t_ce[sl] - pl_t_pwv[sl]); pl_s[3].push_back(pl_t_post[st] - pl_t_ce[sl]);
            pl_s[4].push_back(pl_t_pr[st] - pl_t_post[st]); pl_s[5].push_back(t - pl_t_pr[st]);
          end
        end
        pl_txk++;
      end
      pl_tx_in_pkt = !tx_tlast;
    end
  end
  // CE-side events come from the perf probes (pf_n_valid: CE reads a VALID RX entry; pf_n_post: TX tag post; counted, since the CE walks the ring in order)
  always @(pf_n_valid) pl_t_ce[(pf_n_valid - 1) % 256] = $realtime;    // the CE handles the ring in order: k-th VALID <-> RX slot (k-1) % 256
  always @(pf_n_post)  pl_t_post[(pf_n_post - 1) % 128] = $realtime;

  function automatic string pl_stat(real q[$]);
    real s[$]; real sum = 0; int n = q.size();
    if (n == 0) return "n=0 min=0 avg=0 p99=0 max=0";
    s = q; s.sort();
    foreach (s[i]) sum += s[i];
    return $sformatf("n=%0d min=%0.1f avg=%0.1f p99=%0.1f max=%0.1f", n, s[0], sum / n, s[(n * 99 + 99) / 100 - 1], s[n-1]);
  endfunction

  // ---------------------------------------------------------------- report
  task automatic prof_report(string tag, int np);
    real tw = pa_t1 - pa_t0, cp = pp_cp, wc = real'(pa_win_cyc);
    real ccyc = 0;
    string s;
    longint unsigned txp = pa_tx_pk1 - pa_tx_pk0, txb = pa_tx_by1 - pa_tx_by0;
    longint unsigned cf_chk_t [3];
    for (int i = 0; i < NCLS; i++) ccyc += pc_cls[i];
    $display("PROF[%s] win: ns=%0.0f axis_cycles=%0.0f core_cycles=%0.0f ce_pkts=%0d tx_pkts=%0d tx_bytes=%0d rx_pkts=%0d core_ns=%0.3f",
             tag, tw, wc, ccyc, np, txp, txb, pa_rx_pk1 - pa_rx_pk0, cp);
    $display("PROF[%s] rate: tx_pps=%0.4e tx_gbps=%0.4f ce_pps=%0.4e", tag, txp / tw * 1e9, txb * 8.0 / tw, np / tw * 1e9);
    s = $sformatf("PROF[%s] ccls: ret=%0.2f flush=%0.2f rdhaz=%0.2f dref=%0.2f dunc=%0.2f iref=%0.2f store=%0.2f fence=%0.2f other=%0.2f retired=%0.2f fence_ret=%0.2f (core cycles/pkt)",
                  tag, real'(pc_cls[C_RET])/np, real'(pc_cls[C_FLUSH])/np, real'(pc_cls[C_RDHAZ])/np, real'(pc_cls[C_DREF])/np, real'(pc_cls[C_DUNC])/np,
                  real'(pc_cls[C_IREF])/np, real'(pc_cls[C_STORE])/np, real'(pc_cls[C_FENCE])/np, real'(pc_cls[C_OTHER])/np, real'(pc_retired)/np, real'(pc_fence_ret)/np);
    $display("%s", s);
    $display("PROF[%s] unc: rx_n=%0.2f rx_lat=%0.1f tx_n=%0.2f tx_lat=%0.1f odesc_n=%0.2f odesc_lat=%0.1f oth_n=%0.2f oth_lat=%0.1f (per pkt, latency core cycles AR valid->R last)",
             tag, real'(pe_ur_n[0])/np, pe_ur_n[0] ? pe_ur_lat[0]/pe_ur_n[0] : 0.0, real'(pe_ur_n[1])/np, pe_ur_n[1] ? pe_ur_lat[1]/pe_ur_n[1] : 0.0,
             real'(pe_ur_n[2])/np, pe_ur_n[2] ? pe_ur_lat[2]/pe_ur_n[2] : 0.0, real'(pe_ur_n[3])/np, pe_ur_n[3] ? pe_ur_lat[3]/pe_ur_n[3] : 0.0);
    $display("PROF[%s] st: txring_n=%0.2f txring_lat=%0.1f txring_max=%0.0f rxring_n=%0.2f rxring_lat=%0.1f odesc_n=%0.2f odesc_lat=%0.1f dram_n=%0.2f dram_lat=%0.1f tagpost_n=%0.2f tagpost_lat=%0.1f (per pkt, AW hs->B hs core cycles)",
             tag, real'(pe_st_n[0])/np, pe_st_n[0] ? pe_st_lat[0]/pe_st_n[0] : 0.0, pe_st_lat_max[0], real'(pe_st_n[1])/np, pe_st_n[1] ? pe_st_lat[1]/pe_st_n[1] : 0.0,
             real'(pe_st_n[2])/np, pe_st_n[2] ? pe_st_lat[2]/pe_st_n[2] : 0.0, real'(pe_st_n[3])/np, pe_st_n[3] ? pe_st_lat[3]/pe_st_n[3] : 0.0,
             real'(pe_st_tagpost_n)/np, pe_st_tagpost_n ? pe_st_tagpost_lat/pe_st_tagpost_n : 0.0);
    $display("PROF[%s] dcwhy: stack_cold=%0.2f stack_evicted=%0.2f stack_flushed=%0.2f stack_storeabs=%0.2f glob_cold=%0.2f glob_evicted=%0.2f glob_flushed=%0.2f glob_storeabs=%0.2f pkt_cold=%0.2f pkt_evicted=%0.2f pkt_flushed=%0.2f pkt_storeabs=%0.2f other=%0.2f flush_single=%0.2f flush_whole=%0.2f flush_dropped_line=%0.2f walk_spurious=%0.2f walk_cycles=%0.1f (D$ refills per pkt by class and reason; walk_cycles = core cycles/pkt with the D$ flusher busy)",
             tag, real'(pd_n[0][0])/np, real'(pd_n[0][1])/np, real'(pd_n[0][2])/np, real'(pd_n[0][3])/np, real'(pd_n[1][0])/np, real'(pd_n[1][1])/np, real'(pd_n[1][2])/np, real'(pd_n[1][3])/np,
             real'(pd_n[2][0])/np, real'(pd_n[2][1])/np, real'(pd_n[2][2])/np, real'(pd_n[2][3])/np, real'(pd_n[3][0]+pd_n[3][1]+pd_n[3][2]+pd_n[3][3])/np,
             real'(pd_fl_single)/np, real'(pd_fl_whole)/np, real'(pd_fl_coll)/np, real'(pd_walk_sp)/np, real'(pd_walk_cyc)/np);
    s = $sformatf("PROF[%s] dcevby: stack_by_stack=%0.2f stack_by_glob=%0.2f stack_by_pkt=%0.2f", tag, real'(pd_evby[0][0])/np, real'(pd_evby[0][1])/np, real'(pd_evby[0][2])/np);
    $display("%s", s);
    s = $sformatf("PROF[%s] dcidx (D$ index:refills/pkt:class[S stack G glob P pkt]:reasons c/e/f/s):", tag);
    for (int i = 0; i < PF_DC_NSET; i++) begin
      automatic longint unsigned tot = pd_idx[i][0] + pd_idx[i][1] + pd_idx[i][2] + pd_idx[i][3];
      if (tot > 0) s = {s, $sformatf(" %02h:%0.2f:%s:%0d/%0d/%0d/%0d", i, real'(tot)/np, (pd_idx_cls[i][0] >= pd_idx_cls[i][2] && pd_idx_cls[i][0] >= pd_idx_cls[i][1]) ? "S" : (pd_idx_cls[i][1] >= pd_idx_cls[i][2]) ? "G" : "P",
                        pd_idx[i][0], pd_idx[i][1], pd_idx[i][2], pd_idx[i][3])};
    end
    $display("%s", s);
    $display("PROF[%s] ifetch: n=%0.3f lat=%0.1f (per pkt, core cycles)", tag, real'(pe_ir_n)/np, pe_ir_n ? pe_ir_lat/pe_ir_n : 0.0);
    if (EC) begin
      $display("PROF[%s] cf: busy=%0.4f i_rd=%0.4f i_wr=%0.4f d_rd=%0.4f d_wr=%0.4f pw_rd=%0.4f pw_wr=%0.4f inval_cyc=%0.4f flush_cyc=%0.4f (fraction of window axis cycles; i/d = CE I$/D$, pw = PW+PR)",
               tag, pf_cf_any/wc, pf_cf_busy[0][0]/wc, pf_cf_busy[0][1]/wc, pf_cf_busy[1][0]/wc, pf_cf_busy[1][1]/wc, pf_cf_busy[2][0]/wc, pf_cf_busy[2][1]/wc, pf_cf_invv_cyc/wc, pf_cf_flush_cyc/wc);
      for (int o = 0; o < 3; o++) for (int r = 0; r < 2; r++)
        $display("PROF[%s] cfchk: owner=%s rw=%s hit=%0.3f miss_clean=%0.3f miss_dirty=%0.3f (per pkt)", tag, (o == 0) ? "I" : (o == 1) ? "D" : "PW", r ? "wr" : "rd",
                 real'(pf_cf_chk[o][r][0])/np, real'(pf_cf_chk[o][r][1])/np, real'(pf_cf_chk[o][r][2])/np);
      s = $sformatf("PROF[%s] cfocc:", tag);
      for (int r = 0; r < 2; r++) for (int st = 1; st < 9; st++) s = {s, $sformatf(" %s%0d=%0.4f", r ? "w" : "r", st, (r ? pf_cf_occ[1][st] : pf_cf_occ[0][st]) / wc)};
      $display("%s (v2: r = rob_cnt bucket 0,1-3,4-7,8-15,16-31,32-47,48-63,64; w = fills_out bucket 0,1-3,4-7,8-11,12-15,16-23,24-31,32)", s);
      $display("PROF[%s] cfdepth: rob=%0.2f fills=%0.2f wb=%0.2f rob_ne=%0.4f fill_ne=%0.4f wb_ne=%0.4f (average credits in use; *_ne = fraction of window cycles with rob_cnt/fills_out/wb_out > 0)",
               tag, pf_cf_rob_sum/wc, pf_cf_fill_sum/wc, pf_cf_wbo_sum/wc, pf_cf_rob_ne/wc, pf_cf_fill_ne/wc, pf_cf_wb_ne/wc);
      $display("PROF[%s] cffill: fill=%0.3f nofill=%0.3f victim=%0.3f (per pkt: lookups that issue a line fill, misses without fill = full-line write skip, dirty victims = write-backs)",
               tag, real'(pf_cf_fill)/np, real'(pf_cf_nofill)/np, real'(pf_cf_vict)/np);
      if (PF_OOO) begin
        $display("PROF[%s] cfv3: phit=%0.3f fills_ar=%0.2f wb_ar=%0.2f mq_avg=%0.2f rh_avg=%0.2f wh_avg=%0.2f hit_direct=%0.3f hit_hq=%0.3f hit_mq_phit=%0.3f hit_mq_id=%0.3f hit_mq_full=%0.3f hit_mq_id_parked_pend=%0.3f hit_not_direct=%0.3f (phit = lookups that hit a pending line, per pkt, included in the hit class of cfchk; fills_ar / wb_ar = scheduler fills_out / wb_out: ARs in flight / write-backs not B-acked, average; mq / rh / wh = queue occupancy averages; hit_* = scheduler cnt_hit_* per pkt: direct = S3 direct path, hq = to RH/WH, mq_phit = to MQ because the line is pending, mq_id = to MQ behind a same-id miss, mq_full = to MQ because RH/WH was full, mq_id_parked_pend = id-parked and pending, not_direct = all hits that did not go direct)",
                 tag, real'(pf_cf_phit)/np, pf_cf_far_sum/wc, pf_cf_war_sum/wc, pf_cf_mq_sum/wc, pf_cf_rh_sum/wc, pf_cf_wh_sum/wc,
                 real'(pf_hc_n[0])/np, real'(pf_hc_n[1])/np, real'(pf_hc_n[2])/np, real'(pf_hc_n[3])/np, real'(pf_hc_n[4])/np, real'(pf_hc_n[6])/np, real'(pf_hc_n[5])/np);
        $display("PROF[%s] cfadm: fills_adm=%0.2f wb_adm=%0.2f (average, v2-comparable: same as cfdepth fills / wb in OOO mode)", tag, pf_cf_fill_sum/wc, pf_cf_wbo_sum/wc);
      end
      begin   // cfsets: how much of the cache the window touched (per-set table in cfsets_<tag>.txt)
        int t_all = 0, t_own [3] = '{0, 0, 0}, mt = 0, n90 = 0, fd, wu_max = 0; longint unsigned lk_sum = 0, acc = 0, ms = 0, ms_multi = 0; real tg_sum = 0, wu_sum = 0;
        longint unsigned lk_s [$];
        for (int i = 0; i < PF_NSET; i++) begin
          longint unsigned l = pf_set_lk[0][i] + pf_set_lk[1][i] + pf_set_lk[2][i];
          if (l) begin
            int wu = 0;
            t_all++; tg_sum += pf_set_tags[i].num(); if (pf_set_tags[i].num() > mt) mt = pf_set_tags[i].num();
            for (int w = 0; w < cache_ss_pkg::CACHE_WAYS; w++) if (pf_set_way[i][w] != 0) wu++;
            wu_sum += wu; if (wu > wu_max) wu_max = wu;
          end
          for (int o = 0; o < 3; o++) if (pf_set_lk[o][i]) t_own[o]++;
          lk_sum += l; lk_s.push_back(l); ms += pf_set_miss[i]; if (pf_set_tags[i].num() > 1) ms_multi += pf_set_miss[i];
        end
        lk_s.rsort(); foreach (lk_s[i]) begin if (acc * 10 >= lk_sum * 9) break; acc += lk_s[i]; n90++; end
        $display("PROF[%s] cfsets: nsets=%0d line=%0d touched=%0d frac=%0.4f i=%0d d=%0d pw=%0d tags_avg=%0.2f tags_max=%0d sets90=%0d miss=%0d miss_multitag=%0d ways=%0d ways_used_avg=%0.2f ways_used_max=%0d (sets with >=1 lookup in the window; tags = distinct tags per touched set; sets90 = fewest sets holding 90%% of lookups; ways = associativity, ways_used = distinct ways looked up per touched set)",
                 tag, PF_NSET, L, t_all, real'(t_all) / PF_NSET, t_own[0], t_own[1], t_own[2], t_all ? tg_sum / t_all : 0.0, mt, n90, ms, ms_multi,
                 cache_ss_pkg::CACHE_WAYS, t_all ? wu_sum / t_all : 0.0, wu_max);
        fd = $fopen($sformatf("cfsets_%s.txt", tag), "w");
        if (fd) begin
          $fdisplay(fd, "# set lk_i lk_d lk_pw miss lk_w0..lk_w%0d ntags tags(hex, line address = {tag, set ^ fold(tag), %0d'b0}; set = hashed index, fold = cache_ss_pkg::cache_fold_tag, hash %0d; lk_w* = lookups per way, %0d ways)", cache_ss_pkg::CACHE_WAYS - 1, $clog2(L), cache_ss_pkg::CACHE_INDEX_HASH, cache_ss_pkg::CACHE_WAYS);
          for (int i = 0; i < PF_NSET; i++) begin
            string ts = "", ws = "";
            foreach (pf_set_tags[i][t]) ts = {ts, $sformatf(" %0h", t)};
            for (int w = 0; w < cache_ss_pkg::CACHE_WAYS; w++) ws = {ws, $sformatf(" %0d", pf_set_way[i][w])};
            $fdisplay(fd, "%0d %0d %0d %0d %0d%s %0d%s", i, pf_set_lk[0][i], pf_set_lk[1][i], pf_set_lk[2][i], pf_set_miss[i], ws, pf_set_tags[i].num(), ts);
          end
          $fclose(fd);
        end
      end
      $display("PROF[%s] cewait: ar_idle=%0.2f ar_pw=%0.2f ar_ce=%0.2f ar_inv=%0.2f aw_idle=%0.2f aw_pw=%0.2f aw_ce=%0.2f aw_inv=%0.2f (CE request waiting at cache input, axis cycles/pkt: _idle = filter not accepting: credits or hazard, _pw/_ce = filter accepts a PW/PR / CE request, _inv = flush or invalidation)",
               tag, real'(pf_ce_wait[0][0])/np, real'(pf_ce_wait[0][1])/np, real'(pf_ce_wait[0][2])/np, real'(pf_ce_wait[0][3])/np,
               real'(pf_ce_wait[1][0])/np, real'(pf_ce_wait[1][1])/np, real'(pf_ce_wait[1][2])/np, real'(pf_ce_wait[1][3])/np);
    end
    $display("PROF[%s] hbm: ar=%0.4f aw=%0.4f w=%0.4f r=%0.4f b=%0.4f ar_stall=%0.4f aw_stall=%0.4f w_stall=%0.4f r_stall=%0.4f (beats or stall cycles per window cycle; per pkt ar=%0.2f aw=%0.2f w=%0.2f r=%0.2f)",
             tag, pf_hb_ar/wc, pf_hb_aw/wc, pf_hb_w/wc, pf_hb_r/wc, pf_hb_bhs/wc, pf_hb_arst/wc, pf_hb_awst/wc, pf_hb_wst/wc, pf_hb_rst/wc,
             real'(pf_hb_ar)/np, real'(pf_hb_aw)/np, real'(pf_hb_w)/np, real'(pf_hb_r)/np);
    $display("PROF[%s] dmux: ce_ar=%0.2f ce_aw=%0.2f ce_arw=%0.2f ce_aww=%0.2f host_ar=%0.2f host_aw=%0.2f pw_ar=%0.2f pw_aw=%0.2f pw_arw=%0.2f pw_aww=%0.2f pr_ar=%0.2f pr_aw=%0.2f pr_arw=%0.2f pr_aww=%0.2f mem_busy=%0.4f (grants per pkt, wait cycles per pkt, mem_busy = fraction of cycles)",
             tag, real'(pf_dm_ar[0])/np, real'(pf_dm_aw[0])/np, real'(pf_dm_arw[0])/np, real'(pf_dm_aww[0])/np, real'(pf_dm_ar[1])/np, real'(pf_dm_aw[1])/np,
             real'(pf_dm_ar[2])/np, real'(pf_dm_aw[2])/np, real'(pf_dm_arw[2])/np, real'(pf_dm_aww[2])/np,
             real'(pf_dm_ar[3])/np, real'(pf_dm_aw[3])/np, real'(pf_dm_arw[3])/np, real'(pf_dm_aww[3])/np, pf_dmem_busy/wc);
    s = $sformatf("PROF[%s] prhist:", tag);
    for (int i = 0; i <= 32; i++) s = {s, $sformatf(" %0d", pf_pr_hist[i])};
    $display("%s (window cycles with k packets in flight, k=0..32)", s);
    $display("PROF[%s] dmctl: alloc_busy=%0.4f alloc_poll=%0.4f s3_idle=%0.4f s3_prep=%0.4f s3_cmd=%0.4f s3_preinv=%0.4f s3_stream=%0.4f cmpl_busy=%0.4f cmpl_sts=%0.4f cmpl_inv=%0.4f cmpl_wr=%0.4f alloc_backoff=%0.4f (fractions of window cycles)",
             tag, (pf_al_hist[2] + pf_al_hist[3] + pf_al_hist[4] + pf_al_hist[5]) / wc, (pf_al_hist[0] + pf_al_hist[1]) / wc, pf_s3_hist[0]/wc, (pf_s3_hist[1] + pf_s3_hist[2])/wc, pf_s3_hist[3]/wc, pf_s3_hist[4]/wc, pf_s3_hist[5]/wc,
             1.0 - pf_cm_hist[0]/wc, pf_cm_hist[1]/wc, pf_cm_hist[2]/wc, (pf_cm_hist[3] + pf_cm_hist[4] + pf_cm_hist[5])/wc, pf_al_hist[6]/wc);
    $display("PROF[%s] rxtx: rx_beats=%0.4f rx_blk_md=%0.4f rx_blk_fifo=%0.4f rx_idle=%0.4f tx_beats=%0.4f tx_stall=%0.4f inv_pre_per_pkt=%0.2f inv_post_per_pkt=%0.2f (fractions of window cycles)",
             tag, pf_rx_beats/wc, pf_rx_blk_md/wc, pf_rx_blk_fifo/wc, pf_rx_idle/wc, pf_tx_beats/wc, pf_tx_stall/wc, real'(pf_inv_pre)/np, real'(pf_inv_post)/np);
    $display("PROF[%s] lat_e2e: %s (ns, lane first-beat accepted -> first TX beat)", tag, pl_stat(pl_s[0]));
    $display("PROF[%s] lat_off: %s (ns, first beat presented -> first TX beat)", tag, pl_stat(pl_off));
    $display("PROF[%s] lat_rx2pw: %s (ns)", tag, pl_stat(pl_s[1]));
    $display("PROF[%s] lat_pw2ce: %s (ns, PW VALID write -> CE reads the VALID tag)", tag, pl_stat(pl_s[2]));
    $display("PROF[%s] lat_ce: %s (ns, CE sees VALID -> TX post)", tag, pl_stat(pl_s[3]));
    $display("PROF[%s] lat_post2pr: %s (ns, CE TX post -> PR fetches the VALID TX entry)", tag, pl_stat(pl_s[4]));
    $display("PROF[%s] lat_pr2tx: %s (ns, PR fetch -> first TX beat)", tag, pl_stat(pl_s[5]));
  endtask
