// kvs_dma_fifo: synchronous FWFT FIFO, LUTRAM storage (xpm_memory_sdpram, asynchronous read)
// plus a head (output) register with a write bypass. A write into an empty FIFO is visible at the
// head in the next cycle; one push and one pop per cycle; all outputs come from registers.
// Spec: dma/doc/uarch.md §2, errata R3 (XPM storage), R4 (registered head select), A7.
module kvs_dma_fifo #(
  parameter int unsigned WIDTH = 8,
  parameter int unsigned DEPTH = 16,     // power of two, >= 2
  parameter int unsigned LIMIT = DEPTH   // capacity, head included: 1..DEPTH
) (
  input  logic                       aclk,
  input  logic                       aresetn,

  input  logic [WIDTH-1:0]           s_data,
  input  logic                       s_valid,
  output logic                       s_ready,

  output logic [WIDTH-1:0]           m_data,
  output logic                       m_valid,
  input  logic                       m_ready,

  output logic [$clog2(DEPTH+1)-1:0] count     // entries held, head included
);

  localparam int unsigned L_AW = $clog2(DEPTH);
  localparam int unsigned L_CW = $clog2(DEPTH + 1);

  logic [L_AW-1:0]  wr_ptr_q;
  logic [L_AW-1:0]  rd_ptr_q;
  logic [L_CW-1:0]  count_q;
  logic [L_CW-1:0]  count_d;
  logic             head_valid_q;
  logic             mem_empty_q;    // R4: registered (count_q <= 1)
  logic             s_ready_q;
  logic [WIDTH-1:0] head_data_q;
  logic [WIDTH-1:0] mem_rd_data;

  logic push;
  logic pop;
  logic head_ld;
  logic head_ce;
  logic from_mem;
  logic bypass;
  logic mem_wr;

  assign push     = s_valid && s_ready_q;
  assign pop      = head_valid_q && m_ready;
  assign head_ld  = !head_valid_q || pop;
  assign head_ce  = head_ld && (!mem_empty_q || push);
  assign from_mem = head_ld && !mem_empty_q;
  assign bypass   = head_ld && mem_empty_q && push;
  assign mem_wr   = push && !bypass;
  assign count_d  = count_q + L_CW'(push) - L_CW'(pop);

  assign s_ready = s_ready_q;
  assign m_valid = head_valid_q;
  assign m_data  = head_data_q;
  assign count   = count_q;

  // Storage: LUTRAM, asynchronous read (R3). Never read and written at the same address while
  // from_mem is active (memory non-empty, so rd_ptr_q != wr_ptr_q).
  xpm_memory_sdpram #(
    .MEMORY_SIZE        (WIDTH * DEPTH),
    .MEMORY_PRIMITIVE   ("distributed"),
    .CLOCKING_MODE      ("common_clock"),
    .ECC_MODE           ("no_ecc"),
    .MEMORY_INIT_FILE   ("none"),
    .MEMORY_INIT_PARAM  (""),
    .USE_MEM_INIT       (0),
    .WAKEUP_TIME        ("disable_sleep"),
    .MESSAGE_CONTROL    (0),
    .MEMORY_OPTIMIZATION("true"),
    .SIM_ASSERT_CHK     (0),
    .WRITE_DATA_WIDTH_A (WIDTH),
    .BYTE_WRITE_WIDTH_A (WIDTH),
    .ADDR_WIDTH_A       (L_AW),
    .RST_MODE_A         ("SYNC"),
    .READ_DATA_WIDTH_B  (WIDTH),
    .ADDR_WIDTH_B       (L_AW),
    .READ_RESET_VALUE_B ("0"),
    .READ_LATENCY_B     (0),
    .WRITE_MODE_B       ("read_first"),
    .RST_MODE_B         ("SYNC")
  ) mem_inst (
    .sleep          (1'b0),
    .clka           (aclk),
    .ena            (1'b1),
    .wea            (mem_wr),
    .addra          (wr_ptr_q),
    .dina           (s_data),
    .injectsbiterra (1'b0),
    .injectdbiterra (1'b0),
    .clkb           (aclk),
    .rstb           (1'b0),
    .enb            (1'b1),
    .regceb         (1'b1),
    .addrb          (rd_ptr_q),
    .doutb          (mem_rd_data),
    .sbiterrb       (),
    .dbiterrb       ()
  );

  // Control: synchronous reset
  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      wr_ptr_q     <= '0;
      rd_ptr_q     <= '0;
      count_q      <= '0;
      head_valid_q <= 1'b0;
      mem_empty_q  <= 1'b1;
      s_ready_q    <= 1'b0;
    end else begin
      if (mem_wr)   wr_ptr_q     <= wr_ptr_q + 1'b1;
      if (from_mem) rd_ptr_q     <= rd_ptr_q + 1'b1;
      if (head_ld)  head_valid_q <= !mem_empty_q || push;
      count_q     <= count_d;
      mem_empty_q <= (count_d <= L_CW'(1));
      s_ready_q   <= (count_d < L_CW'(LIMIT));
    end
  end

  // Head register: select is the registered mem_empty_q, only the CE depends on m_ready (R4)
  always_ff @(posedge aclk) begin
    if (head_ce) head_data_q <= mem_empty_q ? s_data : mem_rd_data;
  end

  // Elaboration checks (uarch §2.1), also in synthesis (review m1)
  if (WIDTH < 1) begin : gen_chk_width
    $fatal(1, "kvs_dma_fifo: WIDTH (%0d) must be >= 1", WIDTH);
  end
  if (DEPTH < 2 || (DEPTH & (DEPTH - 1)) != 0) begin : gen_chk_depth
    $fatal(1, "kvs_dma_fifo: DEPTH (%0d) must be a power of two >= 2", DEPTH);
  end
  if (LIMIT < 1 || LIMIT > DEPTH) begin : gen_chk_limit
    $fatal(1, "kvs_dma_fifo: LIMIT (%0d) must be in 1..DEPTH (%0d)", LIMIT, DEPTH);
  end

`ifndef SYNTHESIS

  // Internal consistency: head empty -> memory empty; count never above LIMIT
  always_ff @(posedge aclk) begin
    if (aresetn) begin
      if (!head_valid_q && count_q != '0)
        $error("kvs_dma_fifo: head empty with count %0d (%m)", count_q);
      if (count_q > L_CW'(LIMIT))
        $error("kvs_dma_fifo: count %0d above LIMIT %0d (%m)", count_q, LIMIT);
      if (mem_empty_q != (count_q <= L_CW'(1)))
        $error("kvs_dma_fifo: mem_empty_q out of step with count (%m)");
    end
  end
`endif

endmodule
