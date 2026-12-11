`timescale 1ns/1ps
// tb_cache_order_chk_selftest: unit test of cache_order_checker / cache_hbm_order_mon with synthetic event streams.
// Each case: a legal stream must give 0 errors, each illegal stream the expected error count. Run: run_order_chk_selftest.sh
module tb_cache_order_chk_selftest;
  logic aclk = 0, aresetn = 0;
  always #2 aclk = ~aclk;
  logic s3_valid = 0; logic [15:0] s3_gseq = 0; logic [3:0] s3_id = 0; logic s3_is_wr = 0; logic [8:0] s3_set = 0; logic [1:0] s3_way = 0;
  logic [31:0] s3_line = 0; logic s3_hit = 0, s3_phit = 0, s3_fill = 0, s3_fullw = 0, s3_vd = 0; logic [7:0] s3_wbseq = 0; logic [1:0] s3_route = 0; logic s3_direct = 0, gnt_direct = 0;
  logic gnt_valid = 0; logic [15:0] gnt_gseq = 0; logic [3:0] gnt_id = 0; logic gnt_is_wr = 0, gnt_fill = 0, gnt_vd = 0; logic [8:0] gnt_set = 0; logic [1:0] gnt_way = 0, gnt_src = 0;
  logic ar_v = 0, ar_r = 1, aw_v = 0, aw_r = 1, b_v = 0, b_r = 1; logic [31:0] ar_a = 0, aw_a = 0;

  cache_order_checker #(.L(64), .ID_W(4), .SET_W(9), .WAY_W(2)) chk (
    .aclk, .aresetn, .s3_valid, .s3_gseq, .s3_id, .s3_is_wr, .s3_set, .s3_way, .s3_line, .s3_hit, .s3_phit, .s3_fill, .s3_fullw, .s3_vd, .s3_wbseq, .s3_route, .s3_direct,
    .gnt_valid, .gnt_gseq, .gnt_id, .gnt_is_wr, .gnt_fill, .gnt_vd, .gnt_set, .gnt_way, .gnt_src, .gnt_direct,
    .m_ar_valid(ar_v), .m_ar_ready(ar_r), .m_ar_addr(ar_a), .m_aw_valid(aw_v), .m_aw_ready(aw_r), .m_aw_addr(aw_a), .m_b_valid(b_v), .m_b_ready(b_r));

  int fails = 0; int g = 0; int seq = 0;
  // an S3 event: dir, id, set, way, kind (0 hit, 1 fill miss, 2 vd fill miss, 3 phit, 4 fullw clean)
  task automatic s3(bit wr, int id, int set, int way, int kind, int route = 0);
    @(negedge aclk);
    s3_valid = 1; s3_gseq = 16'(g); s3_id = 4'(id); s3_is_wr = wr; s3_set = 9'(set); s3_way = 2'(way); s3_line = 32'(set * 64 + way * 'h10000);
    s3_hit = (kind == 0); s3_phit = (kind == 3); s3_fill = (kind == 1 || kind == 2); s3_fullw = (kind == 4); s3_vd = (kind == 2); s3_wbseq = 8'(seq); s3_route = 2'(route == 3 ? 1 : 3); s3_direct = (route == 3);
    if (kind == 2) seq++;
    g++;
    @(negedge aclk); s3_valid = 0; s3_direct = 0;
  endtask
  task automatic gnt(int gs, bit wr, int id, int set, int way, bit fill, bit vd, int src = 0);
    @(negedge aclk);
    gnt_valid = 1; gnt_gseq = 16'(gs); gnt_id = 4'(id); gnt_is_wr = wr; gnt_set = 9'(set); gnt_way = 2'(way); gnt_fill = fill; gnt_vd = vd; gnt_src = 2'(src == 3 ? 1 : 3); gnt_direct = (src == 3);
    @(negedge aclk); gnt_valid = 0; gnt_direct = 0;
  endtask
  task automatic ar(int set, int way);
    @(negedge aclk); ar_v = 1; ar_a = 32'(set * 64 + way * 'h10000); @(negedge aclk); ar_v = 0;
  endtask
  task automatic aw(int set, int way);
    @(negedge aclk); aw_v = 1; aw_a = 32'(set * 64 + way * 'h10000); @(negedge aclk); aw_v = 0;
  endtask
  task automatic bb();
    @(negedge aclk); b_v = 1; @(negedge aclk); b_v = 0;
  endtask
  task automatic new_case(string nm);
    aresetn = 0; g = 0; seq = 0; repeat (3) @(negedge aclk); aresetn = 1; @(negedge aclk);
    chk.err_count = 0; chk.hbm_mon_inst.err_count = 0; $display("case %s", nm);
  endtask
  task automatic expect_err(string nm, int lo, int hi);
    int n;
    repeat (3) @(negedge aclk);
    n = chk.err_count + chk.hbm_mon_inst.err_count;
    if (n < lo || n > hi) begin fails++; $display("SELFTEST FAIL %s: %0d errors, expected %0d..%0d", nm, n, lo, hi); end
    else $display("SELFTEST ok   %s: %0d errors (expected %0d..%0d)", nm, n, lo, hi);
  endtask

  initial begin
    repeat (4) @(negedge aclk);
    // ---- legal: out-of-order across ids, different slots, reads of one slot
    new_case("legal_ooo");
    s3(0, 1, 10, 0, 1);              // g0 id1 read miss fill (slot 10/0)
    s3(0, 2, 11, 0, 0, 3);           // g1 id2 read hit direct
    s3(1, 3, 12, 1, 0);              // g2 id3 write hit
    s3(0, 4, 13, 0, 0);              // g3 id4 read hit, same line as nothing
    ar(10, 0);
    gnt(1, 0, 2, 11, 0, 0, 0, 3);    // hit overtakes the miss: legal (other id, other slot)
    gnt(3, 0, 4, 13, 0, 0, 0, 1);
    gnt(2, 1, 3, 12, 1, 0, 0, 2);
    gnt(0, 0, 1, 10, 0, 1, 0, 0);
    expect_err("legal_ooo", 0, 0);
    chk.assert_drained("legal_ooo"); expect_err("legal_ooo_drained", 0, 0);
    // ---- legal: two read hits to the same slot, any order (neither writes nor misses)
    new_case("legal_rr_slot");
    s3(0, 1, 20, 0, 0); s3(0, 2, 20, 0, 0);
    gnt(1, 0, 2, 20, 0, 0, 0); gnt(0, 0, 1, 20, 0, 0, 0);
    expect_err("legal_rr_slot", 0, 0);
    // ---- illegal: same id, younger first
    new_case("bad_id_order");
    s3(0, 5, 30, 0, 0); s3(0, 5, 31, 0, 0);
    gnt(1, 0, 5, 31, 0, 0, 0);
    expect_err("bad_id_order", 1, 1);
    // ---- same id different dir is independent
    new_case("legal_id_dir");
    s3(0, 5, 30, 0, 0); s3(1, 5, 31, 0, 0);
    gnt(1, 1, 5, 31, 0, 0, 0); gnt(0, 0, 5, 30, 0, 0, 0);
    expect_err("legal_id_dir", 0, 0);
    // ---- illegal: write overtakes an older read of the same slot (WAR); read overtakes older write (RAW)
    new_case("bad_slot_war");
    s3(0, 1, 40, 2, 0); s3(1, 2, 40, 2, 0);
    gnt(1, 1, 2, 40, 2, 0, 0);
    expect_err("bad_slot_war", 1, 1);
    new_case("bad_slot_raw");
    s3(1, 1, 41, 2, 0); s3(0, 2, 41, 2, 0);
    gnt(1, 0, 2, 41, 2, 0, 0);
    expect_err("bad_slot_raw", 1, 1);
    // ---- illegal: hit overtakes an older miss of the same slot (phit after fill)
    new_case("bad_slot_miss");
    s3(0, 1, 42, 1, 1); s3(0, 2, 42, 1, 3);
    gnt(1, 0, 2, 42, 1, 0, 0);
    expect_err("bad_slot_miss", 1, 1);
    // ---- illegal: fills granted in another order than their ARs
    new_case("bad_fill_order");
    s3(0, 1, 50, 0, 1); s3(0, 2, 51, 0, 1);
    ar(50, 0); ar(51, 0);
    gnt(1, 0, 2, 51, 0, 1, 0);
    expect_err("bad_fill_order", 1, 1);
    // ---- illegal: fill granted before its AR
    new_case("bad_fill_before_ar");
    s3(0, 1, 52, 0, 1);
    gnt(0, 0, 1, 52, 0, 1, 0);
    expect_err("bad_fill_before_ar", 1, 1);
    // ---- vd order: legal in order, illegal swapped (global and per set)
    new_case("legal_vd");
    s3(0, 1, 60, 0, 2); s3(0, 2, 60, 1, 2);
    ar(60, 0); ar(60, 1);
    gnt(0, 0, 1, 60, 0, 1, 1); gnt(1, 0, 2, 60, 1, 1, 1);
    expect_err("legal_vd", 0, 0);
    new_case("bad_vd_swap");
    s3(0, 1, 61, 0, 2); s3(0, 2, 61, 1, 2);
    ar(61, 0); ar(61, 1);
    gnt(1, 0, 2, 61, 1, 1, 1);
    expect_err("bad_vd_swap", 3, 4);       // O-ID not (different ids); O-VD-SET, O-VD-SEQ, O-FILL (AR order) ...
    // ---- payload mismatch, double grant, gseq gap
    new_case("bad_payload");
    s3(0, 1, 62, 0, 0);
    gnt(0, 0, 2, 62, 0, 0, 0);
    expect_err("bad_payload", 1, 1);
    new_case("bad_double_grant");
    s3(0, 1, 63, 0, 0);
    gnt(0, 0, 1, 63, 0, 0, 0); gnt(0, 0, 1, 63, 0, 0, 0);
    expect_err("bad_double_grant", 1, 1);
    new_case("bad_gseq_gap");
    s3(0, 1, 64, 0, 0); g++; s3(0, 1, 65, 0, 0);
    expect_err("bad_gseq_gap", 1, 1);
    new_case("bad_direct_miss");
    s3(0, 1, 66, 0, 1, 3);
    expect_err("bad_direct_miss", 1, 1);
    // ---- drain: an S3 entry never granted
    new_case("bad_drain");
    s3(0, 1, 67, 0, 0);
    chk.assert_drained("bad_drain"); expect_err("bad_drain", 1, 1);
    // ---- HBM: AR to a line with an open AW
    new_case("bad_hbm_ar_after_aw");
    aw(70, 0); ar(70, 0);
    expect_err("bad_hbm_ar_after_aw", 1, 1);
    new_case("legal_hbm_ar_after_b");
    aw(71, 0); bb(); ar(71, 0); ar(72, 0); aw(72, 0); bb();
    expect_err("legal_hbm_ar_after_b", 0, 0);
    if (fails == 0) $display("TEST PASSED"); else $display("TEST FAILED: %0d selftest cases", fails);
    $finish;
  end
  initial begin #2000000; $display("TEST FAILED: watchdog"); $finish; end
endmodule
