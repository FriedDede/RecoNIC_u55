`timescale 1ns/1ps

module dma_packet_writer
    import axi_pkg::*;
    import metadata_pkg::*;
    import dpa_pkg::*;
#(
    parameter int unsigned AXI_CACHE_ADDR_WIDTH = 0,
    parameter int unsigned AXI_CACHE_DATA_WIDTH = 0,
    parameter int unsigned AXI_CACHE_ID_WIDTH   = 0,
    parameter int unsigned AXI_CACHE_USER_WIDTH = 0,
    parameter int unsigned CACHE_LINE_BYTES     = cache_ss_pkg::CACHE_BLOCK_SIZE, // the cache's CACHE_BLOCK_SIZE
    parameter int unsigned CACHE_MAX_BURST      = (CACHE_LINE_BYTES / 64 > 1) ? CACHE_LINE_BYTES / 64 : 1,
    parameter int unsigned RING_BASE            = 'h800, // RX descriptor ring base in desc_mem
    parameter int unsigned PR_MAX_INFLIGHT      = 32     // must equal the packet reader's MAX_INFLIGHT
)
(
    input aclk,
    input arst_n,       // axis_rstn: dm_control, ACK counters
    input cache_arst_n, // cache_pu_rstn: both kvs_dma_axi

    AXI_BUS.Master axim_dm_to_mem,
    AXI_BUS.Master axim_dm_to_cache,

    AXI_BUS.Master axim_pw_to_desc,

    // PACKET INPUT
    input          axis_in_tvalid,
    input  [511:0] axis_in_tdata ,
    input   [63:0] axis_in_tkeep ,
    input          axis_in_tlast ,
    output         axis_in_tready,

    input  st_metadata  metadata_in,
    input  logic        metadata_in_valid,
    output logic        metadata_in_ready,

    // MM2S of the cache-side kvs_dma, exported to the packet reader
    input          s_axis_mm2s_cmd_tvalid,
    input   [79:0] s_axis_mm2s_cmd_tdata,
    output         s_axis_mm2s_cmd_tready,

    output         m_axis_mm2s_sts_tvalid,
    output   [7:0] m_axis_mm2s_sts_tdata,
    input          m_axis_mm2s_sts_tready,

    output         m_axis_mm2s_tvalid,
    output [511:0] m_axis_mm2s_tdata,
    output  [63:0] m_axis_mm2s_tkeep,
    output         m_axis_mm2s_tlast,
    input          m_axis_mm2s_tready,

    // ACK sink counters (debug)
    output logic [31:0] dbg_ack_cnt,
    output logic [31:0] dbg_oom_cnt,

    // External cache invalidation, driven by dm_control for the duration
    // of a memory-only write (see dm_control.sv)
    output logic        invalid_valid,
    output logic [31:0] invalid_address_start,
    output logic [31:0] invalid_address_end,
    input  logic        invalid_done
);
    
logic         axis_dm_write_mem_cmd_tvalid;
logic  [79:0] axis_dm_write_mem_cmd_tdata ;
logic         axis_dm_write_mem_cmd_tready;

logic         axis_dm_write_cache_cmd_tvalid;
logic  [79:0] axis_dm_write_cache_cmd_tdata ;
logic         axis_dm_write_cache_cmd_tready;

logic         axis_mem_tvalid;
logic [511:0] axis_mem_tdata ;
logic  [63:0] axis_mem_tkeep ;
logic         axis_mem_tlast ;
logic         axis_mem_tready;

// DataMover S2MM write status (one word per command, after its B response)
logic         axis_mem_sts_tvalid;
logic   [7:0] axis_mem_sts_tdata;
logic         axis_mem_sts_tready;

logic         axis_cache_sts_tvalid;
logic   [7:0] axis_cache_sts_tdata;
logic         axis_cache_sts_tready;

logic         axis_cache_tvalid;
logic [511:0] axis_cache_tdata ;
logic  [63:0] axis_cache_tkeep ;
logic         axis_cache_tlast ;
logic         axis_cache_tready;

// ACK sink: dm_control's metadata_out pulses (WRITE_ACK / OUT_OF_MEM) are
// only counted, no ACK packet is generated (F13, D9).
st_metadata dm_metadata_out;
logic       dm_metadata_out_valid;

always_ff @(posedge aclk) begin
  if (!arst_n) begin
    dbg_ack_cnt <= '0;
    dbg_oom_cnt <= '0;
  end else if (dm_metadata_out_valid) begin
    dbg_ack_cnt <= dbg_ack_cnt + 1'b1;
    if (dm_metadata_out.opcode == OUT_OF_MEM) dbg_oom_cnt <= dbg_oom_cnt + 1'b1;
  end
end

`ifndef SYNTHESIS
initial begin
  if (PR_MAX_INFLIGHT < 2 || (PR_MAX_INFLIGHT & (PR_MAX_INFLIGHT - 1)) != 0)
    $fatal(1, "[%m] PR_MAX_INFLIGHT must be a power of two >= 2");
  if (CACHE_MAX_BURST < 1 || CACHE_MAX_BURST > 64 || (CACHE_MAX_BURST & (CACHE_MAX_BURST - 1)) != 0)
    $fatal(1, "[%m] CACHE_MAX_BURST must be a power of two in 1..64");
end
`endif

// dm control

    dm_control #(
      .DATA_WIDTH           (512),
      .CACHE_LINE_BYTES     (CACHE_LINE_BYTES),
      .RING_BASE            (RING_BASE)
    ) dm_control_instance (
      .clk(aclk),
      .rstn(arst_n),
      
      .s_axis_tvalid  (axis_in_tvalid),
      .s_axis_tdata   (axis_in_tdata ),
      .s_axis_tkeep   (axis_in_tkeep ),
      .s_axis_tlast   (axis_in_tlast ),
      .s_axis_tready  (axis_in_tready),
        
      .metadata_in        (metadata_in),
      .metadata_in_valid  (metadata_in_valid),
      .metadata_in_ready  (metadata_in_ready),
      
      .metadata_out       (dm_metadata_out),
      .metadata_out_valid (dm_metadata_out_valid),
      
      .m_axis_mem_tvalid  (axis_mem_tvalid),
      .m_axis_mem_tdata   (axis_mem_tdata),
      .m_axis_mem_tkeep   (axis_mem_tkeep),
      .m_axis_mem_tlast   (axis_mem_tlast),
      .m_axis_mem_tready  (axis_mem_tready),
      
      .m_axis_mem_cmd_tvalid  (axis_dm_write_mem_cmd_tvalid),
      .m_axis_mem_cmd_tdata   (axis_dm_write_mem_cmd_tdata ),
      .m_axis_mem_cmd_tready  (axis_dm_write_mem_cmd_tready),
      
      .m_axis_cache_tvalid  (axis_cache_tvalid),
      .m_axis_cache_tdata   (axis_cache_tdata),
      .m_axis_cache_tkeep   (axis_cache_tkeep),
      .m_axis_cache_tlast   (axis_cache_tlast),
      .m_axis_cache_tready  (axis_cache_tready),
      
      .m_axis_cache_cmd_tvalid  (axis_dm_write_cache_cmd_tvalid),
      .m_axis_cache_cmd_tdata   (axis_dm_write_cache_cmd_tdata ),
      .m_axis_cache_cmd_tready  (axis_dm_write_cache_cmd_tready),

      .s_axis_mem_sts_tvalid    (axis_mem_sts_tvalid),
      .s_axis_mem_sts_tdata     (axis_mem_sts_tdata),
      .s_axis_mem_sts_tready    (axis_mem_sts_tready),

      .s_axis_cache_sts_tvalid  (axis_cache_sts_tvalid),
      .s_axis_cache_sts_tdata   (axis_cache_sts_tdata),
      .s_axis_cache_sts_tready  (axis_cache_sts_tready),
      
      .axim_desc(axim_pw_to_desc),

      .invalid_valid          (invalid_valid),
      .invalid_address_start  (invalid_address_start),
      .invalid_address_end    (invalid_address_end),
      .invalid_done           (invalid_done)
    );

    // "mem" DMA: S2MM only, the read side is minimal and tied off
    kvs_dma_axi #(
      .MAX_OUTSTANDING_RD (1),
      .MAX_OUTSTANDING_WR (4),
      .RD_FIFO_DEPTH      (2),
      .MAX_BURST          (64),
      .RD_CMD_Q_DEPTH     (2)
    ) u_dma_mem (
      .axi_clk                (aclk),
      .axi_resetn             (cache_arst_n),
      .m_axi                  (axim_dm_to_mem),

      .s_axis_mm2s_cmd_tvalid (1'b0),
      .s_axis_mm2s_cmd_tdata  ('0),
      .s_axis_mm2s_cmd_tready (),
      .m_axis_mm2s_tvalid     (),
      .m_axis_mm2s_tdata      (),
      .m_axis_mm2s_tkeep      (),
      .m_axis_mm2s_tlast      (),
      .m_axis_mm2s_tready     (1'b1),
      .m_axis_mm2s_sts_tvalid (),
      .m_axis_mm2s_sts_tdata  (),
      .m_axis_mm2s_sts_tready (1'b1),

      .s_axis_s2mm_cmd_tvalid (axis_dm_write_mem_cmd_tvalid),
      .s_axis_s2mm_cmd_tdata  (axis_dm_write_mem_cmd_tdata ),
      .s_axis_s2mm_cmd_tready (axis_dm_write_mem_cmd_tready),
      .s_axis_s2mm_tvalid     (axis_mem_tvalid),
      .s_axis_s2mm_tdata      (axis_mem_tdata ),
      .s_axis_s2mm_tkeep      (axis_mem_tkeep ),
      .s_axis_s2mm_tlast      (axis_mem_tlast ),
      .s_axis_s2mm_tready     (axis_mem_tready),
      .m_axis_s2mm_sts_tvalid (axis_mem_sts_tvalid),
      .m_axis_s2mm_sts_tdata  (axis_mem_sts_tdata),
      .m_axis_s2mm_sts_tready (axis_mem_sts_tready)
    );

    // "cache" DMA: S2MM from dm_control, MM2S exported to the packet reader
    kvs_dma_axi #(
      .MAX_OUTSTANDING_RD (8),
      .MAX_OUTSTANDING_WR (4),
      .RD_FIFO_DEPTH      (64),
      .MAX_BURST          (CACHE_MAX_BURST),
      .RD_CMD_Q_DEPTH     (PR_MAX_INFLIGHT),
      .STS_DEPTH          (64)
    ) u_dma_cache (
      .axi_clk                (aclk),
      .axi_resetn             (cache_arst_n),
      .m_axi                  (axim_dm_to_cache),

      .s_axis_mm2s_cmd_tvalid (s_axis_mm2s_cmd_tvalid),
      .s_axis_mm2s_cmd_tdata  (s_axis_mm2s_cmd_tdata),
      .s_axis_mm2s_cmd_tready (s_axis_mm2s_cmd_tready),
      .m_axis_mm2s_tvalid     (m_axis_mm2s_tvalid),
      .m_axis_mm2s_tdata      (m_axis_mm2s_tdata),
      .m_axis_mm2s_tkeep      (m_axis_mm2s_tkeep),
      .m_axis_mm2s_tlast      (m_axis_mm2s_tlast),
      .m_axis_mm2s_tready     (m_axis_mm2s_tready),
      .m_axis_mm2s_sts_tvalid (m_axis_mm2s_sts_tvalid),
      .m_axis_mm2s_sts_tdata  (m_axis_mm2s_sts_tdata),
      .m_axis_mm2s_sts_tready (m_axis_mm2s_sts_tready),

      .s_axis_s2mm_cmd_tvalid (axis_dm_write_cache_cmd_tvalid),
      .s_axis_s2mm_cmd_tdata  (axis_dm_write_cache_cmd_tdata ),
      .s_axis_s2mm_cmd_tready (axis_dm_write_cache_cmd_tready),
      .s_axis_s2mm_tvalid     (axis_cache_tvalid),
      .s_axis_s2mm_tdata      (axis_cache_tdata ),
      .s_axis_s2mm_tkeep      (axis_cache_tkeep ),
      .s_axis_s2mm_tlast      (axis_cache_tlast ),
      .s_axis_s2mm_tready     (axis_cache_tready),
      .m_axis_s2mm_sts_tvalid (axis_cache_sts_tvalid),
      .m_axis_s2mm_sts_tdata  (axis_cache_sts_tdata),
      .m_axis_s2mm_sts_tready (axis_cache_sts_tready)
    );
endmodule
