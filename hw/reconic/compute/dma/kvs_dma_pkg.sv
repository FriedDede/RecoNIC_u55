// kvs_dma_pkg: constants, types and decode functions shared by the kvs_dma blocks.
// Spec: dma/doc/uarch.md §1 (and §14 errata R1, R9).
package kvs_dma_pkg;

  // ---------------------------------------------------------------------------------------------
  // Constants (uarch §1.1)
  // ---------------------------------------------------------------------------------------------
  localparam int unsigned DMA_CMD_W    = 80;
  localparam int unsigned DMA_ADDR_W   = kvs_pkg::MEM_ADDR_WIDTH;   // 34 (U55C) / 36 (U280)
  localparam int unsigned DMA_BADDR_W  = DMA_ADDR_W - 6;            // beat address = byte address [DMA_ADDR_W-1:6]
  localparam int unsigned DMA_NBEATS_W = 18;
  localparam int unsigned DMA_DATA_W   = 512;
  localparam int unsigned DMA_KEEP_W   = 64;
  localparam int unsigned DMA_STS_W    = 8;

  localparam logic [2:0] AXI_SIZE_64B    = 3'b110;
  localparam logic [1:0] AXI_BURST_INCR  = 2'b01;
  localparam logic [3:0] AXI_CACHE       = 4'b0011;
  localparam logic [1:0] AXI_RESP_SLVERR = 2'b10;
  localparam logic [1:0] AXI_RESP_DECERR = 2'b11;

  // ---------------------------------------------------------------------------------------------
  // Types (uarch §1.2), MSB first. `null` is a keyword, so the field is `is_null`.
  // ---------------------------------------------------------------------------------------------

  // Decoded command. fits2 added by errata R9: n_beats <= first_nb + MAX_BURST.
  typedef struct packed {
    logic [DMA_BADDR_W-1:0]  baddr;
    logic [DMA_NBEATS_W-1:0] n_beats;
    logic [6:0]              first_nb;
    logic                    first_last;
    logic                    fits2;
    logic [5:0]              keep_code;
    logic                    eof;
    logic [3:0]              tag;
    logic                    interr;
    logic                    is_null;
  } dma_cmd_t;

  // One AXI burst from the splitter
  typedef struct packed {
    logic [DMA_BADDR_W-1:0] baddr;
    logic [7:0]             len;
    logic                   first;
    logic                   last;
    logic [5:0]             keep_code;
    logic                   eof;
    logic [3:0]             tag;
    logic                   interr;
    logic                   is_null;
  } burst_t;

  // Read tracking entry (one per outstanding read burst)
  typedef struct packed {
    logic       last;
    logic [5:0] keep_code;
    logic       eof;
    logic [3:0] tag;
    logic       interr;
    logic       is_null;
  } rd_trk_t;

  // Read data FIFO entry
  typedef struct packed {
    logic [DMA_DATA_W-1:0] data;
    logic [5:0]            keep_code;
    logic                  eoc;
    logic                  tlast;
    logic [DMA_STS_W-1:0]  status;
    logic                  nodata;
  } rd_ent_t;

  // Write intake queue entry
  typedef struct packed {
    logic [DMA_NBEATS_W-1:0] n_beats;
    logic                    eof;
    logic                    is_null;
  } wr_iq_t;

  // W descriptor (one per issued write burst)
  typedef struct packed {
    logic [7:0] len;
    logic       last;
    logic [5:0] keep_code;
  } wd_t;

  // B tracking entry
  typedef struct packed {
    logic       last;
    logic [3:0] tag;
    logic       interr;
    logic       is_null;
  } bt_t;

  // Normalized write beat
  typedef struct packed {
    logic [DMA_DATA_W-1:0] data;
    logic                  pad;
    logic                  eoc;
    logic                  interr;
  } nb_t;

  // Status word (F6)
  typedef struct packed {
    logic       okay;
    logic       slverr;
    logic       decerr;
    logic       interr;
    logic [3:0] tag;
  } dma_sts_t;

  // ---------------------------------------------------------------------------------------------
  // Functions (uarch §1.3). They use only their arguments.
  // ---------------------------------------------------------------------------------------------

  // Decode an 80-bit PG022-format DM command, SADDR = DMA_ADDR_W bits at [32 +: DMA_ADDR_W], TAG above it (F2, A11, A13, D-U1, R1, R9).
  // Ignored: d[23] TYPE, d[29:24] DSA, d[31] DRR, the bits above TAG.
  function automatic dma_cmd_t decode_cmd(input logic [DMA_CMD_W-1:0] d,
                                          input int unsigned          max_burst);
    dma_cmd_t   c;
    logic [22:0] btt;
    logic [DMA_ADDR_W-1:0] saddr;
    logic [16:0] b;
    logic        r;
    logic [6:0]  cap;
    logic [17:0] lim2;

    btt   = d[22:0];
    saddr = d[32 +: DMA_ADDR_W];
    b     = btt[22:6];
    r     = |btt[5:0];

    c.n_beats   = {1'b0, b} + DMA_NBEATS_W'(r);
    c.keep_code = btt[5:0];
    c.is_null   = (btt == 23'd0);
    c.baddr     = saddr[DMA_ADDR_W-1:6];
    c.interr    = |saddr[5:0];
    c.eof       = d[30];
    c.tag       = d[(32 + DMA_ADDR_W) +: 4];

    // Beat offset inside the MAX_BURST window (R1: saddr[11:6]); range 1..max_burst
    cap = 7'(max_burst) - {1'b0, saddr[11:6] & 6'(max_burst - 1)};

    // n_beats <= cap, without the +r increment in series
    c.first_last = ({7'b0, b} < 24'(cap)) || (({7'b0, b} == 24'(cap)) && !r);
    c.first_nb   = c.first_last ? c.n_beats[6:0] : cap;

    // R9: remaining after the first burst fits in one more burst (n_beats <= first_nb + MB),
    // computed in parallel with first_last (no +r increment or first_nb mux in series)
    lim2    = 18'(cap) + 18'(max_burst);
    c.fits2 = c.first_last || ({1'b0, b} < lim2) || (({1'b0, b} == lim2) && !r);
    return c;
  endfunction

  // tkeep / wstrb from BTT[5:0]: all ones for 0, else (1<<c)-1 (F4, F9)
  function automatic logic [DMA_KEEP_W-1:0] keep_from_code(input logic [5:0] c);
    logic [DMA_KEEP_W-1:0] k;
    for (int i = 0; i < DMA_KEEP_W; i++) begin
      k[i] = (c == 6'd0) || (i < int'(c));
    end
    return k;
  endfunction

  // Status word {OKAY, SLVERR, DECERR, INTERR, TAG} (F6)
  function automatic logic [DMA_STS_W-1:0] mk_sts(input logic [3:0] tag,
                                                  input logic       interr,
                                                  input logic       slv,
                                                  input logic       dec);
    return {!(interr | slv | dec), slv, dec, interr, tag};
  endfunction

  // AXI response decode: OKAY and EXOKAY are no error (A10)
  function automatic logic resp_slv(input logic [1:0] r);
    return (r == AXI_RESP_SLVERR);
  endfunction

  function automatic logic resp_dec(input logic [1:0] r);
    return (r == AXI_RESP_DECERR);
  endfunction

endpackage
