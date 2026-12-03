// pr_desc_mem: behavioural descriptor memory for the packet_reader testbench (uarch_pw_pr T3). Simulation only.
//
// AXI4 slave, 64-bit data, zero-initialised 4 KB (word index = addr[11:3]), INCR read bursts of 8-byte beats,
// single-beat writes. Parametric read latency (AR hs -> first R) and write latency (W hs -> B), random
// ready/gap knobs.
//
// MAX_W_TRANS = 1 behaviour (uarch §2.1): AWREADY is only given while no accepted AW still waits for its W
// beat, and WREADY only while an accepted AW waits. A master that holds W until B, or sends W before its AW
// handshake, therefore stalls (the testbench assertions flag it). B responses are queued and never block a new AW
// (up to max_b_out outstanding).
//
// Second master (other_pct): with this probability per cycle, while the write channel is idle, a write of another
// master takes the single write slot for other_hold cycles (AWREADY low); the write goes to a scratch word.
//
// Backdoor functions for the CE model: wr32, rd64, clear. One-shot read-error injection per beat address.
`timescale 1ns/1ps

module pr_desc_mem (
  input logic aclk,
  input logic aresetn,
  AXI_BUS.Slave s_axi
);

  // Configuration (testbench writes these hierarchically)
  int ar_ready_pct = 100;
  int aw_ready_pct = 100;
  int w_ready_pct  = 100;
  int rd_lat_min   = 0;
  int rd_lat_max   = 0;
  int wr_lat_min   = 0;
  int wr_lat_max   = 0;
  int r_gap_pct    = 0;
  int max_b_out    = 64;
  int other_pct    = 0;
  int other_hold   = 4;
  int b_err_count  = 0;      // next n B responses are SLVERR
  bit hold_b       = 1'b0;
  bit r_err_en     = 1'b1;

  // Statistics
  longint ar_cnt, r_cnt, aw_cnt, w_cnt, b_cnt, other_cnt;
  int     b_out, b_out_max;
  int     errors;

  logic [63:0] mem [512];
  logic [1:0]  r_err_map [int unsigned];   // byte address of a beat -> resp (one-shot)

  function automatic void wr32(int unsigned a, logic [31:0] v);
    int unsigned w = int'(a[11:3]);
    if (a[2]) mem[w][63:32] = v;
    else      mem[w][31:0]  = v;
  endfunction

  function automatic logic [63:0] rd64(int unsigned a);
    return mem[int'(a[11:3])];
  endfunction

  function automatic void clear();
    for (int i = 0; i < 512; i++) mem[i] = '0;
    r_err_map.delete();
  endfunction

  function automatic void mem_err(string s);
    errors++;
    if (errors <= 50) $display("[%0t] DESC_MEM ERROR: %s", $time, s);
  endfunction

  typedef struct {
    int unsigned addr;
    int          len;
    longint      t_rdy;
  } rb_t;
  typedef struct {
    longint      t_rdy;
    logic [1:0]  resp;
  } bb_t;

  rb_t rq[$];
  int unsigned wq[$];
  bb_t bq[$];
  int  r_next;
  int  other_busy;
  longint cyc;

  always @(posedge aclk) begin : model
    rb_t rb;
    bb_t bb;
    bit  r_busy, b_busy;
    int unsigned a;
    logic [63:0] d;
    logic [1:0]  rsp;
    if (!aresetn) begin
      rq.delete(); wq.delete(); bq.delete();
      r_next = 0; other_busy = 0; b_out = 0;
      s_axi.ar_ready <= 1'b0;
      s_axi.aw_ready <= 1'b0;
      s_axi.w_ready  <= 1'b0;
      s_axi.r_valid  <= 1'b0;
      s_axi.b_valid  <= 1'b0;
      s_axi.r_last   <= 1'b0;
    end else begin
      if (s_axi.r_valid && s_axi.r_ready) begin
        r_cnt++;
        if (rq.size() == 0) mem_err("R handshake without burst");
        else if (s_axi.r_last) begin void'(rq.pop_front()); r_next = 0; end
        else r_next++;
      end
      if (s_axi.ar_valid && s_axi.ar_ready) begin
        ar_cnt++;
        rb.addr  = int'(s_axi.ar_addr);
        rb.len   = int'(s_axi.ar_len);
        rb.t_rdy = cyc + longint'($urandom_range(rd_lat_max, rd_lat_min));
        rq.push_back(rb);
      end
      if (s_axi.b_valid && s_axi.b_ready) begin
        b_cnt++;
        if (bq.size() == 0) mem_err("B handshake without response");
        else void'(bq.pop_front());
        b_out--;
      end
      if (s_axi.aw_valid && s_axi.aw_ready) begin
        aw_cnt++;
        wq.push_back(int'(s_axi.aw_addr));
        if (s_axi.aw_len != 0) mem_err("AW len != 0");
      end
      if (s_axi.w_valid && s_axi.w_ready) begin
        w_cnt++;
        if (wq.size() == 0) mem_err("W handshake without AW");
        else begin
          a = wq.pop_front();
          if (s_axi.w_strb != 8'hFF) mem_err($sformatf("wstrb=%h != FF", s_axi.w_strb));
          for (int i = 0; i < 8; i++)
            if (s_axi.w_strb[i]) mem[int'(a[11:3])][8*i +: 8] = s_axi.w_data[8*i +: 8];
          bb.t_rdy = cyc + longint'($urandom_range(wr_lat_max, wr_lat_min));
          if (b_err_count > 0) begin bb.resp = 2'b10; b_err_count--; end
          else bb.resp = 2'b00;
          bq.push_back(bb);
          b_out++;
          if (b_out > b_out_max) b_out_max = b_out;
        end
      end

      // second master: takes the single write slot
      if (other_busy > 0) other_busy--;
      else if (other_pct > 0 && wq.size() == 0 && ($urandom_range(99) < other_pct)) begin
        other_busy = other_hold;
        other_cnt++;
        mem[$urandom_range(63, 32)] = {$urandom, $urandom};   // scratch words 0x100..0x1FF
      end

      // R output
      r_busy = s_axi.r_valid && !s_axi.r_ready;
      if (!r_busy) begin
        if (rq.size() > 0 && rq[0].t_rdy <= cyc && ($urandom_range(99) >= r_gap_pct)) begin
          a = rq[0].addr + 8 * r_next;
          d = mem[int'(a[11:3])];
          rsp = 2'b00;
          if (r_err_en && r_err_map.exists(a)) begin rsp = r_err_map[a]; r_err_map.delete(a); end
          s_axi.r_valid <= 1'b1;
          s_axi.r_data  <= d;
          s_axi.r_resp  <= rsp;
          s_axi.r_last  <= (r_next == rq[0].len);
          s_axi.r_id    <= '0;
          s_axi.r_user  <= '0;
        end else begin
          s_axi.r_valid <= 1'b0;
        end
      end
      // B output
      b_busy = s_axi.b_valid && !s_axi.b_ready;
      if (!b_busy) begin
        if (bq.size() > 0 && !hold_b && bq[0].t_rdy <= cyc) begin
          s_axi.b_valid <= 1'b1;
          s_axi.b_resp  <= bq[0].resp;
          s_axi.b_id    <= '0;
          s_axi.b_user  <= '0;
        end else begin
          s_axi.b_valid <= 1'b0;
        end
      end
      s_axi.ar_ready <= ($urandom_range(99) < ar_ready_pct);
      s_axi.aw_ready <= ($urandom_range(99) < aw_ready_pct) && (wq.size() == 0) && (other_busy == 0) &&
                        (b_out < max_b_out);
      s_axi.w_ready  <= ($urandom_range(99) < w_ready_pct) && (wq.size() > 0);
    end
    cyc++;
  end

  initial begin
    cyc = 0; errors = 0; b_out = 0; b_out_max = 0; r_next = 0; other_busy = 0;
    ar_cnt = 0; r_cnt = 0; aw_cnt = 0; w_cnt = 0; b_cnt = 0; other_cnt = 0;
    clear();
    s_axi.r_data = '0; s_axi.r_resp = '0; s_axi.b_resp = '0; s_axi.r_id = '0; s_axi.b_id = '0;
    s_axi.r_user = '0; s_axi.b_user = '0;
  end

endmodule
