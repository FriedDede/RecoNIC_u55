// tb_cache_order_bind.svh: instance of cache_order_checker in tb_cache_subsystem (only with -D CACHE_ORDER_CHK_BIND, i.e. run_tb_cache_subsystem.sh -B, and OOO_EN=1).
// Included inside the module tb_cache_subsystem (after tb_cache_subsystem_ooo.svh). Names: scheduler ports / probes of cache_sched_ooo (V3_SCH, CONFIRMED paths).
//   s3_*         inputs of the scheduler (S3 bundle of cache_filter); s3_line is computed here: {s3_tag, unhash(s3_tag, s3_set)} << OB
//   widths: GSEQ_W 16 (GW), SEQ_W 8 (L_SEQ_W of OOO) are literals (a hierarchical $bits is not a constant)
//   s3_wbseq     ASSUMED = s3_dec_b (the wb sequence of a dirty-victim entry, cache_filter.sv: s3_wbseq_new = vdirty ? dec_b : k1)
//   gseq         ASSUMED = the gseq assigned to the S3 entry of this cycle (check once: the S3 event of the first request must show gseq 0 / the checker's O-GSEQ flags a +1 shift)
//   s3_route / s3_direct / gnt_src / gnt_direct: design encoding 0 none, 1 RH, 2 WH, 3 MQ; the direct bits are being added by the RTL author
`ifdef CACHE_ORDER_CHK_BIND
  function automatic logic [31:0] oc_line(logic [31:0] tag, logic [31:0] set);
    logic [15:0] ix = 16'(cache_ss_pkg::cache_idx_unhash(tag, 16'(set), IB));
    return (tag << (OB + IB)) | (32'(ix[IB-1:0]) << OB);
  endfunction
  cache_order_checker #(.L(L), .ID_W(IDW), .SET_W(IB), .WAY_W((WAYS > 1) ? $clog2(WAYS) : 1), .GSEQ_W(16), .SEQ_W(8)) order_chk_inst (
    .aclk(clk), .aresetn(rstn),
    .s3_valid(`V3_SCH.s3_v), .s3_gseq(`V3_SCH.gseq), .s3_id(`V3_SCH.s3_id), .s3_is_wr(`V3_SCH.s3_is_wr),
    .s3_set(`V3_SCH.s3_set), .s3_way(`V3_SCH.s3_way), .s3_line(oc_line(32'(`V3_SCH.s3_tag), 32'(`V3_SCH.s3_set))),
    .s3_hit(`V3_SCH.s3_hit), .s3_phit(`V3_SCH.s3_phit), .s3_fill(`V3_SCH.s3_fill), .s3_fullw(`V3_SCH.s3_fullw), .s3_vd(`V3_SCH.s3_vd),
    .s3_wbseq(`V3_SCH.s3_dec_b), .s3_route(`V3_SCH.s3_route), .s3_direct(`V3_SCH.s3_direct),
    .gnt_valid(`V3_SCH.gnt_valid), .gnt_gseq(`V3_SCH.gnt_gseq), .gnt_id(`V3_SCH.gnt_id), .gnt_is_wr(`V3_SCH.gnt_is_wr),
    .gnt_fill(`V3_SCH.gnt_fill), .gnt_vd(`V3_SCH.gnt_vd), .gnt_set(`V3_SCH.gnt_set), .gnt_way(`V3_SCH.gnt_way),
    .gnt_src(`V3_SCH.gnt_src), .gnt_direct(`V3_SCH.gnt_direct),
    .m_ar_valid(m_axi_mem.ar_valid), .m_ar_ready(m_axi_mem.ar_ready), .m_ar_addr(m_axi_mem.ar_addr),
    .m_aw_valid(m_axi_mem.aw_valid), .m_aw_ready(m_axi_mem.aw_ready), .m_aw_addr(m_axi_mem.aw_addr),
    .m_b_valid(m_axi_mem.b_valid),   .m_b_ready(m_axi_mem.b_ready)
  );
`endif
