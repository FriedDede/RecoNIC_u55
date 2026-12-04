`include "common_cells_assertions.svh"

import metadata_pkg::*;
import desc_pkg::*;
import kvs_pkg::MEM_ADDR_WIDTH;

module dm_control #(
  parameter int DATA_WIDTH            = 512,
  parameter int KEEP_WIDTH            = DATA_WIDTH / 8,
  parameter int CMD_WIDTH             = 80,   // do not override
  parameter int PKT_FIFO_DEPTH        = 128,  // incoming packet buffer, in DATA_WIDTH beats
  parameter int DM_STREAM_FIFO_DEPTH  = 128,  // per-DM output packet stream buffer, in beats
  parameter int CACHE_LINE_BYTES      = cache_ss_pkg::CACHE_BLOCK_SIZE, // must match the cache's CACHE_BLOCK_SIZE
  parameter int unsigned RING_BASE    = 'h400, // byte address of the RX descriptor ring in desc_mem
  parameter int unsigned NUM_DESC     = desc_pkg::NUM_RX_DESC, // RX ring entries (power of two)
  parameter int POLL_BACKOFF          = 64,    // cycles between two reads of a not-FREE ring entry
  parameter int META_FIFO_DEPTH       = 256    // metadata FIFO (>= PKT_FIFO_DEPTH)
) (
  input  logic clk,
  input  logic rstn,

  // Packet Input
  input  logic                  s_axis_tvalid,
  input  logic [DATA_WIDTH-1:0] s_axis_tdata,
  input  logic [KEEP_WIDTH-1:0] s_axis_tkeep,
  input  logic                  s_axis_tlast,
  output logic                  s_axis_tready,

  // Metadata In
  input  st_metadata metadata_in,
  input  logic       metadata_in_valid,
  output logic       metadata_in_ready,

  // Write Ack Out (empty payload)
  output st_metadata metadata_out,
  output logic       metadata_out_valid,

  // Packet Output to the Memory DataMover (buffered)
  output logic                  m_axis_mem_tvalid,
  output logic [DATA_WIDTH-1:0] m_axis_mem_tdata,
  output logic [KEEP_WIDTH-1:0] m_axis_mem_tkeep,
  output logic                  m_axis_mem_tlast,
  input  logic                  m_axis_mem_tready,

  output logic                 m_axis_mem_cmd_tvalid,
  output logic [CMD_WIDTH-1:0] m_axis_mem_cmd_tdata,
  input  logic                 m_axis_mem_cmd_tready,

  // Packet Output to the Cache DataMover (buffered)
  output logic                  m_axis_cache_tvalid,
  output logic [DATA_WIDTH-1:0] m_axis_cache_tdata,
  output logic [KEEP_WIDTH-1:0] m_axis_cache_tkeep,
  output logic                  m_axis_cache_tlast,
  input  logic                  m_axis_cache_tready,

  output logic                 m_axis_cache_cmd_tvalid,
  output logic [CMD_WIDTH-1:0] m_axis_cache_cmd_tdata,
  input  logic                 m_axis_cache_cmd_tready,

  // DataMover S2MM status (PG022): one 8-bit word per command, posted only
  // once that command's AXI write response has come back. Always accepted
  // (tready tied high): the DM's status FIFO is shallow, and backpressuring
  // it would stall that DM on the other DM's (e.g. the cache's) progress.
  //   [7] OKAY | [6] SLVERR | [5] DECERR | [4] INTERR | [3:0] TAG
  input  logic       s_axis_mem_sts_tvalid,
  input  logic [7:0] s_axis_mem_sts_tdata,
  output logic       s_axis_mem_sts_tready,

  input  logic       s_axis_cache_sts_tvalid,
  input  logic [7:0] s_axis_cache_sts_tdata,
  output logic       s_axis_cache_sts_tready,

  // Descriptor Ring Memory (AXI4 Master)
  AXI_BUS.Master axim_desc,

  // External cache invalidation, driven after a memory-only write (i.e. one
  // that bypasses the cache entirely) has landed in memory, so a stale cache
  // line over the same range can never be served once the descriptor is
  // marked VALID. Range is inclusive: [start, end] = first..last byte.
  output logic        invalid_valid,
  output logic [31:0] invalid_address_start,
  output logic [31:0] invalid_address_end,
  input  logic        invalid_done
);

  // -------------------------------------------------------------------------
  // target_cache modes (see metadata_pkg.sv)
  //   00 - packet to DRAM, no caching
  //   01 - header to cache (extended to whole cache lines, see
  //        cache_bytes), full packet (header + payload) to memory
  //   11 - packet to cache
  //   10 - reserved, falls back to mem-only behavior
  // -------------------------------------------------------------------------
  localparam logic [1:0] TC_MEM_AND_CACHE_HDR = 2'b01;
  localparam logic [1:0] TC_CACHE_ONLY        = 2'b11;

  // xpm_fifo_axis / xpm_fifo_sync only accept FIFO_DEPTH in [16, 2*1024*1024].
  `ASSERT_INIT(PktFifoDepthRange, PKT_FIFO_DEPTH >= 16 && PKT_FIFO_DEPTH <= 2*1024*1024)
  `ASSERT_INIT(DmStreamFifoDepthRange, DM_STREAM_FIFO_DEPTH >= 16 && DM_STREAM_FIFO_DEPTH <= 2*1024*1024)
  `ASSERT_INIT(CacheLinePow2, CACHE_LINE_BYTES >= 64 && (CACHE_LINE_BYTES & (CACHE_LINE_BYTES - 1)) == 0)
  `ASSERT_INIT(MetaFifoDepthRange, META_FIFO_DEPTH >= PKT_FIFO_DEPTH && META_FIFO_DEPTH <= 2*1024*1024 &&
                                   (META_FIFO_DEPTH & (META_FIFO_DEPTH - 1)) == 0)
  `ASSERT_INIT(PollBackoffRange, POLL_BACKOFF >= 1)

  // -------------------------------------------------------------------------
  // Descriptor ring addressing derived from the connected AXI_BUS instance,
  // so this module doesn't need to import dpa_pkg for its widths.
  // -------------------------------------------------------------------------
  localparam int HEAD_WIDTH      = $clog2(NUM_DESC);
  localparam int DESC_BYTES      = $bits(desc_t) / 8;   // 8
  localparam int DESC_BYTE_SHIFT = $clog2(DESC_BYTES);  // 3
`ifdef XCELIUM
  // Xcelium rejects interface parameters in a constant expression (xmelab *E,NOTDOT); Questa rejects the $bits form (vlog-2986)
  localparam int DESC_ADDR_WIDTH = $bits(axim_desc.aw_addr);
  localparam int DESC_STRB_WIDTH = $bits(axim_desc.w_data) / 8;
`else
  localparam int DESC_ADDR_WIDTH = axim_desc.AXI_ADDR_WIDTH;
  localparam int DESC_STRB_WIDTH = axim_desc.AXI_DATA_WIDTH / 8;
`endif

  `ASSERT_INIT(RingBaseAligned, RING_BASE % DESC_BYTES == 0)
  `ASSERT_INIT(RingSizePow2, NUM_DESC >= 2 && (NUM_DESC & (NUM_DESC - 1)) == 0)
  `ASSERT_INIT(RingFits, 64'(RING_BASE) + 64'(NUM_DESC * DESC_BYTES) <= (64'd1 << DESC_ADDR_WIDTH))
  `ASSERT_INIT(CmdFits, 32 + MEM_ADDR_WIDTH + 4 <= CMD_WIDTH)

  // RING_BASE need not be aligned to the ring size (the RX ring is 2 KB at 0x400): add the entry offset
  function automatic logic [DESC_ADDR_WIDTH-1:0] desc_byte_addr(input logic [HEAD_WIDTH-1:0] idx);
    return DESC_ADDR_WIDTH'(RING_BASE) +
           { {(DESC_ADDR_WIDTH-HEAD_WIDTH-DESC_BYTE_SHIFT){1'b0}}, idx, {DESC_BYTE_SHIFT{1'b0}} };
  endfunction

  function automatic logic [CMD_WIDTH-1:0] build_dm_cmd(input logic [MEM_ADDR_WIDTH-1:0] addr, input logic [21:0] btt);
    // kvs_dma command word (kvs_dma_pkg.decode_cmd, PG022 layout):
    //   [22:0] BTT | [23] TYPE (1 = INCR) | [30] EOF | [32 +: MEM_ADDR_WIDTH] SADDR |
    //   [32+MEM_ADDR_WIDTH +: 4] TAG (0). The rest is zero.
    // btt is 22 bit (kvs_dma takes a 23-bit BTT).
    logic [CMD_WIDTH-1:0] cmd;
    cmd = '0;
    cmd[22:0]                      = {1'b0, btt};
    cmd[23]                        = 1'b1;
    cmd[30]                        = 1'b1;
    cmd[32 +: MEM_ADDR_WIDTH]      = addr;
    cmd[32+MEM_ADDR_WIDTH +: 4]    = 4'd0;
    return cmd;
  endfunction

  function automatic logic [KEEP_WIDTH-1:0] partial_keep(input int unsigned valid_bytes);
    logic [KEEP_WIDTH-1:0] m;
    for (int i = 0; i < KEEP_WIDTH; i++) m[i] = (i < valid_bytes);
    return m;
  endfunction

  logic [HEAD_WIDTH-1:0] head_ptr;

  // -------------------------------------------------------------------------
  // Incoming packet buffer
  // -------------------------------------------------------------------------
  logic                  pkt_tvalid, pkt_tready, pkt_tlast;
  logic [DATA_WIDTH-1:0] pkt_tdata;
  logic [KEEP_WIDTH-1:0] pkt_tkeep;

  xpm_fifo_axis #(
    .ECC_MODE("no_ecc"), .FIFO_MEMORY_TYPE("auto"),
    .FIFO_DEPTH(PKT_FIFO_DEPTH), .TDATA_WIDTH(DATA_WIDTH)
  ) pkt_fifo_inst (
    .m_aclk(clk), .s_aclk(clk), .s_aresetn(rstn),
    .s_axis_tvalid(s_axis_tvalid), .s_axis_tready(s_axis_tready),
    .s_axis_tdata(s_axis_tdata), .s_axis_tkeep(s_axis_tkeep),
    .s_axis_tlast(s_axis_tlast), .s_axis_tuser('0),
    .s_axis_tdest(1'b0), .s_axis_tid(1'b0), .s_axis_tstrb('0),
    .m_axis_tvalid(pkt_tvalid), .m_axis_tready(pkt_tready),
    .m_axis_tdata(pkt_tdata), .m_axis_tkeep(pkt_tkeep),
    .m_axis_tlast(pkt_tlast), .m_axis_tuser(), .m_axis_tdest(), .m_axis_tid(), .m_axis_tstrb(),
    .injectsbiterr_axis(1'b0), .injectdbiterr_axis(1'b0)
  );

  // -------------------------------------------------------------------------
  // Stage 0: Metadata Input buffer
  // -------------------------------------------------------------------------
  logic s0_fifo_full, s0_fifo_wr_en;
  st_metadata s0_meta_din;

  logic s0_fifo_empty, s0_fifo_rd_en, s0_data_valid;
  st_metadata s0_meta_dout;

  logic s0_wr_rst_busy;
  assign metadata_in_ready = !s0_fifo_full && !s0_wr_rst_busy;
  assign s0_meta_din       = metadata_in;
  assign s0_fifo_wr_en     = metadata_in_valid;

  xpm_fifo_sync #(
    .DOUT_RESET_VALUE("0"), .ECC_MODE("no_ecc"), .FIFO_MEMORY_TYPE("auto"),
    .FIFO_READ_LATENCY(1), .FIFO_WRITE_DEPTH(META_FIFO_DEPTH),
    .WRITE_DATA_WIDTH($bits(st_metadata)), .READ_DATA_WIDTH($bits(st_metadata)), .READ_MODE("fwft")
  ) s0_fifo (
    .wr_clk(clk), .rst(!rstn), .din(s0_meta_din), .wr_en(s0_fifo_wr_en), .full(s0_fifo_full),
    .dout(s0_meta_dout), .rd_en(s0_fifo_rd_en), .empty(s0_fifo_empty), .wr_rst_busy(s0_wr_rst_busy)
  );

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (rstn && metadata_in_valid && !metadata_in_ready)
      $error("[%m] metadata_in_valid while metadata_in_ready = 0 (word lost)");
  end
`endif

  // FWFT: dout is valid whenever the FIFO is not empty. (xpm_fifo_sync's
  // data_valid port is only driven with USE_ADV_FEATURES[12] set.)
  assign s0_data_valid = !s0_fifo_empty;

  // -------------------------------------------------------------------------
  // Stage 1: Descriptor Allocation (AR issue, R response, RMW writeback)
  //
  // s0_fifo is peeked (FWFT, not popped) for as long as a head_ptr attempt
  // is in flight. A not-FREE response just loops this same state machine
  // back to ALLOC_AR to retry the same head_ptr - Stage 1 can't have a
  // second descriptor request in flight anyway (the ring has one head), so
  // there is nothing a separate AR-issue stage would buy beyond this.
  //
  // The descriptor write channel (AW/W/B) is shared with Stage 3, which
  // marks entries VALID; see the write-channel arbiter below. Stage 1 only
  // requests it once s2_fifo has room, and then always accepts B, so it
  // never holds the channel while waiting on a downstream stage.
  // -------------------------------------------------------------------------
  typedef struct packed {
    st_metadata meta;
    logic [31:0] addr;
    logic [HEAD_WIDTH-1:0] desc_idx; // ring entry to mark VALID on completion
    logic [15:0] buf_len;            // allocated buffer size, written back unchanged
    logic drop; // packet_size didn't fit the buffer - Stage 2 sinks it and acks OUT_OF_MEM
  } s2_data_t;

  typedef enum logic [2:0] { ALLOC_AR, ALLOC_R_WAIT, ALLOC_AW, ALLOC_W, ALLOC_B, ALLOC_DROP, ALLOC_BACKOFF } alloc_state_e;

  // Descriptor write channel arbitration (Stage 1 BUSY writes vs Stage 3
  // VALID writes). Ownership is registered and held from AW through B, so
  // a requester's aw_valid never drops before its handshake, and there is
  // at most one write in flight (no id needed to route B).
  typedef enum logic [1:0] { WR_NONE, WR_ALLOC, WR_CMPL } wr_owner_e;
  wr_owner_e wr_owner;
  logic alloc_wr_req, alloc_aw_valid, alloc_w_valid, alloc_b_ready;
  logic cmpl_wr_req,  cmpl_aw_valid,  cmpl_w_valid,  cmpl_b_ready;
  desc_t cmpl_desc;
  logic [HEAD_WIDTH-1:0] cmpl_desc_idx;
  alloc_state_e alloc_state, alloc_state_next;
  localparam int BK_WIDTH = (POLL_BACKOFF > 1) ? $clog2(POLL_BACKOFF) : 1;
  logic [BK_WIDTH-1:0] alloc_bk_cnt, alloc_bk_cnt_next;
  logic                alloc_bad_q, alloc_bad_next; // current FREE entry is bad: write it INVALID, retry next entry
  logic                addr_ok;
  desc_t        rd_desc, rd_desc_next;
  desc_t        wb_desc;
  desc_t        r_desc_view;

  // header + payload: what gets written at the buffer address
  logic [21:0]  alloc_pkt_size;
  assign alloc_pkt_size = s0_meta_dout.payload_size + s0_meta_dout.header_size;

  logic s2_fifo_full, s2_fifo_wr_en;
  s2_data_t s2_buff_din;

  logic s2_fifo_empty, s2_fifo_rd_en;
  s2_data_t s2_buff_dout;

  always_ff @(posedge clk) begin : alloc_ff
    if (!rstn) begin
      alloc_state  <= ALLOC_AR;
      head_ptr     <= '0;
      alloc_bk_cnt <= '0;
      alloc_bad_q  <= 1'b0;
    end else begin
      alloc_state  <= alloc_state_next;
      alloc_bk_cnt <= alloc_bk_cnt_next;
      alloc_bad_q  <= alloc_bad_next;
      rd_desc     <= rd_desc_next;
      if (alloc_state == ALLOC_B && axim_desc.b_valid) head_ptr <= head_ptr + 1'b1;
    end
  end : alloc_ff

  always_comb begin : alloc_comb
    alloc_state_next = alloc_state;
    rd_desc_next      = rd_desc;
    alloc_bk_cnt_next = alloc_bk_cnt;
    alloc_bad_next    = alloc_bad_q;

    axim_desc.ar_valid = 1'b0;
    axim_desc.ar_addr  = desc_byte_addr(head_ptr);
    axim_desc.ar_id    = '0;
    axim_desc.ar_len   = '0;
    axim_desc.ar_size  = 3'd3; // log2(8 bytes per descriptor)
    axim_desc.ar_burst = 2'b01;
    axim_desc.ar_lock  = '0;
    axim_desc.ar_cache = '0;
    axim_desc.ar_prot  = '0;
    axim_desc.ar_qos   = '0;
    axim_desc.r_ready  = 1'b0;

    alloc_wr_req   = 1'b0;
    alloc_aw_valid = 1'b0;
    alloc_w_valid  = 1'b0;
    alloc_b_ready  = 1'b0;

    // addr/len describe the buffer the core allocated - dm_control only
    // ever changes the tag
    wb_desc = '{addr: rd_desc.addr, len: rd_desc.len, tag: alloc_bad_q ? INVALID : BUSY};

    s0_fifo_rd_en = 1'b0;

    s2_buff_din   = '{meta: s0_meta_dout, addr: rd_desc.addr, desc_idx: head_ptr, buf_len: rd_desc.len, drop: 1'b0};
    r_desc_view = axim_desc.r_data;
    // good FREE entry: cache-line aligned address in the CE DRAM window (bit 31), non-zero capacity of whole lines
    addr_ok = (r_desc_view.addr & 32'(CACHE_LINE_BYTES - 1)) == 32'd0 &&
              r_desc_view.addr[31] &&
              (32'(r_desc_view.len) & 32'(CACHE_LINE_BYTES - 1)) == 32'd0 &&
              r_desc_view.len != '0;
    s2_fifo_wr_en = 1'b0;

    case (alloc_state)
      ALLOC_AR: begin
        axim_desc.ar_valid = s0_data_valid;
        if (axim_desc.ar_valid && axim_desc.ar_ready) alloc_state_next = ALLOC_R_WAIT;
      end

      ALLOC_R_WAIT: begin
        axim_desc.r_ready = 1'b1;
        if (axim_desc.r_valid) begin
          rd_desc_next = axim_desc.r_data;
          if (r_desc_view.tag == FREE) begin
            if (!addr_ok) begin
              // bad entry (misaligned, no bit 31, or capacity not whole lines):
              // write it INVALID, advance, retry the same packet on the next entry
              alloc_bad_next   = 1'b1;
              alloc_state_next = ALLOC_AW;
            end else if (s0_meta_dout.payload_size != '0 &&
                         alloc_pkt_size <= {6'b0, r_desc_view.len}) begin
              // buffer ready for use - make sure the whole packet (header +
              // payload, i.e. what the DMs write at addr) actually fits it.
              // An empty payload is dropped too: a 0-byte DataMover command
              // (BTT = 0) is illegal and would hang the write path.
              alloc_state_next = ALLOC_AW;
            end else begin
              alloc_state_next = ALLOC_DROP;
            end
          end else begin
            // not FREE (INVALID/BUSY/VALID): back off, then retry the same head_ptr
            alloc_state_next  = ALLOC_BACKOFF;
            alloc_bk_cnt_next = BK_WIDTH'(POLL_BACKOFF - 1);
          end
        end
      end

      ALLOC_AW: begin
        // only claim the write channel once Stage 2 has room, so the B
        // below can always be accepted (Stage 1 is the only s2_fifo writer,
        // so it can't fill up again in between)
        alloc_wr_req   = alloc_bad_q || !s2_fifo_full;
        alloc_aw_valid = (wr_owner == WR_ALLOC);
        if (alloc_aw_valid && axim_desc.aw_ready) alloc_state_next = ALLOC_W;
      end

      ALLOC_W: begin
        alloc_w_valid = 1'b1;
        if (axim_desc.w_ready) alloc_state_next = ALLOC_B;
      end

      ALLOC_B: begin
        alloc_b_ready = 1'b1;
        if (axim_desc.b_valid) begin
          // a bad entry pushes nothing and keeps the packet in s0_fifo (retry)
          s0_fifo_rd_en    = !alloc_bad_q;
          s2_fifo_wr_en    = !alloc_bad_q;
          alloc_bad_next   = 1'b0;
          alloc_state_next = ALLOC_AR;
        end
      end

      ALLOC_BACKOFF: begin
        if (alloc_bk_cnt == '0) alloc_state_next = ALLOC_AR;
        else                    alloc_bk_cnt_next = alloc_bk_cnt - 1'b1;
      end

      ALLOC_DROP: begin
        // packet doesn't fit - leave the descriptor untouched (still FREE
        // for a smaller packet later), just forward a drop job to Stage 2
        if (!s2_fifo_full) begin
          s0_fifo_rd_en    = 1'b1;
          s2_buff_din      = '{meta: s0_meta_dout, addr: '0, desc_idx: head_ptr, buf_len: '0, drop: 1'b1};
          s2_fifo_wr_en    = 1'b1;
          alloc_state_next = ALLOC_AR;
        end
      end

      default: alloc_state_next = ALLOC_AR;
    endcase
  end : alloc_comb

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (rstn && alloc_state == ALLOC_R_WAIT && axim_desc.r_valid && r_desc_view.tag == FREE && !addr_ok)
      $display("[%m] bad FREE RX entry idx=%0d addr=%h len=%0d: marked INVALID", head_ptr, r_desc_view.addr, r_desc_view.len);
  end
`endif

  // -------------------------------------------------------------------------
  // Descriptor write channel arbiter
  // -------------------------------------------------------------------------
  always_ff @(posedge clk) begin : wr_arb_ff
    if (!rstn) begin
      wr_owner <= WR_NONE;
    end else if (wr_owner == WR_NONE) begin
      // Stage 3 first: completions free up the ring and can't starve
      // Stage 1 (at most one completion per allocation)
      if      (cmpl_wr_req)  wr_owner <= WR_CMPL;
      else if (alloc_wr_req) wr_owner <= WR_ALLOC;
    end else if (axim_desc.b_valid && axim_desc.b_ready) begin
      wr_owner <= WR_NONE;
    end
  end : wr_arb_ff

  always_comb begin : wr_arb_comb
    axim_desc.aw_addr  = (wr_owner == WR_CMPL) ? desc_byte_addr(cmpl_desc_idx) : desc_byte_addr(head_ptr);
    axim_desc.aw_id    = '0;
    axim_desc.aw_len   = '0;
    axim_desc.aw_size  = 3'd3; // log2(8 bytes per descriptor)
    axim_desc.aw_burst = 2'b01;
    axim_desc.aw_lock  = '0;
    axim_desc.aw_cache = '0;
    axim_desc.aw_prot  = '0;
    axim_desc.aw_qos   = '0;

    axim_desc.w_data   = (wr_owner == WR_CMPL) ? cmpl_desc : wb_desc;
    axim_desc.w_strb   = {DESC_STRB_WIDTH{1'b1}};
    axim_desc.w_last   = 1'b1;

    case (wr_owner)
      WR_ALLOC: begin
        axim_desc.aw_valid = alloc_aw_valid;
        axim_desc.w_valid  = alloc_w_valid;
        axim_desc.b_ready  = alloc_b_ready;
      end
      WR_CMPL: begin
        axim_desc.aw_valid = cmpl_aw_valid;
        axim_desc.w_valid  = cmpl_w_valid;
        axim_desc.b_ready  = cmpl_b_ready;
      end
      default: begin
        axim_desc.aw_valid = 1'b0;
        axim_desc.w_valid  = 1'b0;
        axim_desc.b_ready  = 1'b0;
      end
    endcase
  end : wr_arb_comb

  xpm_fifo_sync #(
    .DOUT_RESET_VALUE("0"), .ECC_MODE("no_ecc"), .FIFO_MEMORY_TYPE("auto"),
    .FIFO_READ_LATENCY(1), .FIFO_WRITE_DEPTH(16),
    .WRITE_DATA_WIDTH($bits(s2_data_t)), .READ_DATA_WIDTH($bits(s2_data_t)), .READ_MODE("fwft")
  ) s2_fifo (
    .wr_clk(clk), .rst(!rstn), .din(s2_buff_din), .wr_en(s2_fifo_wr_en), .full(s2_fifo_full),
    .dout(s2_buff_dout), .rd_en(s2_fifo_rd_en), .empty(s2_fifo_empty)
  );

  // -------------------------------------------------------------------------
  // Stage 2: Command Issue + Stream Fan-out (signal prefixes below keep the
  // s3_/s2_ names from when this was a separate downstream stage)
  //
  // Commands are driven straight to the DM command ports (held valid until
  // accepted, no queueing needed). The packet bytes are fanned out of the
  // shared incoming buffer into the two per-DM stream buffers below.
  // -------------------------------------------------------------------------
  typedef enum logic [2:0] { S3_IDLE, S3_PREP0, S3_PREP1, S3_CMD, S3_PREINV, S3_STREAM } s3_state_e;
  s3_state_e s3_state, s3_state_next;
  s2_data_t  s3_op, s3_op_next;
  logic [21:0] bytes_sent, bytes_sent_next;
  logic mem_cmd_done, mem_cmd_done_next;
  logic cache_cmd_done, cache_cmd_done_next;
  logic preinv_done, preinv_done_next;   // pre-write invalidation already done for this packet

  // Completion FSM state, declared here because Stage 2 arbitrates the
  // shared invalidation port against it
  typedef enum logic [2:0] { C_IDLE, C_STS, C_INVALIDATE, C_AW, C_W, C_B } cmpl_state_e;
  cmpl_state_e cmpl_state, cmpl_state_next;
  logic        cmpl_invalid_valid;
  logic [31:0] preinv_start_q, preinv_end_q;   // pre-write invalidation range, registered in S3_CMD

  // A dropped job (packet didn't fit the buffer) never touches either DM -
  // Stage 2 just sinks its bytes out of the shared packet buffer below.
  logic mem_only, cache_header, cache_full_packet;
  assign mem_only           = !s3_op.drop && (s3_op.meta.target_cache != TC_CACHE_ONLY);
  assign cache_header       = !s3_op.drop && ((s3_op.meta.target_cache == TC_MEM_AND_CACHE_HDR) || (s3_op.meta.target_cache == TC_CACHE_ONLY));
  assign cache_full_packet  = (s3_op.meta.target_cache == TC_CACHE_ONLY);

  // A memory-only write (mem_only but not cache_header, i.e. target_cache
  // 00 or the reserved 10) never touches the cache, so any cache line
  // already covering this range is now stale and must be invalidated
  // (by Stage 3, once the write has actually landed).
  // Mode 01 (header through the cache, full packet to memory): the payload
  // lines beyond the header's cache lines bypass the cache, so stale lines
  // over [hdr_line_end, end] are invalidated after the write (the header
  // lines hold written-through data and must stay). The pre-write
  // invalidation (S3_PREINV) covers the whole range [addr, end] in every
  // memory mode, header lines included: a dirty line left there by an
  // earlier use of the buffer is dropped before the header is written
  // through the cache, so it can't be evicted over the new memory data.
  logic needs_invalidate, mode01_payload;
  logic preinv_needed;   // pre-write invalidation of the whole packet range [addr, end]: every packet that goes to memory (modes 00, 01, 10)
  logic needs_invalidate_d, mode01_payload_d;
  logic [31:0] inval_start32, inval_end32;

  // Stage 2 -> Stage 3 completion job, one per non-dropped packet, pushed
  // when its DM commands are issued (DMs complete in command order, so
  // Stage 3 can pair each job with the next status word of each DM it used)
  typedef struct packed {
    logic [HEAD_WIDTH-1:0] desc_idx;
    logic [31:0]           addr;
    logic [15:0]           size16;     // header + payload bytes = VALID descriptor len (D14)
    logic [31:0]           inval_start;
    logic [31:0]           inval_end;  // inclusive
    logic                  wait_mem;   // a mem DM command was issued
    logic                  wait_cache; // a cache DM command was issued
    logic                  invalidate;
  } cmpl_job_t;

  logic      cmpl_fifo_full, cmpl_fifo_wr_en, cmpl_fifo_empty, cmpl_fifo_rd_en;
  cmpl_job_t cmpl_fifo_din, cmpl_fifo_dout;

  // Everything below that depends only on s3_op is registered in two
  // free-running stages (no enable, so no extra fanout). s3_op is loaded in
  // S3_IDLE; S3_PREP0 / S3_PREP1 give the stages time to settle, so every
  // value is stable from the first S3_CMD cycle on (+2 cycles per packet).
  //   stage A (from s3_op):   packet_size, hdr_ext_bytes
  //   stage B (from stage A): cache_bytes, mode01_payload, needs_invalidate,
  //                           inval_start32/inval_end32, the room flags
  logic [21:0] packet_size;      // stage A
  logic [21:0] hdr_ext_bytes;    // stage A

  // Bytes written through the cache DM, from the buffer start. In mode 01
  // the header is extended up to the end of the cache line it ends in
  // (capped at the packet end): the cache fills a whole line from memory on
  // a write miss, and that fill may run before the mem DM's write of the
  // same bytes lands. Writing every packet byte of each touched line through
  // the cache overrides whatever the fill read, so the line matches what
  // the mem DM writes and a later eviction can't put stale bytes back.
  // hdr_ext_bytes = roundup(addr + header_size, line) - addr; as the line
  // size is a power of two this only needs the offset inside the line.
  localparam int unsigned L_LINE_MASK = CACHE_LINE_BYTES - 1;
  logic [21:0] hdr_off, hdr_off_end, hdr_off_end_up;
  assign hdr_off        = 22'(s3_op.addr & 32'(L_LINE_MASK));
  assign hdr_off_end    = hdr_off + 22'(s3_op.meta.header_size);
  assign hdr_off_end_up = (hdr_off_end + 22'(L_LINE_MASK)) & ~22'(L_LINE_MASK);

  always_ff @(posedge clk) begin : s3_stage_a_ff
    packet_size   <= s3_op.meta.payload_size + s3_op.meta.header_size;
    hdr_ext_bytes <= hdr_off_end_up - hdr_off;
  end : s3_stage_a_ff

  logic [21:0] cache_bytes;      // stage B
  logic        hdr_covers_pkt_q; // stage B: the line-extended header already covers the whole packet
  logic        hdr_covers_pkt;
  assign hdr_covers_pkt = (hdr_ext_bytes >= packet_size);

  assign mode01_payload_d   = cache_header && !cache_full_packet && !hdr_covers_pkt;
  assign needs_invalidate_d = (mem_only && !cache_header) || mode01_payload_d;

  always_ff @(posedge clk) begin : s3_stage_b_ff
    hdr_covers_pkt_q <= hdr_covers_pkt;
    cache_bytes      <= (cache_full_packet || hdr_covers_pkt) ? packet_size : hdr_ext_bytes;
    mode01_payload   <= mode01_payload_d;
    needs_invalidate <= needs_invalidate_d;
    preinv_needed    <= mem_only;
    inval_start32    <= mode01_payload_d ? (s3_op.addr + 32'(hdr_ext_bytes)) : s3_op.addr;
    inval_end32      <= s3_op.addr + 32'(packet_size) - 32'd1;
  end : s3_stage_b_ff

  logic cache_active_beat;
  logic [21:0] cache_valid_bytes;
  assign cache_active_beat = cache_header && (cache_full_packet || bytes_sent < cache_bytes);
  assign cache_valid_bytes = (cache_bytes > bytes_sent) ? (cache_bytes - bytes_sent) : 22'd0;

  logic mem_stream_full, cache_stream_full;
  logic cache_room;   // the cache stream buffer can take this packet's cache bytes without blocking
  logic cache_room_pkt_q, cache_room_ext_q;   // room flags for the two cache_bytes candidates (packet_size / hdr_ext_bytes)


  always_ff @(posedge clk) begin : s3_ff
    if (!rstn) begin
      s3_state       <= S3_IDLE;
      mem_cmd_done   <= 1'b0;
      cache_cmd_done <= 1'b0;
      preinv_done    <= 1'b0;
      bytes_sent     <= '0;
    end else begin
      s3_state       <= s3_state_next;
      s3_op          <= s3_op_next;
      mem_cmd_done   <= mem_cmd_done_next;
      cache_cmd_done <= cache_cmd_done_next;
      preinv_done    <= preinv_done_next;
      bytes_sent     <= bytes_sent_next;
    end
  end : s3_ff

  // s3_op is stable from the first S3_CMD cycle, S3_PREINV starts at the
  // earliest one cycle later: the range is registered off the Stage 2 adders
  always_ff @(posedge clk) begin : preinv_range_ff
    if (s3_state == S3_CMD) begin
      preinv_start_q <= s3_op.addr;   // whole packet, header lines included (the post-write range inval_start32 skips them in mode 01)
      preinv_end_q   <= inval_end32;
    end
  end : preinv_range_ff

  always_comb begin : s3_comb
    s3_state_next       = s3_state;
    s3_op_next          = s3_op;
    mem_cmd_done_next   = mem_cmd_done;
    cache_cmd_done_next = cache_cmd_done;
    preinv_done_next    = preinv_done;
    bytes_sent_next     = bytes_sent;

    s2_fifo_rd_en = 1'b0;
    pkt_tready    = 1'b0;

    // Both DMs target the same in-memory buffer address handed back by the
    // descriptor ring (the RISC-V core already filled in addr/len when it
    // set the entry FREE) - the cache hierarchy is transparent, so "cache"
    // vs "mem" only picks which DM path the write goes through, not a
    // different address.
    m_axis_mem_cmd_tvalid   = 1'b0;
    m_axis_mem_cmd_tdata    = build_dm_cmd(s3_op.addr, packet_size);
    m_axis_cache_cmd_tvalid = 1'b0;
    m_axis_cache_cmd_tdata  = build_dm_cmd(s3_op.addr, cache_bytes);

    metadata_out       = s3_op.meta;
    metadata_out.opcode = s3_op.drop ? OUT_OF_MEM : WRITE_ACK;
    // return the allocated buffer address (0 for a dropped packet) in the
    // ACK's target_address, for debugging
    metadata_out.target_address = s3_op.addr;
    metadata_out_valid  = 1'b0;

    cmpl_fifo_wr_en = 1'b0;
    cmpl_fifo_din   = '{desc_idx:   s3_op.desc_idx,
                        addr:       s3_op.addr,
                        size16:     packet_size[15:0],
                        inval_start: inval_start32,
                        inval_end:   inval_end32,
                        wait_mem:   mem_only,
                        wait_cache: cache_header,
                        invalidate: needs_invalidate};

    case (s3_state)
      S3_IDLE: begin
        if (!s2_fifo_empty) begin
          s3_op_next          = s2_buff_dout;
          s2_fifo_rd_en        = 1'b1;
          mem_cmd_done_next   = 1'b0;
          cache_cmd_done_next = 1'b0;
          preinv_done_next    = 1'b0;
          bytes_sent_next      = '0;
          s3_state_next        = S3_PREP0;
        end
      end

      S3_PREP0: s3_state_next = S3_PREP1;
      S3_PREP1: s3_state_next = S3_CMD;

      S3_CMD: begin
        if (s3_op.drop) begin
          // packet didn't fit the buffer - no DM command to issue, just ack
          // OUT_OF_MEM and fall through to sink the packet's bytes
          metadata_out_valid = 1'b1;
          s3_state_next       = S3_STREAM;
        end else if (preinv_needed && !preinv_done) begin
          // pre-write invalidation: drop (dirty or clean) cache lines over
          // the range before any DM write is issued, so a stale dirty line
          // can't be evicted over the new data. The invalidation port is
          // shared with Stage 3: only start when Stage 3 is neither using
          // nor about to use it (it holds off while s3_state == S3_PREINV)
          if (cmpl_state != C_STS && cmpl_state != C_INVALIDATE) s3_state_next = S3_PREINV;
        end else if (!cmpl_fifo_full) begin
          // Stage 2 is the only cmpl_fifo writer, so having room here means
          // there is still room when the job is pushed below
          // No DM command before the cache stream buffer has room for the
          // packet's cache bytes (mode 01 only, see cache_room): once the
          // mem DM has its AW out it owns the shared HBM W lane until the
          // packet's last beat, and a full cache stream buffer would stall
          // that beat behind a cache DM that is itself waiting for the lane
          // (cache eviction write-back) - a circular wait.
          m_axis_mem_cmd_tvalid   = mem_only && !mem_cmd_done && cache_room;
          m_axis_cache_cmd_tvalid = cache_header && !cache_cmd_done && cache_room;

          if (m_axis_mem_cmd_tvalid && m_axis_mem_cmd_tready) mem_cmd_done_next = 1'b1;
          if (m_axis_cache_cmd_tvalid && m_axis_cache_cmd_tready) cache_cmd_done_next = 1'b1;

          if ((!mem_only || mem_cmd_done_next) && (!cache_header || cache_cmd_done_next)) begin
            metadata_out_valid = 1'b1;
            cmpl_fifo_wr_en    = 1'b1;
            s3_state_next       = S3_STREAM;
          end
        end
      end

      S3_PREINV: begin
        // invalid_valid is held (see invalidation port mux) until done
        if (invalid_done) begin
          preinv_done_next = 1'b1;
          s3_state_next    = S3_CMD;
        end
      end

      S3_STREAM: begin
        pkt_tready = (!mem_only || !mem_stream_full) && (!cache_active_beat || !cache_stream_full);

        if (pkt_tvalid && pkt_tready) begin
          bytes_sent_next = bytes_sent + $countones(pkt_tkeep);
          if (pkt_tlast) begin
            s3_state_next = S3_IDLE;
          end
        end
      end

      default: s3_state_next = S3_IDLE;
    endcase
  end : s3_comb

  // -------------------------------------------------------------------------
  // Per-DM packet stream buffers
  // -------------------------------------------------------------------------
  logic mem_stream_wr_en;
  logic [DATA_WIDTH-1:0] mem_stream_din;
  logic [KEEP_WIDTH-1:0] mem_stream_keep_din;
  logic mem_stream_last_din;
  logic mem_stream_full_n;

  assign mem_stream_wr_en    = (s3_state == S3_STREAM) && mem_only && pkt_tvalid && pkt_tready;
  assign mem_stream_din      = pkt_tdata;
  assign mem_stream_keep_din = pkt_tkeep;
  assign mem_stream_last_din = pkt_tlast;

  xpm_fifo_axis #(
    .ECC_MODE("no_ecc"), .FIFO_MEMORY_TYPE("auto"),
    .FIFO_DEPTH(DM_STREAM_FIFO_DEPTH), .TDATA_WIDTH(DATA_WIDTH)
  ) mem_stream_fifo_inst (
    .m_aclk(clk), .s_aclk(clk), .s_aresetn(rstn),
    .s_axis_tvalid(mem_stream_wr_en), .s_axis_tready(mem_stream_full_n),
    .s_axis_tdata(mem_stream_din), .s_axis_tkeep(mem_stream_keep_din),
    .s_axis_tlast(mem_stream_last_din), .s_axis_tuser('0),
    .s_axis_tdest(1'b0), .s_axis_tid(1'b0), .s_axis_tstrb('0),
    .m_axis_tvalid(m_axis_mem_tvalid), .m_axis_tready(m_axis_mem_tready),
    .m_axis_tdata(m_axis_mem_tdata), .m_axis_tkeep(m_axis_mem_tkeep),
    .m_axis_tlast(m_axis_mem_tlast), .m_axis_tuser(), .m_axis_tdest(), .m_axis_tid(), .m_axis_tstrb(),
    .injectsbiterr_axis(1'b0), .injectdbiterr_axis(1'b0)
  );
  assign mem_stream_full = !mem_stream_full_n;

  logic cache_stream_wr_en;
  logic [DATA_WIDTH-1:0] cache_stream_din;
  logic [KEEP_WIDTH-1:0] cache_stream_keep_din;
  logic cache_stream_last_din;
  logic cache_stream_full_n;

  assign cache_stream_wr_en    = (s3_state == S3_STREAM) && cache_active_beat && pkt_tvalid && pkt_tready;
  assign cache_stream_din      = pkt_tdata;
  assign cache_stream_keep_din = cache_full_packet ? pkt_tkeep : (partial_keep(cache_valid_bytes) & pkt_tkeep);
  assign cache_stream_last_din = cache_full_packet ? pkt_tlast : (cache_valid_bytes <= KEEP_WIDTH);
  assign cache_stream_full     = !cache_stream_full_n;

  xpm_fifo_axis #(
    .ECC_MODE("no_ecc"), .FIFO_MEMORY_TYPE("auto"),
    .FIFO_DEPTH(DM_STREAM_FIFO_DEPTH), .TDATA_WIDTH(DATA_WIDTH)
  ) cache_stream_fifo_inst (
    .m_aclk(clk), .s_aclk(clk), .s_aresetn(rstn),
    .s_axis_tvalid(cache_stream_wr_en), .s_axis_tready(cache_stream_full_n),
    .s_axis_tdata(cache_stream_din), .s_axis_tkeep(cache_stream_keep_din),
    .s_axis_tlast(cache_stream_last_din), .s_axis_tuser('0),
    .s_axis_tdest(1'b0), .s_axis_tid(1'b0), .s_axis_tstrb('0),
    .m_axis_tvalid(m_axis_cache_tvalid), .m_axis_tready(m_axis_cache_tready),
    .m_axis_tdata(m_axis_cache_tdata), .m_axis_tkeep(m_axis_cache_tkeep),
    .m_axis_tlast(m_axis_cache_tlast), .m_axis_tuser(), .m_axis_tdest(), .m_axis_tid(), .m_axis_tstrb(),
    .injectsbiterr_axis(1'b0), .injectdbiterr_axis(1'b0)
  );

  // Occupancy of the cache stream buffer, counted on its two handshakes
  // (only Stage 2 writes it, so the free space can only grow while a packet
  // waits in S3_CMD). A packet written through both DMs (mode 01) needs room
  // for all its cache beats up front; CACHE_ROOM_MARGIN covers the FIFO's
  // output stage / full-flag latency.
  localparam int unsigned CACHE_ROOM_MARGIN = 4;
  localparam int unsigned CACHE_OCC_W       = $clog2(DM_STREAM_FIFO_DEPTH + 1);
  logic [CACHE_OCC_W-1:0] cache_occ;

  always_ff @(posedge clk) begin : cache_occ_ff
    if (!rstn) cache_occ <= '0;
    else       cache_occ <= cache_occ + CACHE_OCC_W'(cache_stream_wr_en)
                                      - CACHE_OCC_W'(m_axis_cache_tvalid && m_axis_cache_tready);
  end : cache_occ_ff

  // Room flags. The check occ + ceil(x / KEEP_WIDTH) + MARGIN <= DEPTH is
  // the same as x <= (DEPTH - MARGIN - occ) * KEEP_WIDTH (with
  // DEPTH - MARGIN - occ >= 0), so occ is first turned into a byte count
  // (cache_avail_bytes_q, free-running) and each candidate cache_bytes value
  // is compared against it into a registered flag. occ only grows while
  // S3_STREAM writes the FIFO; the flags lag occ by two cycles and a packet
  // is in S3_CMD at least three cycles after its predecessor's last write,
  // so a flag seen in S3_CMD is never optimistic (a pop only makes it late).
  localparam int unsigned L_KEEP_SHIFT = $clog2(KEEP_WIDTH);
  logic        cache_avail_ok_q;
  logic [31:0] cache_avail_bytes_q;

  always_ff @(posedge clk) begin : cache_room_ff
    cache_avail_ok_q    <= (32'(cache_occ) + 32'(CACHE_ROOM_MARGIN) <= 32'(DM_STREAM_FIFO_DEPTH));
    cache_avail_bytes_q <= (32'(DM_STREAM_FIFO_DEPTH) - 32'(CACHE_ROOM_MARGIN) - 32'(cache_occ)) << L_KEEP_SHIFT;
    cache_room_pkt_q    <= cache_avail_ok_q && (32'(packet_size)   <= cache_avail_bytes_q);
    cache_room_ext_q    <= cache_avail_ok_q && (32'(hdr_ext_bytes) <= cache_avail_bytes_q);
  end : cache_room_ff

  // mem_only && cache_header excludes cache_full_packet, so cache_bytes is
  // packet_size when the header covers the packet, hdr_ext_bytes otherwise
  assign cache_room = !(mem_only && cache_header)
                      || (hdr_covers_pkt_q ? cache_room_pkt_q : cache_room_ext_q);

`ifndef SYNTHESIS
  // a mode-01 packet whose cache part can never fit would wait forever
  logic [21:0] cache_need_beats;
  assign cache_need_beats = (cache_bytes + 22'(KEEP_WIDTH - 1)) / 22'(KEEP_WIDTH);
  always @(posedge clk) begin
    if (rstn && s3_state == S3_CMD && mem_only && cache_header
        && cache_need_beats + 22'(CACHE_ROOM_MARGIN) > 22'(DM_STREAM_FIFO_DEPTH))
      $error("dm_control: mode-01 cache part (%0d beats) exceeds DM_STREAM_FIFO_DEPTH-%0d (%m)", cache_need_beats, CACHE_ROOM_MARGIN);
  end
`endif

  // -------------------------------------------------------------------------
  // Stage 3: Completion
  //
  // Per packet, in order: wait for the S2MM status of every DM the packet
  // was written through (posted only after that write's B response, i.e.
  // the data is in memory/cache), invalidate the cache over the packet's
  // range if it was a memory-only write, then mark its descriptor VALID -
  // the core may only process the buffer once it reads VALID, so it can
  // never observe the data (or a stale cache line) before it has landed.
  // -------------------------------------------------------------------------
  xpm_fifo_sync #(
    .DOUT_RESET_VALUE("0"), .ECC_MODE("no_ecc"), .FIFO_MEMORY_TYPE("auto"),
    .FIFO_READ_LATENCY(1), .FIFO_WRITE_DEPTH(16),
    .WRITE_DATA_WIDTH($bits(cmpl_job_t)), .READ_DATA_WIDTH($bits(cmpl_job_t)), .READ_MODE("fwft")
  ) cmpl_fifo (
    .wr_clk(clk), .rst(!rstn), .din(cmpl_fifo_din), .wr_en(cmpl_fifo_wr_en), .full(cmpl_fifo_full),
    .dout(cmpl_fifo_dout), .rd_en(cmpl_fifo_rd_en), .empty(cmpl_fifo_empty)
  );

  // Completed-but-not-yet-consumed writes per DM. Statuses arrive in command
  // order, so the head job just takes the oldest one of each DM it used.
  // Outstanding commands per DM <= cmpl_fifo depth, so this never wraps.
  localparam int STS_CNT_WIDTH = $clog2(16) + 2;
  logic [STS_CNT_WIDTH-1:0] mem_sts_cnt, cache_sts_cnt;
  logic                     mem_sts_take, cache_sts_take;

  assign s_axis_mem_sts_tready   = 1'b1;
  assign s_axis_cache_sts_tready = 1'b1;

  always_ff @(posedge clk) begin : cmpl_ff
    if (!rstn) begin
      cmpl_state    <= C_IDLE;
      mem_sts_cnt   <= '0;
      cache_sts_cnt <= '0;
    end else begin
      cmpl_state    <= cmpl_state_next;
      mem_sts_cnt   <= mem_sts_cnt   + s_axis_mem_sts_tvalid   - mem_sts_take;
      cache_sts_cnt <= cache_sts_cnt + s_axis_cache_sts_tvalid - cache_sts_take;
    end
  end : cmpl_ff

  // job fields are read straight off the FWFT head, popped only in C_B
  assign cmpl_desc_idx = cmpl_fifo_dout.desc_idx;
  assign cmpl_desc     = '{addr: cmpl_fifo_dout.addr, len: cmpl_fifo_dout.size16, tag: VALID};

  // Invalidation port: Stage 2 (pre-write, S3_PREINV) or Stage 3 (post-write,
  // C_INVALIDATE); the two never overlap (arbitration in S3_CMD / C_STS)
  assign invalid_valid         = (s3_state == S3_PREINV) || cmpl_invalid_valid;
  assign invalid_address_start = (s3_state == S3_PREINV) ? preinv_start_q : cmpl_fifo_dout.inval_start;
  assign invalid_address_end   = (s3_state == S3_PREINV) ? preinv_end_q   : cmpl_fifo_dout.inval_end;

  always_comb begin : cmpl_comb
    cmpl_state_next = cmpl_state;

    cmpl_fifo_rd_en = 1'b0;
    mem_sts_take    = 1'b0;
    cache_sts_take  = 1'b0;
    cmpl_invalid_valid = 1'b0;
    cmpl_wr_req             = 1'b0;
    cmpl_aw_valid           = 1'b0;
    cmpl_w_valid            = 1'b0;
    cmpl_b_ready            = 1'b0;

    case (cmpl_state)
      C_IDLE: begin
        if (!cmpl_fifo_empty) cmpl_state_next = C_STS;
      end

      C_STS: begin
        // wait until every DM this packet went through has completed it
        if ((!cmpl_fifo_dout.wait_mem   || mem_sts_cnt   != '0) &&
            (!cmpl_fifo_dout.wait_cache || cache_sts_cnt != '0)) begin
          // hold the statuses (take nothing) while Stage 2's pre-write
          // invalidation owns the invalidation port
          if (!cmpl_fifo_dout.invalidate || s3_state != S3_PREINV) begin
            mem_sts_take    = cmpl_fifo_dout.wait_mem;
            cache_sts_take  = cmpl_fifo_dout.wait_cache;
            cmpl_state_next = cmpl_fifo_dout.invalidate ? C_INVALIDATE : C_AW;
          end
        end
      end

      C_INVALIDATE: begin
        cmpl_invalid_valid = 1'b1;
        if (invalid_done) cmpl_state_next = C_AW;
      end

      C_AW: begin
        cmpl_wr_req   = 1'b1;
        cmpl_aw_valid = (wr_owner == WR_CMPL);
        if (cmpl_aw_valid && axim_desc.aw_ready) cmpl_state_next = C_W;
      end

      C_W: begin
        cmpl_w_valid = 1'b1;
        if (axim_desc.w_ready) cmpl_state_next = C_B;
      end

      C_B: begin
        cmpl_b_ready = 1'b1;
        if (axim_desc.b_valid) begin
          cmpl_fifo_rd_en = 1'b1;
          cmpl_state_next = C_IDLE;
        end
      end

      default: cmpl_state_next = C_IDLE;
    endcase
  end : cmpl_comb

`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (rstn && cmpl_fifo_wr_en && packet_size[21:16] != '0)
      $error("[%m] packet size %0d does not fit the 16-bit descriptor len", packet_size);
  end

  // a DM write error still completes the descriptor (so the ring keeps
  // moving), but the buffer contents can't be trusted
  always_ff @(posedge clk) begin
    if (rstn && s_axis_mem_sts_tvalid && !s_axis_mem_sts_tdata[7])
      $error("[%m] mem DataMover write error, status=0x%02h", s_axis_mem_sts_tdata);
    if (rstn && s_axis_cache_sts_tvalid && !s_axis_cache_sts_tdata[7])
      $error("[%m] cache DataMover write error, status=0x%02h", s_axis_cache_sts_tdata);
  end
`endif

  `ifdef __simulation__

    // -------------------------------------------------------------------------
    // Simulation Telemetry
    // -------------------------------------------------------------------------
    int dm_control_log_f;

    initial begin
      // one trace file per instance (%m = hierarchical path of this dm_control)
      dm_control_log_f = $fopen($sformatf("dm_control_trace.%m.log"), "w");
    end

    final begin
      $fclose(dm_control_log_f);
    end

    // Metadata In
    always @(posedge clk) begin
      if (metadata_in_valid && metadata_in_ready)
        $fdisplay(dm_control_log_f,
          "[%0t] META IN    : opcode=%s index=%0d target_cache=%b payload_size=%0d header_size=%0d target_address=%h",
          $time, metadata_in.opcode.name(), metadata_in.index, metadata_in.target_cache,
          metadata_in.payload_size, metadata_in.header_size, metadata_in.target_address);
    end

    // Descriptor Ring AXI: read command issue
    always @(posedge clk) begin
      if (axim_desc.ar_valid && axim_desc.ar_ready)
        $fdisplay(dm_control_log_f, "[%0t] DESC AR    : addr=%h head_ptr=%0d", $time, axim_desc.ar_addr, head_ptr);
    end

    // Descriptor Ring AXI: read command return data
    desc_t dm_control_log_r_view;
    always @(posedge clk) begin
      dm_control_log_r_view = axim_desc.r_data;
      if (axim_desc.r_valid && axim_desc.r_ready)
        $fdisplay(dm_control_log_f, "[%0t] DESC R     : addr=%h len=%0d tag=%s",
          $time, dm_control_log_r_view.addr, dm_control_log_r_view.len, dm_control_log_r_view.tag.name());
    end

    // Stage 1 -> Stage 2 handoff (successful allocation or drop)
    always @(posedge clk) begin
      if (s2_fifo_wr_en && !s2_fifo_full)
        $fdisplay(dm_control_log_f, "[%0t] ALLOC DONE : drop=%b addr=%h payload_size=%0d",
          $time, s2_buff_din.drop, s2_buff_din.addr, s2_buff_din.meta.payload_size);
    end

    // Data Mover command issue
    always @(posedge clk) begin
      if (m_axis_mem_cmd_tvalid && m_axis_mem_cmd_tready)
        $fdisplay(dm_control_log_f, "[%0t] MEM CMD    : addr=%h btt=%0d", $time, s3_op.addr, packet_size);
      if (m_axis_cache_cmd_tvalid && m_axis_cache_cmd_tready)
        $fdisplay(dm_control_log_f, "[%0t] CACHE CMD  : addr=%h btt=%0d",
          $time, s3_op.addr, cache_bytes);
    end

    // Stage 3: DM write status, invalidation, descriptor VALID writeback
    always @(posedge clk) begin
      if (s_axis_mem_sts_tvalid)
        $fdisplay(dm_control_log_f, "[%0t] MEM STS    : status=%02h", $time, s_axis_mem_sts_tdata);
      if (s_axis_cache_sts_tvalid)
        $fdisplay(dm_control_log_f, "[%0t] CACHE STS  : status=%02h", $time, s_axis_cache_sts_tdata);
      if (cmpl_state == C_STS && (mem_sts_take || cache_sts_take))
        $fdisplay(dm_control_log_f, "[%0t] WRITE DONE : addr=%h mem=%b cache=%b", $time, cmpl_fifo_dout.addr, mem_sts_take, cache_sts_take);
      if (cmpl_state == C_INVALIDATE && invalid_done)
        $fdisplay(dm_control_log_f, "[%0t] INVAL DONE : start=%h end=%h", $time, invalid_address_start, invalid_address_end);
      if (cmpl_state == C_B && axim_desc.b_valid)
        $fdisplay(dm_control_log_f, "[%0t] DESC VALID : idx=%0d addr=%h len=%0d", $time, cmpl_desc_idx, cmpl_desc.addr, cmpl_desc.len);
    end

    // Metadata Out (ack)
    always @(posedge clk) begin
      if (metadata_out_valid)
        $fdisplay(dm_control_log_f, "[%0t] META OUT   : opcode=%s index=%0d", $time, metadata_out.opcode.name(), metadata_out.index);
    end

  `endif

endmodule
