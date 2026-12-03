// Per-packet metadata between the RX router, dma_packet_writer and dm_control.
// Port of open-nic-risc-v dpa_subsystem/metadata_pkg.sv (no deparser_meta_t: no deparser here).
package metadata_pkg;

typedef enum logic [7:0] {
  WRITE_DMA         = 8'h00,
  WRITE             = 8'h01,
  WRITE_ACK         = 8'h04,
  OUT_OF_MEM        = 8'h0C
} opcode_e;

typedef struct packed {
  logic          [31:0] ip;
  logic          [47:0] mac;
  opcode_e              opcode;
  logic           [7:0] index;
  logic          [31:0] target_address;
  logic          [21:0] payload_size;
  logic          [15:0] header_size;
  // target_cache modes:
  //   00 - packet to DRAM, no caching
  //   01 - header to cache, full packet (header + payload) to memory
  //   11 - packet to cache
  logic          [1:0] target_cache;
  logic          [1:0] target_core;
} st_metadata;

parameter int METADATA_WIDTH = $bits(st_metadata);

endpackage
