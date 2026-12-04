package desc_pkg;

typedef enum logic [15:0] {
  INVALID = 16'h0000,
  FREE    = 16'h0001,
  VALID   = 16'h0002,
  BUSY    = 16'h0003
} desc_tag_e;

typedef struct packed {
  logic      [31:0] addr;
  logic      [15:0] len;
  desc_tag_e         tag;
} desc_t;

parameter int DESC_WIDTH = $bits(desc_t);
parameter int DESC_WIDTH_BYTES = $bits(desc_t)/8;

// RX and TX ring sizes (powers of two): the 4 KB lane desc_mem window holds 256 RX entries (2 KB) and 128 TX entries (1 KB)
parameter int NUM_RX_DESC = 256;
parameter int NUM_TX_DESC = 128;

endpackage
