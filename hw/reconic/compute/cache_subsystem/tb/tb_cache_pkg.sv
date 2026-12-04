`timescale 1ns/1ps
// tb_cache_pkg: shared helpers of tb_cache_subsystem / tb_cache_hbm_model (error counting, data pattern)
package tb_cache_pkg;
  int unsigned err_cnt  = 0;    // all errors since the start
  int unsigned test_err = 0;    // errors of the running test
  int unsigned err_print_max = 25;

  function automatic void tb_err(string s);
    err_cnt++; test_err++;
    if (test_err <= err_print_max) $display("TBERR [%0t] %s", $time, s);
  endfunction

  // initial content of the memory behind the cache: 64 B word number k -> 512 bit pseudo-random pattern
  function automatic logic [511:0] pat_word(longint unsigned k);
    logic [511:0] v;
    logic [31:0] x;
    for (int i = 0; i < 16; i++) begin
      x = 32'(k) * 32'h9E3779B1 + 32'(i) * 32'h85EBCA6B + 32'(k >> 32) + 32'h1234_5678;
      x = x ^ (x >> 16); x = x * 32'h7FEB352D; x = x ^ (x >> 15); x = x * 32'h846CA68B; x = x ^ (x >> 16);
      v[i*32 +: 32] = x;
    end
    return v;
  endfunction
endpackage
