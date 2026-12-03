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

parameter int NUM_DESCRIPTORS = 128;

typedef desc_t [NUM_DESCRIPTORS-1:0] desc_ring_t;

endpackage
