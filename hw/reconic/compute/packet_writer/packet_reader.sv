// packet_reader (PR): walks the TX descriptor ring, issues one MM2S command per packet
// (up to MAX_INFLIGHT in flight) and streams the data out. Spec: dpa/doc/uarch_pw_pr.md section 2.
//
// Three cooperating pipelines sharing a per-slot table:
//   fetch    : descriptor read bursts (AR/R), slot allocation, MM2S command issue
//   complete : in-order MM2S status pairing, in-order descriptor write-back (AW, W next cycle)
//   TX       : combinational pass-through of the MM2S stream, tuser_size from the slot table
module packet_reader
  import desc_pkg::*;
  import kvs_pkg::*;
#(
  parameter int unsigned MAX_INFLIGHT      = 32,     // power of two, 2..NUM_DESC/2
  parameter int unsigned FETCH_BURST       = 8,      // power of two, 1..16
  parameter int unsigned POLL_BACKOFF      = 64,     // cycles between polls after a not-VALID entry
  parameter int unsigned RING_BASE         = 'hC00,  // byte address of TX ring in desc_mem
  parameter int unsigned NUM_DESC          = desc_pkg::NUM_TX_DESC, // TX ring entries (power of two)
  parameter int unsigned CACHE_LINE_BYTES  = cache_ss_pkg::CACHE_BLOCK_SIZE
) (
  input  logic        clk,
  input  logic        rstn,

  // Descriptor ring memory (AXI4 master): AR bursts of 1..FETCH_BURST beats, AW/W single beat
  AXI_BUS.Master      axim_pr_to_desc,

  // MM2S command (PG022)
  output logic        m_axis_mm2s_cmd_tvalid,
  output logic [79:0] m_axis_mm2s_cmd_tdata,
  input  logic        m_axis_mm2s_cmd_tready,

  // MM2S status (always accepted)
  input  logic        s_axis_mm2s_sts_tvalid,
  input  logic [7:0]  s_axis_mm2s_sts_tdata,
  output logic        s_axis_mm2s_sts_tready,

  // MM2S data
  input  logic         s_axis_mm2s_tvalid,
  input  logic [511:0] s_axis_mm2s_tdata,
  input  logic [63:0]  s_axis_mm2s_tkeep,
  input  logic         s_axis_mm2s_tlast,
  output logic         s_axis_mm2s_tready,

  // Packet out
  output logic         m_axis_tx_tvalid,
  output logic [511:0] m_axis_tx_tdata,
  output logic [63:0]  m_axis_tx_tkeep,
  output logic         m_axis_tx_tlast,
  input  logic         m_axis_tx_tready,
  output logic [15:0]  m_axis_tx_tuser_size,

  // Debug counters
  output logic [31:0] dbg_pkt_cnt,   // packets completed OK
  output logic [31:0] dbg_inv_cnt,   // bad (skipped) entries
  output logic [31:0] dbg_err_cnt    // MM2S-error or desc-B-error packets
);

  // ---------------------------------------------------------------------------
  // Constants
  // ---------------------------------------------------------------------------
  localparam int unsigned L_HEAD_W     = $clog2(NUM_DESC);   // ring index width
  localparam int unsigned L_PTR_W      = L_HEAD_W + 1;              // wrap-safe ring pointer
  localparam int unsigned L_SLOT_W     = (MAX_INFLIGHT > 2) ? $clog2(MAX_INFLIGHT) : 1;  // clamped so an unsupported MAX_INFLIGHT reaches the check below
  localparam int unsigned L_ORD_W      = L_SLOT_W + 1;
  localparam int unsigned L_DESC_SHIFT = $clog2(DESC_WIDTH_BYTES);  // 3
  localparam int unsigned L_BK_W       = (POLL_BACKOFF > 2) ? $clog2(POLL_BACKOFF) : 1;
  localparam int unsigned L_LINE_W     = $clog2(CACHE_LINE_BYTES);
  localparam int unsigned L_B_W        = 8;
  localparam int unsigned L_CMD_W      = 80;

  typedef enum logic [1:0] {
    F_PREP    = 2'd0,
    F_AR      = 2'd1,
    F_R       = 2'd2,
    F_BACKOFF = 2'd3
  } fstate_e;

  // ---------------------------------------------------------------------------
  // Parameter checks (simulation only)
  // ---------------------------------------------------------------------------
  // Elaboration-time check (supported by Questa and Vivado): clear message
  // instead of a part-select error on the slot pointers
  if (MAX_INFLIGHT < 2 || MAX_INFLIGHT > 64 || (MAX_INFLIGHT & (MAX_INFLIGHT - 1)) != 0) begin : gen_chk_max_inflight
    $fatal(1, "packet_reader: MAX_INFLIGHT=%0d unsupported, must be a power of two in 2..64", MAX_INFLIGHT);
  end

`ifndef SYNTHESIS
  initial begin
    if (MAX_INFLIGHT < 2 || (MAX_INFLIGHT & (MAX_INFLIGHT - 1)) != 0 || MAX_INFLIGHT > NUM_DESC / 2)
      $error("packet_reader: MAX_INFLIGHT=%0d must be a power of two in 2..NUM_DESC/2", MAX_INFLIGHT);
    if (FETCH_BURST < 1 || FETCH_BURST > 16 || (FETCH_BURST & (FETCH_BURST - 1)) != 0)
      $error("packet_reader: FETCH_BURST=%0d must be a power of two in 1..16", FETCH_BURST);
    if (CACHE_LINE_BYTES < 64 || (CACHE_LINE_BYTES & (CACHE_LINE_BYTES - 1)) != 0)
      $error("packet_reader: CACHE_LINE_BYTES=%0d must be a power of two >= 64", CACHE_LINE_BYTES);
    if (POLL_BACKOFF < 1)
      $error("packet_reader: POLL_BACKOFF must be >= 1");
    if (DESC_WIDTH_BYTES != 8)
      $error("packet_reader: descriptor must be 8 bytes");
    if ($bits(axim_pr_to_desc.ar_addr) != 32 || $bits(axim_pr_to_desc.r_data) != 64)
      $error("packet_reader: desc port must be 32-bit address / 64-bit data");
  end
`endif

  // ---------------------------------------------------------------------------
  // Functions
  // ---------------------------------------------------------------------------
  function automatic logic [31:0] desc_addr(input logic [L_HEAD_W-1:0] idx);
    return 32'(RING_BASE) | (32'(idx) << L_DESC_SHIFT);
  endfunction

  // MM2S command, same layout as dm_control.build_dm_cmd: BTT[22:0], TYPE[23]=1, EOF[30]=1,
  // SADDR[32 +: MEM_ADDR_WIDTH], TAG[32+MEM_ADDR_WIDTH +: 4] = 0
  function automatic logic [L_CMD_W-1:0] build_cmd(input logic [31:0] addr, input logic [15:0] len);
    logic [L_CMD_W-1:0] cmd;
    cmd = '0;
    cmd[22:0]                        = 23'(len);
    cmd[23]                          = 1'b1;
    cmd[30]                          = 1'b1;
    cmd[32 +: MEM_ADDR_WIDTH]        = addr[MEM_ADDR_WIDTH-1:0];
    cmd[32 + MEM_ADDR_WIDTH +: 4]    = 4'd0;
    return cmd;
  endfunction

  // ---------------------------------------------------------------------------
  // State
  // ---------------------------------------------------------------------------
  fstate_e              fstate_q, fstate_d;
  logic [L_PTR_W-1:0]   fch_ptr_q, cmp_ptr_q;
  logic [L_ORD_W-1:0]   ord_wr_q, ord_tx_q, ord_sts_q;
  logic [31:0]          ar_addr_q;
  logic [3:0]           ar_len_q;
  logic                 stop_q;
  logic                 poll_one_q;   // after a not-VALID stop: re-poll with a 1-entry fetch until an entry is VALID
  logic [L_BK_W-1:0]    bk_cnt_q;
  logic                 cmd_v_q;
  logic [L_CMD_W-1:0]   cmd_d_q;
  logic                 wb_w_q;
  logic [L_B_W-1:0]     b_out_q;
  logic [31:0]          pkt_cnt_q, inv_cnt_q, err_cnt_q;

  // slot table
  logic [31:0]                 s_addr_q [MAX_INFLIGHT];
  logic [15:0]                 s_len_q  [MAX_INFLIGHT];
  logic [MAX_INFLIGHT-1:0]     s_skip_q, s_done_q, s_err_q;
  logic [L_SLOT_W-1:0]         ord_q    [MAX_INFLIGHT];
  logic [15:0]                 ord_len_q [MAX_INFLIGHT];   // len of the packet of each issued command, by command order

  // ---------------------------------------------------------------------------
  // Derived combinational values
  // ---------------------------------------------------------------------------
  logic [L_PTR_W-1:0]   inflight;
  logic [L_HEAD_W-1:0]  fch_idx, cmp_idx;
  logic [L_SLOT_W-1:0]  fch_slot, cmp_slot;
  logic [L_PTR_W-1:0]   free_slots, ring_left, n_beats;

  assign inflight = fch_ptr_q - cmp_ptr_q;
  assign fch_idx  = fch_ptr_q[L_HEAD_W-1:0];
  assign cmp_idx  = cmp_ptr_q[L_HEAD_W-1:0];
  assign fch_slot = fch_ptr_q[L_SLOT_W-1:0];
  assign cmp_slot = cmp_ptr_q[L_SLOT_W-1:0];

  always_comb begin
    free_slots = L_PTR_W'(MAX_INFLIGHT) - inflight;
    ring_left  = L_PTR_W'(NUM_DESC) - L_PTR_W'(fch_idx);
    n_beats    = free_slots;
    if (n_beats > L_PTR_W'(FETCH_BURST)) n_beats = L_PTR_W'(FETCH_BURST);
    if (poll_one_q)                      n_beats = L_PTR_W'(1);
    if (n_beats > ring_left)             n_beats = ring_left;
  end

  // ---------------------------------------------------------------------------
  // Descriptor read channel
  // ---------------------------------------------------------------------------
  desc_t        r_desc;
  logic         r_beat_fire;
  logic         r_beat_valid_entry;   // a beat that is accepted as VALID entry
  logic         r_beat_stops;         // a beat that sets stop_q
  logic         r_bad_entry;
  logic         cmd_fire;

  assign r_desc = desc_t'(axim_pr_to_desc.r_data);

  assign axim_pr_to_desc.ar_valid  = (fstate_q == F_AR);
  assign axim_pr_to_desc.ar_addr   = ar_addr_q;
  assign axim_pr_to_desc.ar_id     = '0;
  assign axim_pr_to_desc.ar_len    = {4'b0, ar_len_q};
  assign axim_pr_to_desc.ar_size   = 3'd3;
  assign axim_pr_to_desc.ar_burst  = 2'b01;
  assign axim_pr_to_desc.ar_lock   = 1'b0;
  assign axim_pr_to_desc.ar_cache  = '0;
  assign axim_pr_to_desc.ar_prot   = '0;
  assign axim_pr_to_desc.ar_qos    = '0;
  assign axim_pr_to_desc.ar_region = '0;
  assign axim_pr_to_desc.ar_user   = '0;

  assign axim_pr_to_desc.r_ready   = (fstate_q == F_R) && (stop_q || !cmd_v_q || m_axis_mm2s_cmd_tready);

  assign r_beat_fire        = axim_pr_to_desc.r_valid && axim_pr_to_desc.r_ready;
  assign r_beat_stops       = !stop_q && ((axim_pr_to_desc.r_resp != 2'b00) || (r_desc.tag != VALID));
  assign r_beat_valid_entry = !stop_q && !r_beat_stops;
  // D18/F8: len != 0, addr line aligned, addr[31] set
  assign r_bad_entry = (r_desc.len == 16'd0)
                    || ((r_desc.addr & 32'(CACHE_LINE_BYTES - 1)) != 32'd0)
                    || !r_desc.addr[31];

  // ---------------------------------------------------------------------------
  // MM2S command, status, TX pass-through
  // ---------------------------------------------------------------------------
  assign m_axis_mm2s_cmd_tvalid = cmd_v_q;
  assign m_axis_mm2s_cmd_tdata  = cmd_d_q;
  assign cmd_fire               = cmd_v_q && m_axis_mm2s_cmd_tready;

  assign s_axis_mm2s_sts_tready = 1'b1;

  assign m_axis_tx_tvalid   = s_axis_mm2s_tvalid;
  assign m_axis_tx_tdata    = s_axis_mm2s_tdata;
  assign m_axis_tx_tkeep    = s_axis_mm2s_tkeep;
  assign m_axis_tx_tlast    = s_axis_mm2s_tlast;
  assign s_axis_mm2s_tready = m_axis_tx_tready;
  assign m_axis_tx_tuser_size = ord_len_q[ord_tx_q[L_SLOT_W-1:0]];

  logic                 sts_fire, sts_ok, sts_pending;
  logic [L_SLOT_W-1:0]  sts_slot;
  logic                 tx_last_fire;

  assign sts_pending  = (ord_sts_q != ord_wr_q);   // ASSUMED: a status with no command is ignored
  assign sts_fire     = s_axis_mm2s_sts_tvalid && sts_pending;
  assign sts_ok       = s_axis_mm2s_sts_tdata[7];
  assign sts_slot     = ord_q[ord_sts_q[L_SLOT_W-1:0]];
  assign tx_last_fire = s_axis_mm2s_tvalid && m_axis_tx_tready && s_axis_mm2s_tlast;

  // ---------------------------------------------------------------------------
  // Descriptor write-back
  // ---------------------------------------------------------------------------
  logic    ready_wb, aw_fire, w_fire, b_fire, wb_invalid;
  desc_t   wb_desc;

  assign ready_wb   = (inflight != '0) && s_done_q[cmp_slot];
  assign wb_invalid = s_skip_q[cmp_slot] || s_err_q[cmp_slot];
  assign wb_desc    = '{addr: s_addr_q[cmp_slot], len: s_len_q[cmp_slot],
                        tag:  wb_invalid ? INVALID : FREE};

  assign axim_pr_to_desc.aw_valid  = !wb_w_q && ready_wb;
  assign axim_pr_to_desc.aw_addr   = desc_addr(cmp_idx);
  assign axim_pr_to_desc.aw_id     = '0;
  assign axim_pr_to_desc.aw_len    = 8'd0;
  assign axim_pr_to_desc.aw_size   = 3'd3;
  assign axim_pr_to_desc.aw_burst  = 2'b01;
  assign axim_pr_to_desc.aw_lock   = 1'b0;
  assign axim_pr_to_desc.aw_cache  = '0;
  assign axim_pr_to_desc.aw_prot   = '0;
  assign axim_pr_to_desc.aw_qos    = '0;
  assign axim_pr_to_desc.aw_region = '0;
  assign axim_pr_to_desc.aw_atop   = '0;
  assign axim_pr_to_desc.aw_user   = '0;

  assign axim_pr_to_desc.w_valid   = wb_w_q;
  assign axim_pr_to_desc.w_data    = wb_desc;
  assign axim_pr_to_desc.w_strb    = '1;
  assign axim_pr_to_desc.w_last    = 1'b1;
  assign axim_pr_to_desc.w_user    = '0;

  assign axim_pr_to_desc.b_ready   = 1'b1;

  assign aw_fire = axim_pr_to_desc.aw_valid && axim_pr_to_desc.aw_ready;
  assign w_fire  = axim_pr_to_desc.w_valid  && axim_pr_to_desc.w_ready;
  assign b_fire  = axim_pr_to_desc.b_valid;

  // ---------------------------------------------------------------------------
  // Fetch FSM next-state
  // ---------------------------------------------------------------------------
  always_comb begin
    fstate_d = fstate_q;
    unique case (fstate_q)
      F_PREP:    if (free_slots != '0) fstate_d = F_AR;
      F_AR:      if (axim_pr_to_desc.ar_ready) fstate_d = F_R;
      F_R: begin
        if (r_beat_fire && axim_pr_to_desc.r_last)
          fstate_d = (stop_q || r_beat_stops) ? F_BACKOFF : F_PREP;
      end
      F_BACKOFF: if (bk_cnt_q == '0) fstate_d = F_PREP;
      default:   fstate_d = F_PREP;
    endcase
  end

  // ---------------------------------------------------------------------------
  // Control registers (reset)
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk) begin
    if (!rstn) begin
      fstate_q  <= F_PREP;
      fch_ptr_q <= '0;
      cmp_ptr_q <= '0;
      ord_wr_q  <= '0;
      ord_tx_q  <= '0;
      ord_sts_q <= '0;
      stop_q    <= 1'b0;
      poll_one_q <= 1'b0;
      cmd_v_q   <= 1'b0;
      wb_w_q    <= 1'b0;
      b_out_q   <= '0;
      pkt_cnt_q <= '0;
      inv_cnt_q <= '0;
      err_cnt_q <= '0;
      s_skip_q  <= '0;
      s_done_q  <= '0;
      s_err_q   <= '0;
    end else begin
      fstate_q <= fstate_d;

      // fetch: stop flag and entry allocation
      if (fstate_q == F_AR && axim_pr_to_desc.ar_ready) stop_q <= 1'b0;
      if (r_beat_fire && r_beat_stops) begin
        stop_q     <= 1'b1;
        poll_one_q <= 1'b1;
      end
      if (r_beat_fire && r_beat_valid_entry) poll_one_q <= 1'b0;

      if (cmd_fire) cmd_v_q <= 1'b0;

      if (r_beat_fire && r_beat_valid_entry) begin
        fch_ptr_q         <= fch_ptr_q + 1'b1;
        s_skip_q[fch_slot] <= r_bad_entry;
        s_done_q[fch_slot] <= r_bad_entry;
        s_err_q[fch_slot]  <= 1'b0;
        if (r_bad_entry) begin
          inv_cnt_q <= inv_cnt_q + 1'b1;
        end else begin
          cmd_v_q  <= 1'b1;
          ord_wr_q <= ord_wr_q + 1'b1;
        end
      end

      // TX packet boundary
      if (tx_last_fire) ord_tx_q <= ord_tx_q + 1'b1;

      // status handler
      if (sts_fire) begin
        s_done_q[sts_slot] <= 1'b1;
        s_err_q[sts_slot]  <= !sts_ok;
        ord_sts_q          <= ord_sts_q + 1'b1;
        if (sts_ok) pkt_cnt_q <= pkt_cnt_q + 1'b1;
      end

      // write-back
      if (aw_fire) wb_w_q <= 1'b1;
      if (w_fire) begin
        wb_w_q    <= 1'b0;
        cmp_ptr_q <= cmp_ptr_q + 1'b1;
      end
      b_out_q <= b_out_q + L_B_W'(w_fire) - L_B_W'(b_fire);

      // MM2S-error or desc-B-error packets (both may hit in the same cycle)
      err_cnt_q <= err_cnt_q + 32'(sts_fire && !sts_ok)
                             + 32'(b_fire && (axim_pr_to_desc.b_resp != 2'b00));
    end
  end

  // ---------------------------------------------------------------------------
  // Data registers (no reset)
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk) begin
    // descriptor AR parameters, captured in F_PREP so AR stays stable
    if (fstate_q == F_PREP && free_slots != '0) begin
      ar_len_q  <= 4'(n_beats - 1'b1);
      ar_addr_q <= desc_addr(fch_idx);
    end

    if (fstate_q == F_R && r_beat_fire && axim_pr_to_desc.r_last && (stop_q || r_beat_stops))
      bk_cnt_q <= L_BK_W'(POLL_BACKOFF - 1);
    else if (fstate_q == F_BACKOFF && bk_cnt_q != '0)
      bk_cnt_q <= bk_cnt_q - 1'b1;

    if (r_beat_fire && r_beat_valid_entry) begin
      s_addr_q[fch_slot] <= r_desc.addr;
      s_len_q[fch_slot]  <= r_desc.len;
      if (!r_bad_entry) begin
        cmd_d_q                          <= build_cmd(r_desc.addr, r_desc.len);
        ord_q[ord_wr_q[L_SLOT_W-1:0]]    <= fch_slot;
        ord_len_q[ord_wr_q[L_SLOT_W-1:0]] <= r_desc.len;
      end
    end
  end

  assign dbg_pkt_cnt = pkt_cnt_q;
  assign dbg_inv_cnt = inv_cnt_q;
  assign dbg_err_cnt = err_cnt_q;

  // ---------------------------------------------------------------------------
  // Simulation-only assertions (uarch section 2.12)
  // ---------------------------------------------------------------------------
`ifndef SYNTHESIS
  // A1: stability while valid && !ready
  logic         ar_hold_q, aw_hold_q, w_hold_q, cmd_hold_q;
  logic [31:0]  ar_addr_p;   logic [7:0] ar_len_p;
  logic [31:0]  aw_addr_p;
  logic [63:0]  w_data_p;
  logic [L_CMD_W-1:0] cmd_p;

  // A5, A8, packet byte accounting
  logic                 stop_seen_q;
  logic [L_PTR_W-1:0]   stop_ptr_q;
  int unsigned          since_stop_q;
  logic [L_HEAD_W-1:0]  exp_aw_idx_q;
  int unsigned          pkt_bytes_q;
  int unsigned          cmds_issued_q, sts_seen_q;
  int unsigned          aw_cnt_q, w_cnt_q;

  always_ff @(posedge clk) begin
    if (!rstn) begin
      ar_hold_q <= 1'b0; aw_hold_q <= 1'b0; w_hold_q <= 1'b0; cmd_hold_q <= 1'b0;
      stop_seen_q <= 1'b0; since_stop_q <= 0; exp_aw_idx_q <= '0; pkt_bytes_q <= 0;
      cmds_issued_q <= 0; sts_seen_q <= 0; aw_cnt_q <= 0; w_cnt_q <= 0;
    end else begin
      // A1
      if (ar_hold_q  && !(axim_pr_to_desc.ar_valid && axim_pr_to_desc.ar_addr == ar_addr_p
                          && axim_pr_to_desc.ar_len == ar_len_p))
        $error("packet_reader A1: AR dropped or changed before ready");
      if (aw_hold_q  && !(axim_pr_to_desc.aw_valid && axim_pr_to_desc.aw_addr == aw_addr_p))
        $error("packet_reader A1: AW dropped or changed before ready");
      if (w_hold_q   && !(axim_pr_to_desc.w_valid && axim_pr_to_desc.w_data == w_data_p))
        $error("packet_reader A1: W dropped or changed before ready");
      if (cmd_hold_q && !(m_axis_mm2s_cmd_tvalid && m_axis_mm2s_cmd_tdata == cmd_p))
        $error("packet_reader A1: MM2S command dropped or changed before ready");
      ar_hold_q  <= axim_pr_to_desc.ar_valid && !axim_pr_to_desc.ar_ready;
      aw_hold_q  <= axim_pr_to_desc.aw_valid && !axim_pr_to_desc.aw_ready;
      w_hold_q   <= axim_pr_to_desc.w_valid  && !axim_pr_to_desc.w_ready;
      cmd_hold_q <= m_axis_mm2s_cmd_tvalid   && !m_axis_mm2s_cmd_tready;
      ar_addr_p <= axim_pr_to_desc.ar_addr; ar_len_p <= axim_pr_to_desc.ar_len;
      aw_addr_p <= axim_pr_to_desc.aw_addr; w_data_p <= axim_pr_to_desc.w_data;
      cmd_p     <= m_axis_mm2s_cmd_tdata;

      // A2
      if (aw_fire) aw_cnt_q <= aw_cnt_q + 1;
      if (w_fire)  w_cnt_q  <= w_cnt_q + 1;
      if (w_fire && !wb_w_q)
        $error("packet_reader A2: W without preceding AW");
      if (aw_fire && !s_done_q[cmp_slot])
        $error("packet_reader A2: AW before entry is done");
      if (b_fire && b_out_q == '0)
        $error("packet_reader A2: B response with no outstanding write");

      // A3/A9: write-back tag (INVALID for skip/err, FREE otherwise, never BUSY)
      if (w_fire && wb_desc.tag == BUSY)
        $error("packet_reader A9: BUSY tag written");
      if (w_fire && s_skip_q[cmp_slot] && wb_desc.tag != INVALID)
        $error("packet_reader A3: skip entry not written back INVALID");

      // A4
      if (s_axis_mm2s_tvalid && ord_tx_q == ord_wr_q)
        $error("packet_reader A4: TX data with no command pending");
      if (s_axis_mm2s_tvalid && m_axis_tx_tready) begin
        if (s_axis_mm2s_tlast) begin
          if (pkt_bytes_q + $countones(s_axis_mm2s_tkeep) != int'(m_axis_tx_tuser_size))
            $error("packet_reader A4: packet bytes %0d != tuser_size %0d",
                   pkt_bytes_q + $countones(s_axis_mm2s_tkeep), m_axis_tx_tuser_size);
          pkt_bytes_q <= 0;
        end else begin
          pkt_bytes_q <= pkt_bytes_q + $countones(s_axis_mm2s_tkeep);
        end
      end

      // A5
      if (r_beat_fire && r_beat_stops) begin
        stop_ptr_q  <= fch_ptr_q;
        stop_seen_q <= 1'b1;
        since_stop_q <= 0;
      end else if (since_stop_q < 100000) begin
        since_stop_q <= since_stop_q + 1;
      end
      if (fstate_q == F_AR && axim_pr_to_desc.ar_ready) begin
        if (stop_seen_q && fch_ptr_q == stop_ptr_q && since_stop_q < POLL_BACKOFF)
          $error("packet_reader A5: re-poll after %0d cycles < POLL_BACKOFF", since_stop_q);
        stop_seen_q <= 1'b0;
      end

      // A6
      if (s_axis_mm2s_sts_tvalid) begin
        if (!sts_pending)
          $error("packet_reader A6: status with no command outstanding");
        else if (ord_sts_q == ord_tx_q && !tx_last_fire)
          $error("packet_reader A6: status before the packet finished");
        if (s_axis_mm2s_sts_tdata[3:0] != 4'd0)
          $error("packet_reader A6: status tag != 0");
      end

      // A7
      if (int'(inflight) > int'(MAX_INFLIGHT))
        $error("packet_reader A7: inflight %0d > MAX_INFLIGHT", inflight);
      if (int'(ord_wr_q - ord_sts_q) > int'(MAX_INFLIGHT))
        $error("packet_reader A7: commands outstanding > MAX_INFLIGHT");

      // A8
      if (aw_fire) begin
        if (axim_pr_to_desc.aw_addr != desc_addr(exp_aw_idx_q))
          $error("packet_reader A8: write-back out of ring order (%h)", axim_pr_to_desc.aw_addr);
        exp_aw_idx_q <= exp_aw_idx_q + 1'b1;   // rolls over at NUM_DESC (power of two)
      end
    end
  end
`endif

endmodule
