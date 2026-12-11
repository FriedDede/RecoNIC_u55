`timescale 1ns / 1ps

// Width functions of the lane cache out-of-order scheduler (doc/uarch_cache_v3.md §1, §7.1).
// cache_sched_ooo uses them as parameter defaults for its port widths. The layouts in cache_ooo_qt.svh are the
// definition; every module asserts that its payload width equals qw_f(...) with the same arguments.
package cache_ooo_pkg;

    localparam int unsigned GSEQ_BITS = 16;            // lead decision Q1 (2026-12-10)

    // beat index bits of a line, at least 1 (cache_ss_pkg DATA_WIDTH: bytes per beat = DATA_WIDTH / 8)
    function automatic int unsigned f_bb(input int unsigned offset_bits, input int unsigned data_width);
        int unsigned b;
        b = offset_bits - $clog2(data_width / 8);
        return (b < 1) ? 1 : b;
    endfunction

    // beats per line
    function automatic int unsigned f_bpl(input int unsigned offset_bits, input int unsigned data_width);
        return 1 << (offset_bits - $clog2(data_width / 8));
    endfunction

    function automatic int unsigned f_wayw(input int unsigned ways);
        int unsigned w;
        w = $clog2(ways);
        return (w < 1) ? 1 : w;
    endfunction

    function automatic int unsigned f_seqw(input int unsigned n_mq, input int unsigned n_mshr);
        return $clog2(n_mq + n_mshr) + 1;
    endfunction

    function automatic int unsigned f_wsw(input int unsigned n_wr);
        return (n_wr > 1) ? $clog2(n_wr) : 1;
    endfunction

    // ooo_q_t width (field order in cache_ooo_qt.svh)
    function automatic int unsigned f_qw(input int unsigned id_w, input int unsigned ib, input int unsigned tb,
                                         input int unsigned bb, input int unsigned wayw, input int unsigned seqw,
                                         input int unsigned wsw);
        return 1 + id_w + 1 + ib + wayw + tb + tb + 1 + 1 + 1 + 1 + 1 + bb + bb + bb + bb + wsw + seqw + GSEQ_BITS + 1 + 1;
    endfunction

    // MQ scan entry {line, fill, wait_v, wait_seq}
    function automatic int unsigned f_scw(input int unsigned line_w, input int unsigned seqw);
        return line_w + 2 + seqw;
    endfunction

    // fb_unclaimed width (signed)
    function automatic int unsigned f_fbw(input int unsigned n_mshr, input int unsigned bpl);
        return $clog2(n_mshr * bpl) + 2;
    endfunction

endpackage
