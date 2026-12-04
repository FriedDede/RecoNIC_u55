# uarch: DPA lane interconnect, RX router, TX arbiter, boot mailbox

Spec: `dpa/doc/spec.md` rev 4 (items cited as F*, I*, C*, D*). Companion (other agent, may not exist yet):
`dpa/doc/uarch_pw_pr.md` (packet_reader, dm_control / dma_packet_writer / kvs_dma glue).
Scope of this document: (A) `dpa/dpa_rx_router.sv`, (B) `dpa/dpa_tx_arbiter.sv`, (C) `dpa_lane.sv`, `dpa_wrapper.sv`,
`dpa_pkg.sv`, `cache_ss_pkg.sv`, `reconic.sv` tie-off, shell ID lines, `gen_ce_filelist.py`, (D) bootrom mailbox.
Status: design only. Every decision is tagged SPEC / CONFIRMED / ASSUMED (RULES section 3). No RTL/C was changed.

Facts read from the code (cited where they matter):
- `dpa_pkg`: N_LANES=1, ENABLE_CACHE=0 (dpa_pkg.sv:8), ce_IdWidthToUncore = 3, DRAM_CH_NUMBER = 1, IdWidth = 1 (host bus), ce_DataWidth = 64.
- `cache_ss_pkg`: AddrWidth 32, DataWidth 512, IdWidth 3, UserWidth 1, CACHE_BLOCK_SIZE 128 today, becomes 64 (5.5).
- `cache_axi_wrapper`: `m_axi_mem` has the same ID width as `s_axi` (ID_WIDTH param, cache_axi_wrapper.sv:80-83); it has an internal axi_cut on the memory master.
- `axi_mux_intf` (hw/riscv-cores/hw/infra/axi_pulp/src/axi_mux.sv:500): `MST_AXI_ID_WIDTH` must be EXACTLY `SLV_AXI_ID_WIDTH + clog2(NO_SLV_PORTS)`
  (axi_mux.sv:486-490 assert `$bits(mst id) == SlvAxiIDWidth + clog2(N)`); the port-select index is the MSB group `id[SLV_W +: clog2(N)]` (axi_mux.sv:329, 389, 448).
  Spill registers are on the MASTER port only. `MAX_W_TRANS` = depth of the W-route FIFO = number of AWs accepted before their W bursts complete.
- `rtl_bram` (cache_bram.sv:~60): `mem` has a declaration initializer `'{default:'0}`, so desc_mem powers up zero (also in simulation).
- Vex / snitch `mhartid` = core index `j` inside the cluster (compute_engine_vex.sv:193 `32'(j)`, compute_engine_snitch.sv:185 `j`); riscv-mini mhartid is constant 0
  (hw/riscv-cores/hw/README.md:134).

---------------------------------------------------------------------------------------------------------------------------------

## 0. Interface contract with the packet_writer / packet_reader agent (CONFIRMED against `uarch_pw_pr.md` sections 2.2, 3.5, 4.1, 6)

All signals in `axis_aclk` (= `cache_aclk`). Resets (CONFIRMED, lead, M1): `dma_packet_writer.arst_n` = `axis_rstn` (dm_control, axis side, debug counters), `dma_packet_writer.cache_arst_n` = `cache_pu_rstn[0]` (both kvs_dma),
`packet_reader.rstn` = `cache_pu_rstn[0]` (see 4.7). The lane declares every AXI_BUS below with the exact widths shown; PW/PR drive IDs zero-extended/truncated to the bus's own `AXI_ID_WIDTH`
(the 4-bit kvs_dma ID is constant 0, I3; the dropped bit is asserted 0 inside the glue, never in the lane).

### 0.1 `dma_packet_writer` (lane-facing ports; `s_axil_*`, `axis_out_*`, `metadata_out*` removed)

| Port | Dir | Width | Notes |
|---|---|---|---|
| `aclk`, `arst_n` | in | 1 | axis_aclk, axis_rstn |
| `cache_arst_n` | in | 1 | cache_pu_rstn[0] |
| `axis_in_tvalid/tdata/tkeep/tlast/tready` | in/in/in/in/out | 1/512/64/1/1 | packet beats (lane port `s_axis_rx_*` is wired here); `tready` must not combinationally depend on `tvalid` or `metadata_in_valid`; first-beat acceptance is decided by the router (F2) |
| `metadata_in` | in | `metadata_pkg::st_metadata` (170 b) | valid ONLY in the cycle `metadata_in_valid` = 1 |
| `metadata_in_valid` | in | 1 | one-cycle pulse, same cycle as the first accepted data beat (F2) |
| `metadata_in_ready` | out | 1 | `= !full && !wr_rst_busy` of the 256-deep metadata FIFO (uarch_pw_pr 3.5, M5). Safe for the router: it is checked only at a first beat, XPM `full` is a registered flag that already includes the previous write, and the router `tready` is held low until `lane_rst_done` (after `wr_rst_busy` has fallen, since `cache_pu_rstn` is released after `axis_rstn`) |
| `axim_dm_to_mem` | AXI_BUS.Master | addr 32 / data 512 / **id 4** / user 1 | "mem" kvs_dma S2MM writes (to hbm_mux slv1) |
| `axim_dm_to_cache` | AXI_BUS.Master | addr 32 / data 512 / **id 3** / user 1 | "cache" kvs_dma: S2MM writes (PW) AND MM2S reads (PR), one bus (D8) (to cache_mux slv1) |
| `axim_pw_to_desc` | AXI_BUS.Master | addr 32 / data 64 / **id 3** / user 1 | dm_control descriptor RMW (desc_mux port DESC_PORT_PW) |
| `invalid_valid` | out | 1 | level, held until `invalid_done` |
| `invalid_address_start`, `invalid_address_end` | out | 32 / 32 | CE-view byte addresses |
| `invalid_done` | in | 1 | one-cycle pulse from the cache (F11); `= invalid_valid` when ENABLE_CACHE = 0 |
| `s_axis_mm2s_cmd_tvalid/tdata/tready` | in/in/out | 1/80/1 | PR -> cache kvs_dma MM2S command |
| `m_axis_mm2s_sts_tvalid/tdata/tready` | out/out/in | 1/8/1 | MM2S status (no tkeep/tlast); PR drains every word |
| `m_axis_mm2s_tvalid/tdata/tkeep/tlast/tready` | out/out/out/out/in | 1/512/64/1/1 | MM2S data |
| `dbg_ack_cnt`, `dbg_oom_cnt` | out | 32 / 32 | ACKs sunk inside the PW (F13, D9); lane wires them to `mark_debug` wires (ASSUMED, M6), no CSR |
| parameter `RING_BASE` | - | 32 | lane passes `dpa_pkg::DESC_RX_RING_BASE` (0x400, 256 entries: `NUM_DESC` = `DESC_RX_RING_ENTRIES`) |
| parameter `PR_MAX_INFLIGHT` | - | int | lane passes `dpa_pkg::PR_MAX_INFLIGHT` (32) |
| parameter `CACHE_LINE_BYTES` | - | int | lane passes `cache_ss_pkg::CACHE_BLOCK_SIZE` (I10) |

### 0.2 `packet_reader`

| Port | Dir | Width | Notes |
|---|---|---|---|
| `clk`, `rstn` | in | 1 | axis_aclk, cache_pu_rstn[0] |
| `axim_pr_to_desc` | AXI_BUS.Master | addr 32 / data 64 / **id 3** / user 1 | TX-ring RMW (desc_mux port DESC_PORT_PR); pw agent renames `m_axi_desc` to this (M4). W immediately after AW (F8; desc_mux MAX_W_TRANS = 1) |
| `m_axis_mm2s_cmd_tvalid/tdata/tready` | out/out/in | 1/80/1 | to PW `s_axis_mm2s_cmd_*` |
| `s_axis_mm2s_sts_tvalid/tdata/tready` | in/in/out | 1/8/1 | from PW `m_axis_mm2s_sts_*` |
| `s_axis_mm2s_tvalid/tdata/tkeep/tlast/tready` | in/in/in/in/out | 1/512/64/1/1 | from PW `m_axis_mm2s_*` |
| `m_axis_tx_tvalid/tdata/tkeep/tlast/tready` | out/out/out/out/in | 1/512/64/1/1 | `tvalid` may drop between beats only if the PR underflows (open question 5) |
| `m_axis_tx_tuser_size` | out | 16 | valid with the first beat, = packet bytes (F8) |
| `dbg_pkt_cnt`, `dbg_inv_cnt`, `dbg_err_cnt` | out | 3 x 32 | left connected to `mark_debug` wires (ASSUMED, M6) |
| parameter `RING_BASE` | - | 32 | `dpa_pkg::DESC_TX_RING_BASE` (0xC00, 128 entries: `NUM_DESC` = `DESC_TX_RING_ENTRIES`) |
| parameter `MAX_INFLIGHT` | - | int | `dpa_pkg::PR_MAX_INFLIGHT` (32), must equal the PW's `PR_MAX_INFLIGHT` |

The lane wires the three MM2S groups 1:1 between the two modules (cmd PR -> PW, sts and data PW -> PR), no buffering in the lane.

---------------------------------------------------------------------------------------------------------------------------------

## 1. Shared helper: `dpa_axis_skid` (new file `dpa/dpa_axis_skid.sv`)  [P1]

Full-throughput AXI-Stream register slice (both directions registered). ASSUMED new module instead of reusing
`open-nic-shell/src/utility/axi_stream_register_slice.sv`: the CE file-list resolver (`gen_ce_filelist.py`) only sees riscv-cores + reconic sources, so
a shell-side dependency would be unresolved in the CE/TB flow and double-defined if the caller also compiles the shell.

Parameters: `DATA_W = 512`, `KEEP_W = 64`, `USER_W = 16`. Ports (all `aclk`, sync `aresetn`):
`s_axis_tvalid/tdata/tkeep/tlast/tuser/tready`, `m_axis_tvalid/tdata/tkeep/tlast/tuser/tready`.

Storage: main register `o_*` (DATA_W+KEEP_W+1+USER_W bits, data no reset), skid register `k_*` (same), two valid flops `o_vld_q`, `k_vld_q` (reset 0).
Signals: `s_tready = ~k_vld_q` (flop output, no logic), `m_tvalid = o_vld_q`, `m_axis_t* = o_*`.
Next state (`s_fire = s_tvalid & ~k_vld_q`, `o_free = ~o_vld_q | m_tready`):

| k_vld_q | o_free | action |
|---|---|---|
| 0 | 1 | `o <= s`, `o_vld_q <= s_tvalid` (data regs loaded every cycle, valid carries meaning) |
| 0 | 0 | if `s_tvalid`: `k <= s`, `k_vld_q <= 1` (o holds) |
| 1 | 1 (= m_tready, since o_vld_q = 1 here) | `o <= k`, `o_vld_q <= 1`, `k_vld_q <= 0` (s_tready = 0 this cycle) |
| 1 | 0 | hold |

Latency 1 cycle, throughput 1 beat/cycle with continuous `m_tready` (k never fills). On `m_tready` stall the skid absorbs exactly one extra accepted beat.
Test hooks: no beat lost/duplicated/reordered; `m_tvalid`/data stable while `m_tvalid & ~m_tready`; 1 beat/cycle sustained; random stall stress.

---------------------------------------------------------------------------------------------------------------------------------

## 2. (A) `dpa_rx_router` (new, `dpa/dpa_rx_router.sv`)  [F2, F3, F4, D2, D13, D19, I9]

### 2.1 Overview
1 -> N_LANES packet demux with round-robin per packet, one `st_metadata` per packet with the first beat.
Stream path: input `dpa_axis_skid` (full) -> combinational demux/gating (no further register). Metadata: registered fields come straight from skid flops;
only the one-hot lane gating and the per-lane `index` counter mux are combinational.

Registered vs combinational (decision, ASSUMED): registered input slice + combinational lane gating.
Reason: the lane-side `tready` / `metadata_ready` signals (FIFO flags, 2-3 LUT) then end at a skid flop enable, upstream sees only the registered `~k_vld_q`,
and the header/payload arithmetic is moved BEFORE the skid (2.4), so the first-beat-to-lane path is flop -> 2 LUT -> lane FIFO `wr_en/din`.
Fully registered outputs were rejected: the metadata FIFO `ready` (`!full && !wr_rst_busy`) would be observed one cycle stale; the chosen scheme checks it combinationally at the first beat, which with the registered XPM `full` flag never loses a write (M5). 1 cycle latency, 512 b x 250 MHz = 128 Gb/s >= 100 Gb/s line rate, 1 beat/cycle.

### 2.2 Ports
Parameters: `N_LANES` (1..`dpa_pkg::MAX_LANES`), `AXIS_DATA_WIDTH = 512`, `AXIS_KEEP_WIDTH = 64`, `HEADER_BYTES = 42` (D13),
`TARGET_CACHE = dpa_pkg::DEFAULT_TARGET_CACHE` (2'b01). Imports `metadata_pkg::*`. `localparam SEL_W = (N_LANES > 1) ? $clog2(N_LANES) : 1`.

| Port | Dir | Width | Notes |
|---|---|---|---|
| `aclk`, `aresetn` | in | 1 | axis_aclk, axis_rstn (sync) |
| `s_axis_tvalid` | in | 1 | |
| `s_axis_tdata` | in | 512 | byte 0 = tdata[7:0] (OpenNIC) |
| `s_axis_tkeep` | in | 64 | |
| `s_axis_tlast` | in | 1 | |
| `s_axis_tuser_size` | in | 16 | valid on the first beat of a packet (F1) |
| `s_axis_tready` | out | 1 | `skid_s_tready & rst_ok_q` |
| `lane_rst_done [N_LANES]` | in | 1 each | lane `cache_pu_rstn` released (I9) |
| `m_axis_tvalid [N_LANES]` | out | 1 each | |
| `m_axis_tdata [N_LANES]` | out | 512 each | same value on all lanes (wire fan-out) |
| `m_axis_tkeep [N_LANES]` | out | 64 each | |
| `m_axis_tlast [N_LANES]` | out | 1 each | |
| `m_axis_tready [N_LANES]` | in | 1 each | lane data `tready` |
| `m_metadata [N_LANES]` | out | `st_metadata` each | valid only with `m_metadata_valid[i]` |
| `m_metadata_valid [N_LANES]` | out | 1 each | one-cycle pulse |
| `m_metadata_ready [N_LANES]` | in | 1 each | lane `metadata_in_ready` |

### 2.3 State (all synchronous reset to 0)
- `rst_ok_q` (1): `rst_ok_q <= &lane_rst_done` every cycle (reset 0). Adds one cycle after the last lane reset is released.
- `in_pkt_q` (1): 0 = next accepted beat is a first beat (IDLE), 1 = inside a packet (IN_PKT).
- `sel_q` [SEL_W]: lane of the packet in progress (meaningful when `in_pkt_q`).
- `rr_q` [SEL_W]: lane for the next packet (RR pointer).
- `idx_q[i]` (8 each): per-lane packet counter.

```mermaid
stateDiagram-v2
  [*] --> IDLE
  IDLE --> IDLE: fire & tlast (single-beat packet)
  IDLE --> IN_PKT: fire & !tlast (first beat accepted, sel_q<=cur_sel)
  IN_PKT --> IN_PKT: fire & !tlast
  IN_PKT --> IDLE: fire & tlast
```
`first = ~in_pkt_q`.

### 2.4 Datapath
Before the skid (combinational on the input port, ends in skid flops, computed on every beat, only the first beat's value is used):
```
ge    = (s_axis_tuser_size >= 16'd42)            // one 16-bit carry chain (borrow of size-42)
hdr6  = ge ? 6'd42 : s_axis_tuser_size[5:0]      // header_size = min(size, 42); size < 42 fits 6 bits
pay16 = ge ? (s_axis_tuser_size - 16'd42) : 16'd0
skid TUSER (USER_W = 22) = {pay16, hdr6}
```
Skid: `dpa_axis_skid #(.DATA_W(512), .KEEP_W(64), .USER_W(22))`. Input gating (F2, I9, ASSUMED gated at the INPUT so that `tready` is literally low until the lanes are out of reset):
`skid.s_tvalid = s_axis_tvalid & rst_ok_q`, `s_axis_tready = skid.s_tready & rst_ok_q`.

After the skid (outputs `sk_*`, `sk_tvalid`, `sk_tready`):

Lane selection hook (F4), a separate `always_comb` block labelled `// LANE SELECTION (F4)`:
`sel_comb = rr_q` (inputs available to a future table lookup: `sk_tdata` first beat (stable while `sk_tvalid`), `rr_q`; single output `sel_comb`, width SEL_W).
`cur_sel = first ? sel_comb : sel_q`; `sel_oh[i] = (cur_sel == i)`.

Gating (combinational):
```
lane_vld[i]  = sk_tvalid & sel_oh[i] & (first ? m_metadata_ready[i] : 1'b1)
m_axis_tvalid[i] = lane_vld[i];  m_axis_tdata/tkeep/tlast[i] = sk_tdata/tkeep/tlast
sk_tready        = |( sel_oh & m_axis_tready & (first ? m_metadata_ready : '1) )     // does not depend on sk_tvalid
fire             = sk_tvalid & sk_tready                                              // = |(lane_vld & m_axis_tready)
m_metadata_valid[i] = lane_vld[i] & m_axis_tready[i] & first                          // exactly one pulse per packet, same cycle as the first beat (F2)
```
Accept condition (F2): first beat only when the chosen lane's data `tready` AND `metadata_ready` are both 1; no skip of a not-ready lane (head-of-line, accepted).
`m_metadata_ready` may be low while `lane_vld[i]` would otherwise rise: then `m_axis_tvalid[i]` stays 0 (the lane data path must never take a first beat without its metadata). Valid-stability toward the lane holds because
`m_metadata_ready` only falls due to our own pulses (contract 0.1).

Metadata fields (`m_metadata[i]`, packed order of `st_metadata`: ip, mac, opcode, index, target_address, payload_size, header_size, target_cache, target_core), all except `index` identical for all lanes:

| Field | Width | Value | Item |
|---|---|---|---|
| `ip` | 32 | `{B26,B27,B28,B29}` = `{sk_tdata[215:208], sk_tdata[223:216], sk_tdata[231:224], sk_tdata[239:232]}` (IPv4 source: eth 14 B + IP offset 12, big-endian value like the P4 `ipv4.srcAddr`, packet_parser.p4) | F3 |
| `mac` | 48 | `{B6,...,B11}` = `{sk_tdata[55:48], sk_tdata[63:56], sk_tdata[71:64], sk_tdata[79:72], sk_tdata[87:80], sk_tdata[95:88]}` (Ethernet source MAC, big-endian value) | F3 |
| `opcode` | 8 | `WRITE` (8'h01) | F3 |
| `index` | 8 | `idx_q[cur_sel]` (value BEFORE the increment; first packet of a lane = 0) | F3 |
| `target_address` | 32 | 0 | F3 |
| `payload_size` | 22 | `{6'b0, sk_tuser[21:6]}` (= `pay16`) | F3, D13 |
| `header_size` | 16 | `{10'b0, sk_tuser[5:0]}` (= `hdr6`) | F3, D13 |
| `target_cache` | 2 | `TARGET_CACHE` (2'b01) | F3, D11 |
| `target_core` | 2 | 0 | F3 |

Byte numbering: byte k = `tdata[8k+7:8k]`. No VLAN, no IP options affecting the source (D13); byte order of ip/mac is ASSUMED network order (the reference deparser copies `ip_src` back unchanged into `ipv4.dst`, packet_deparser.p4:238).
Drop rule note (D13, F7): the router never drops. A packet with `tuser_size <= 42` gets `payload_size = 0`, still gets its metadata pulse and its data; dm_control drops it (existing behaviour, dm_control.sv:285) and consumes both, keeping data and metadata in sync. A packet with `tuser_size = 0` gives header 0 / payload 0 (same path).

Updates on `fire`:
- `in_pkt_q <= ~sk_tlast`; if `first`: `sel_q <= cur_sel`, `idx_q[cur_sel] <= idx_q[cur_sel] + 1` (8-bit wrap), `rr_q <= (cur_sel == N_LANES-1) ? 0 : cur_sel + 1` (explicit wrap, N_LANES need not be a power of two).
- For N_LANES = 1: `sel` constant 0, `rr_q` constant 0 (generate-time), the block reduces to skid + gating + metadata generation.

Reset gating I9: until `rst_ok_q` = 1, `s_axis_tready = 0` and nothing enters the skid. Reset values: `rst_ok_q`, `in_pkt_q`, `sel_q`, `rr_q`, `idx_q`, skid valids = 0; datapath registers not reset.

### 2.5 Timing / hazards
- Latency input beat -> lane `m_axis_*` (lane ready): 1 cycle. Throughput 1 beat/cycle for any packet length, single-beat packets back-to-back 1 packet/cycle (the pulse is combinational, the lane FIFO takes one metadata/cycle).
- Critical paths: `m_axis_tready[i]`/`m_metadata_ready[i]` -> `sk_tready` -> skid o/k enables (2 LUT); `sk_tvalid` -> `m_metadata_valid` -> lane FIFO `wr_en` (1-2 LUT); `s_axis_tuser_size` -> carry chain -> mux -> skid flop (1 carry + 1 LUT).
- Hazard H1 (metadata/data order): metadata pulse and first beat are the same cycle and the same lane, per-lane order = packet order, so a lane's metadata FIFO order = its data FIFO order (F2). The router never pushes metadata for a packet whose first beat was not accepted in that cycle.
- Hazard H2 (HOL): lane i full blocks all later packets (F2, accepted). With N_LANES = 1 this is plain back-pressure.
- Hazard H3 (valid stability toward the lane): `lane_vld` is a function of skid outputs, `cur_sel` (stable: `rr_q` changes only on `fire`) and `m_metadata_ready` (contract). No other source of change.

### 2.6 Test hooks (T1)
H-A1 after reset release `s_axis_tready` stays 0 until every `lane_rst_done` = 1 plus 1 cycle (I9). H-A2 packets reach lanes 0,1,..,L-1,0,.. (L = 1,2,3,4) beats intact, one `m_metadata_valid` pulse per packet in the first-beat cycle. H-A3 metadata fields per table above for sizes 0, 1, 41, 42, 43, 64, 65, 1500, 65535; per-lane `index` increments and wraps at 256. H-A4 `m_metadata_ready[sel] = 0` or `m_axis_tready[sel] = 0` at a first beat stalls the router, other lanes unused (no skip). H-A5 stable lane `tvalid`/data while `tready` low. H-A6 1 beat/cycle sustained. H-A7 source IP/MAC extraction with distinct byte values.

---------------------------------------------------------------------------------------------------------------------------------

## 3. (B) `dpa_tx_arbiter` (new, `dpa/dpa_tx_arbiter.sv`)  [F5]

### 3.1 Ports
Parameters: `N_LANES`, `AXIS_DATA_WIDTH = 512`, `AXIS_KEEP_WIDTH = 64`; `SEL_W` as in 2.2.

| Port | Dir | Width |
|---|---|---|
| `aclk`, `aresetn` | in | 1 (axis_aclk, axis_rstn) |
| `s_axis_tvalid [N_LANES]`, `s_axis_tlast [N_LANES]` | in | 1 each |
| `s_axis_tdata [N_LANES]` | in | 512 each |
| `s_axis_tkeep [N_LANES]` | in | 64 each |
| `s_axis_tuser_size [N_LANES]` | in | 16 each (valid on the first beat of each lane's packet) |
| `s_axis_tready [N_LANES]` | out | 1 each |
| `m_axis_tvalid/tlast/tready` | out/out/in | 1 |
| `m_axis_tdata`, `m_axis_tkeep`, `m_axis_tuser_size` | out | 512, 64, 16 |

### 3.2 Structure
Arbiter core (combinational + 3 state elements) -> output `dpa_axis_skid #(512, 64, 16)` -> `m_axis_*` (output register slice, P1). Latency 1 cycle, 1 beat/cycle.

State (sync reset 0): `locked_q` (1), `sel_q` [SEL_W], `rr_q` [SEL_W] (lane with highest priority for the next grant).

Grant: when `locked_q = 0`, `req[i] = s_axis_tvalid[i]`; `grant` = first requesting lane in the order `rr_q, rr_q+1, ... (mod N_LANES)` (rotating priority; for N_LANES <= 16 implemented by rotating `req` by `rr_q`, fixed-priority pick, rotating back; N_LANES = 1 trivial).
```
cur_sel   = locked_q ? sel_q : grant
core_vld  = locked_q ? s_axis_tvalid[sel_q] : |req
core_*    = s_axis_*[cur_sel]                       // tdata, tkeep, tlast, tuser_size of the selected lane, passed through on EVERY beat (F5)
s_axis_tready[i] = (cur_sel == i) & (locked_q | core_vld) & skid.s_tready     // only the selected lane sees ready
fire      = core_vld & skid.s_tready
```
Lock/arbitration update (the grant is frozen the first cycle a packet is PRESENTED, not accepted, so a higher-priority lane that raises `tvalid` later cannot change the data under a stalled `tvalid`, AXI stability rule):
```
if (core_vld) begin
  if (!locked_q) rr_q <= (cur_sel == N_LANES-1) ? 0 : cur_sel + 1;      // grant event, per-packet RR
  if (fire && core_tlast) locked_q <= 0;                                // packet done
  else begin locked_q <= 1; sel_q <= cur_sel; end                       // freeze until tlast accepted
end
```
Single-beat packet accepted in its first cycle: `locked_q` stays 0, `rr_q` advances. No bubble between packets: after the `tlast` fire the next cycle arbitrates combinationally.

```mermaid
stateDiagram-v2
  [*] --> FREE
  FREE --> FREE: no request, or presented & accepted tlast (single beat)
  FREE --> LOCKED: core_vld & !(fire & tlast), sel_q<=grant
  LOCKED --> LOCKED: !(fire & tlast)
  LOCKED --> FREE: fire & tlast
```

### 3.3 Timing, hazards, tests (T2)
Fairness: with all lanes requesting, every lane gets one packet per N_LANES packets (no starvation). Throughput: 1 beat/cycle, latency 1.
Hazard: a lane that drops `tvalid` mid-packet (PR underflow) keeps the lock and idles the output (no interleave); other lanes wait. This can create gaps inside a TX packet: see open question 5 (the reconic TX port is tied ready and unused for now).
Test hooks: H-B1 concurrent packets on all lanes leave as whole packets, order RR; H-B2 `m_axis_tuser_size` = the winning lane's value (every beat); H-B3 no interleave under random lane `tvalid` gaps and random `m_axis_tready`; H-B4 lane B raising `tvalid` while lane A is stalled-presented does not change the output; H-B5 single-beat back-to-back packets from one lane at 1/cycle; H-B6 N_LANES = 1, 3, 4.

---------------------------------------------------------------------------------------------------------------------------------

## 4. (C) `dpa_lane` changes

### 4.1 New / changed ports and parameters
Parameters unchanged (`AXIL_ADDR_WIDTH`, `AXIL_DATA_WIDTH`, `AXIS_DATA_WIDTH`, `AXIS_KEEP_WIDTH`, `ENABLE_CACHE` default `1'b1` already in the file (SPEC D17), `LANE_ID`).
Existing ports unchanged: `s_axil_ctrl`, `m_axim_dram` (now ID width `dpa_pkg::DramIdWidth` = 5), clocks, resets. Added flat ports (SKILL: no interface/modport for streams):

| Port | Dir | Width | Notes |
|---|---|---|---|
| `s_axis_rx_tvalid`, `s_axis_rx_tdata[511:0]`, `s_axis_rx_tkeep[63:0]`, `s_axis_rx_tlast`, `s_axis_rx_tready` | in/in/in/in/out | | from the router lane port |
| `metadata_in` (`metadata_pkg::st_metadata`), `metadata_in_valid`, `metadata_in_ready` | in/in/out | 170/1/1 | to PW |
| `m_axis_tx_tvalid`, `m_axis_tx_tdata[511:0]`, `m_axis_tx_tkeep[63:0]`, `m_axis_tx_tlast`, `m_axis_tx_tuser_size[15:0]`, `m_axis_tx_tready` | out.../in | | from PR to the arbiter |
| `lane_rst_done` | out | 1 | `= cache_pu_rstn[0]` (the registered `rstn_q`), consumed by the router (I9) |

All new ports in `axis_aclk`. Lane imports `metadata_pkg::*`. `AXIS_DATA_WIDTH` must be 512 (assert; PW/PR/kvs_dma are 512).

### 4.2 Block list and every bus (A = addr, D = data, I = id, U = user widths)

| Block | Source / params | Clock / reset |
|---|---|---|
| `i_ctrl_lite_to_axi`, `i_ctrl_dw_upsize`, `axi_cdc_ctrl_desc` | existing, unchanged | axil_aclk -> axis_aclk (the only CDC) |
| `compute_engine_*` | existing | ref_clk axis_aclk; `dram_axim_reset_n = cache_pu_rstn`, `desc_axim_reset_n = axis_rstn` |
| `desc_mux` | `axi_mux_intf`, 4 ports, see 4.3 | axis_aclk / axis_rstn |
| `desc_mem` | `rtl_bram`, `ID_WIDTH = desc_bram_id_width` (5) | axis_aclk / axis_rstn |
| `dma_packet_writer` (`pw_inst`) | 0.1 | axis_aclk / `arst_n` = axis_rstn, `cache_arst_n` = cache_pu_rstn[0] |
| `packet_reader` (`pr_inst`) | 0.2 | axis_aclk / `rstn` = cache_pu_rstn[0] |
| `i_ce_dw_upsize` (+ `i_ce_dw_cut`) | existing `axi_dw_converter_intf` (AXI_MAX_READS 4) + `axi_cut_intf` | cache_aclk / `cache_pu_rstn` |
| `i_pw_cache_cut` | NEW `axi_cut_intf` (32/512/3/1) on `axim_dm_to_cache` | same |
| `i_pw_mem_cut` | NEW `axi_cut_intf` (32/512/4/1) on `axim_dm_to_mem` | same |
| `i_cache_mux` | NEW `axi_mux_intf` 2:1 | same |
| `cache_axi_wrapper` | existing, `ID_WIDTH = dpa_pkg::CacheIdWidth` | same |
| `i_hbm_mux` | NEW `axi_mux_intf` 2:1 | same |
| `i_dram_remap` | existing `axi_modify_address_intf`, moved after `i_hbm_mux` | combinational, no clock |

Buses (existing ones are kept with their names; NEW/CHANGED marked):

| AXI_BUS | A | D | I | U | From -> to |
|---|---|---|---|---|---|
| `axi_ctrl_narrow` | 32 | 32 | 1 | 1 | lite->axi -> dw (existing) |
| `axi_ctrl_to_desc`, `axi_ctrl_cdc2mem` | 32 | 64 | 1 | 1 | existing |
| `axi_cdc2mux_desc[4]` (CHANGED, was 2) | 32 | 64 | 3 | 1 | desc_mux slave ports: [0] CE, [1] host (`DESC_MUX_HOST_PORT = DRAM_CH_NUMBER`, host ID zero-extended 1->3 by `AXI_ASSIGN`, existing), [2] PW (`axim_pw_to_desc` assigned directly), [3] PR (`axim_pr_to_desc`) |
| `axi_cdc2desc_mem` | 32 | 64 | 5 (CHANGED, `desc_bram_id_width`) | 1 | desc_mux master -> desc_mem |
| `axim_ce2dw` | 32 | 64 | 3 | 1 | existing |
| `axim_dw2cut`, `axim_ce_to_cache[0]` | 32 | 512 | 3 | 1 | existing; = cache_mux slv[0] |
| `axim_pw_cache_raw` (NEW) | 32 | 512 | 3 | 1 | PW `axim_dm_to_cache` -> `i_pw_cache_cut` |
| `axim_pw_cache` (NEW) | 32 | 512 | 3 | 1 | cut out = cache_mux slv[1] |
| `axim_cmux_to_cache` (NEW) | 32 | 512 | **4** (`CacheIdWidth`) | 1 | cache_mux master -> cache `s_axi` (or hbm_mux slv[0] when ENABLE_CACHE = 0) |
| `axim_cache_to_hmux` (NEW) | 32 | 512 | 4 | 1 | cache `m_axi_mem` -> hbm_mux slv[0] |
| `axim_pw_mem_raw` (NEW) | 32 | 512 | 4 | 1 | PW `axim_dm_to_mem` -> `i_pw_mem_cut` |
| `axim_pw_mem` (NEW) | 32 | 512 | 4 | 1 | cut out = hbm_mux slv[1] |
| `axim_dpa_to_dram[DRAM_CH_NUMBER]` (CHANGED: now the hbm_mux master) | 32 | 512 | **5** (`DramIdWidth`, was `cache_ss_pkg::IdWidth`) | 1 | hbm_mux master -> `i_dram_remap` slv |
| `m_axim_dram` (port, driven by remap) | 64 | 512 | 5 | 1 | to the shell |
| `axim_pr_to_desc` (NEW) | 32 | 64 | 3 | 1 | PR -> desc_mux slv[3] |
| `axim_pw_to_desc` (NEW) | 32 | 64 | 3 | 1 | PW -> desc_mux slv[2] |

`axim_dpa_to_dram`, `axim_ce_to_cache`, `dw_cache`/`rx_cache` generate blocks keep their `[DRAM_CH_NUMBER-1:0]` array form (DRAM_CH_NUMBER = 1 is asserted); new cache-side blocks inside the same `rx_cache` loop; the PW/PR instances are outside the loop (one per lane).

### 4.3 desc_mux (CHANGED)  [F6, I8, D4]
`axi_mux_intf`: `SLV_AXI_ID_WIDTH = ce_IdWidthToUncore` (3), `MST_AXI_ID_WIDTH = desc_bram_id_width` (= 3 + clog2(4) = 5), `AXI_ADDR_WIDTH = ce_AddrWidth`, `AXI_DATA_WIDTH = ce_DataWidth`, `AXI_USER_WIDTH = ce_UserWidth`,
`NO_SLV_PORTS = dpa_pkg::DESC_MUX_SLV_PORTS` (= DRAM_CH_NUMBER + 3 = 4), `MAX_W_TRANS = 1` (unchanged, F8 relies on it), `FALL_THROUGH = 0`, `SPILL_AW/W/B/AR/R = 1` (unchanged).
Port order (slv index = ID bits [4:3] after the mux): 0 = CE (`DRAM_CH_NUMBER-1:0`), 1 = host (`DESC_PORT_HOST = DRAM_CH_NUMBER`), 2 = PW (`DESC_PORT_PW`), 3 = PR (`DESC_PORT_PR`). Host and CE keep their existing indices: minimal diff.
`desc_mem` `ID_WIDTH = desc_bram_id_width`.
Hazard: all four masters RMW the same 4 KB; each master touches its own region (F6 map) except firmware/host producer-consumer pairs which use the tag word last (F7). The mux has no atomicity: the producer must write addr/len before the tag; consumers read the tag first.

### 4.4 ID math and assertions (I4, D16)
```
CE id (ce_IdWidthToUncore) ........ 3  -> cache_mux slv ports (3)
cache_mux (+clog2(2)) ............. 4 = CacheIdWidth  -> cache ID_WIDTH (s_axi and m_axi_mem 4; m_axi_mem IDs are constant, set by the page mover)
hbm_mux  (+clog2(2)) .............. 5 = DramIdWidth   -> m_axim_dram, shell hbm_dpa_*id (5 bit)
PW mem path: kvs ID 0 (4 b) ........ hbm_mux slv[1]: out id = {1'b1, 4'b0} = 5'b10000, cache path ids are {1'b0, id[3:0]}: disjoint.
```
Initial-block assertions (lane, `$fatal`): (1) `DRAM_CH_NUMBER == 1` (existing); (2) `cache_ss_pkg::IdWidth == dpa_pkg::ce_IdWidthToUncore` (existing); (3) `dpa_pkg::CacheIdWidth == cache_ss_pkg::IdWidth + $clog2(2)`;
(4) `dpa_pkg::DramIdWidth == dpa_pkg::CacheIdWidth + $clog2(2)`; (5) `dpa_pkg::DramIdWidth <= 5` (REPLACES `cache_ss_pkg::IdWidth <= 5`, message: multi-core lanes need an `axi_id_remap`, C4); (6) `cache_ss_pkg::AddrWidth == kvs_pkg::MEM_ADDR_WIDTH` (= 32, I2);
(7) `AXIS_DATA_WIDTH == 512`; (8) `LANE_ID < MAX_HBM_LANES` (existing). `axi_mux`'s own `$bits(id)` asserts cover the widths of the muxes.

### 4.5 cache_mux, hbm_mux parameters  [F9, F10, I3, P1]

| | cache_mux (`i_cache_mux`) | hbm_mux (`i_hbm_mux`) |
|---|---|---|
| `SLV_AXI_ID_WIDTH` / `MST_AXI_ID_WIDTH` | 3 / 4 | 4 / 5 |
| `AXI_ADDR/DATA/USER_WIDTH` | `cache_ss_pkg::AddrWidth/DataWidth/UserWidth` (32/512/1) | same |
| `NO_SLV_PORTS` | 2: slv[0] = CE (`axim_ce_to_cache`), slv[1] = PW cache bus | 2: slv[0] = cache mem port (or cache_mux out if ENABLE_CACHE = 0), slv[1] = mem kvs_dma |
| `MAX_W_TRANS` | 1 | 1 |
| `FALL_THROUGH` | 0 | 0 |
| `SPILL_AW/W/B/AR/R` | 1/1/1/1/1 | 1/1/1/1/1 |
| clock / reset | cache_aclk / `cache_pu_rstn[0]` | same |

ASSUMED `MAX_W_TRANS = 1`: same as the reference (`dpa.sv` i_ce_dm_mux) and the existing desc_mux; costs one AW-to-W round trip per burst (P2: no throughput target). A single parameter if later needed (a larger value only deepens the W-route FIFO).
ASSUMED extra `axi_cut_intf` on the two PW inputs (P1: register slices on mux inputs): slv[0] on cache_mux already has `i_ce_dw_cut`, slv[0] on hbm_mux has the cache's internal cut. Cost about 2 x 3k FF per lane.

### 4.6 Cache and ENABLE_CACHE  [F11, D17]
`cache_axi_wrapper`: `ADDR_WIDTH = cache_ss_pkg::AddrWidth`, `DATA_WIDTH = cache_ss_pkg::DataWidth`, `ID_WIDTH = dpa_pkg::CacheIdWidth`, `CACHE_BLOCK_SIZE = cache_ss_pkg::CACHE_BLOCK_SIZE`, `CACHE_SIZE = cache_ss_pkg::CACHE_SIZE` (I10); `s_axi = axim_cmux_to_cache[i]`, `m_axi_mem = axim_cache_to_hmux[i]`;
`invalid_valid/start/end` driven by PW directly (same clock, no `cache_inval_cdc`), `invalid_done` -> PW.
- `ENABLE_CACHE = 1` (default; also `dpa_pkg::ENABLE_CACHE` becomes 1): as above.
- `ENABLE_CACHE = 0` (generate else-branch): `AXI_ASSIGN(axim_cache_to_hmux[i], axim_cmux_to_cache[i])` (both 32/512/4/1, identical params), `invalid_done = invalid_valid` (combinational: `assign pw_invalid_done = pw_invalid_valid`; PW sees a one-cycle done when valid drops one cycle later, matching the cache's pulse).
  PW header writes in mode 01/11 then go straight to HBM through cache_mux + hbm_mux; the PR MM2S reads read HBM directly (coherent trivially).
Cache stall note (F11): while it invalidates, the cache blocks new AR/AW; a PR read stalled by TX back-pressure holds the R channel and delays RX completion (stall, not deadlock, as long as TX drains).

### 4.7 Reset domains  [I9]
- `axis_rstn` (`internal_axis_rstn`): CE `ref_areset_n`, `desc_mux`, `desc_mem`, `axi_cdc` destination (existing), and `dma_packet_writer.arst_n` (dm_control, debug counters) (M1).
- `cache_pu_rstn[0]` (existing 2-flop synchronizer from `cache_arstn`, released 3 cycles after axis_rstn): CE `dram_axim_reset_n`, dw upsizer, all cuts, `i_cache_mux`, cache, `i_hbm_mux`, `dma_packet_writer.cache_arst_n` (both kvs_dma), `packet_reader.rstn`; `lane_rst_done = cache_pu_rstn[0]`.
  In the 3-cycle gap kvs_dma holds its `tready`s low so dm_control stalls harmlessly (uarch_pw_pr 4.3). PW/PR masters facing `desc_mux` (axis_rstn, released earlier) are idle at release.
- Router/arbiter (wrapper): `axis_rstn`; the router additionally gates `s_axis_tready` with `&lane_rst_done` (2.4).
- Packets cannot reach the PW while `cache_pu_rstn` is low (router gating), so the cache is never hit with writes/invalidates in reset.

### 4.8 Debug outputs  [F13]
ACKs are sunk inside `dma_packet_writer` (M2); the lane has no ACK sink or counter. `dbg_ack_cnt`, `dbg_oom_cnt` (PW) and `dbg_pkt_cnt`, `dbg_inv_cnt`, `dbg_err_cnt` (PR) go to lane-level wires with `(* mark_debug = "true" *)` (ASSUMED, M6; no CSR). ACK counting is tested in uarch_pw_pr T4P.16.

### 4.9 Wiring summary
RX: `metadata_in*` direct to `pw_inst`. TX: `pr_inst.m_axis_tx_*` direct to the lane `m_axis_tx_*` (no register in the lane; the arbiter has the output slice). MM2S: `pr_inst.m_axis_mm2s_cmd_*` -> `pw_inst.s_axis_mm2s_cmd_*`; `pw_inst.m_axis_mm2s_sts_*`, `m_axis_mm2s_*` -> `pr_inst.s_axis_mm2s_sts_*`, `s_axis_mm2s_*` (1:1 wires). RX: lane `s_axis_rx_*` -> `pw_inst.axis_in_*`. `pw_inst.invalid_*` <-> cache (4.6).
Stale text to fix in the file: comment block at dpa_lane.sv:171-181 (4 masters), `DESC_MUX_SLV_PORTS` localparam at :178 -> `dpa_pkg::DESC_MUX_SLV_PORTS`, assertion comments at :396-408.

---------------------------------------------------------------------------------------------------------------------------------

## 5. (C) `dpa_wrapper`, `reconic.sv`, shell, packages, filelist

### 5.1 `dpa_wrapper`  [F1, F2, F5, C1]
New ports (flat, axis_aclk): `s_axis_rx_tvalid`, `s_axis_rx_tdata[AXIS_DATA_WIDTH-1:0]`, `s_axis_rx_tkeep[AXIS_KEEP_WIDTH-1:0]`, `s_axis_rx_tlast`, `s_axis_rx_tuser_size[15:0]`, `s_axis_rx_tready` (out);
`m_axis_tx_tvalid`, `m_axis_tx_tdata`, `m_axis_tx_tkeep`, `m_axis_tx_tlast`, `m_axis_tx_tuser_size[15:0]`, `m_axis_tx_tready` (in). Declared next to `m_axi_dram`; `s_axil_*` untouched.
Inside `gen_lane`: per-lane unpacked arrays `rx_tvalid[N_LANES]`... `lane_rst_done[N_LANES]`, `st_metadata md[N_LANES]`, `md_valid`, `md_ready`, `tx_tvalid..tx_tuser_size[N_LANES]`;
`dpa_rx_router #(.N_LANES(N_LANES))` and `dpa_tx_arbiter #(.N_LANES(N_LANES))` instantiated once in the wrapper (outside the generate), lane ports connected by index. Assert `AXIS_DATA_WIDTH == 512 && AXIS_KEEP_WIDTH == 64`.
`.ENABLE_CACHE(dpa_pkg::ENABLE_CACHE)` stays (now 1).

### 5.2 `reconic.sv` tie-off (L290-330, `i_dpa`)  [F1, C1]
Add to the instance: `.s_axis_rx_tvalid(1'b0), .s_axis_rx_tdata('0), .s_axis_rx_tkeep('0), .s_axis_rx_tlast(1'b0), .s_axis_rx_tuser_size('0), .s_axis_rx_tready(),`
`.m_axis_tx_tvalid(), .m_axis_tx_tdata(), .m_axis_tx_tkeep(), .m_axis_tx_tlast(), .m_axis_tx_tuser_size(), .m_axis_tx_tready(1'b1)`. Nothing else in reconic.sv (no classifier steering, C1).
Synthesis note: the TX data path of the PR is trimmed by Vivado (unused output); the PR/PW AXI masters stay because they have side effects (desc_mem writes, HBM writes).

### 5.3 Shell lines  [I4, D16, user-approved]
`hw/open-nic-shell/src/open_nic_shell.sv`:
- L810 `.AXI_ID_WIDTH   (cache_ss_pkg::IdWidth),` -> `.AXI_ID_WIDTH   (dpa_pkg::DramIdWidth),`
- L2288 `assign axim_dpa_to_dram[i].b_id    = hbm_dpa_bid[i][cache_ss_pkg::IdWidth-1:0];` -> `[dpa_pkg::DramIdWidth-1:0]`
- L2306 `assign axim_dpa_to_dram[i].r_id    = hbm_dpa_rid[i][cache_ss_pkg::IdWidth-1:0];` -> `[dpa_pkg::DramIdWidth-1:0]`
L2269 `hbm_dpa_awid = 5'(...aw_id)` and the `ar_id` twin stay (zero-extension to 5 is a no-op now). The `reconic.sv` `m_axi_dram` port is an `AXI_BUS` interface array: no change there. T6 greps `cache_ss_pkg::IdWidth` in `sim/` HBM models for stale widths.

### 5.4 `dpa_pkg.sv` changes
```
localparam ENABLE_CACHE = 1;                                  // was 0 (D17); dpa_lane default already 1
localparam logic [1:0] DEFAULT_TARGET_CACHE = 2'b01;          // D11 (header to cache, full packet to memory)
// after ce_IdWidthToUncore:
localparam int unsigned CACHE_MUX_SLV_PORTS = 2;              // CE + PW/PR kvs_dma
localparam int unsigned HBM_MUX_SLV_PORTS   = 2;              // cache + mem kvs_dma
localparam int unsigned CacheIdWidth        = ce_IdWidthToUncore + $clog2(CACHE_MUX_SLV_PORTS);   // 4 (I4)
localparam int unsigned DramIdWidth         = CacheIdWidth + $clog2(HBM_MUX_SLV_PORTS);           // 5 (I4)
localparam int unsigned DESC_MUX_SLV_PORTS  = DRAM_CH_NUMBER + 3;                                 // CEs + host + PW + PR
localparam int unsigned PR_MAX_INFLIGHT     = 32;       // packet_reader.MAX_INFLIGHT = dma_packet_writer.PR_MAX_INFLIGHT (M4)
localparam int unsigned DESC_PORT_HOST      = DRAM_CH_NUMBER;
localparam int unsigned DESC_PORT_PW        = DRAM_CH_NUMBER + 1;
localparam int unsigned DESC_PORT_PR        = DRAM_CH_NUMBER + 2;
localparam int unsigned desc_bram_id_width  = ce_IdWidthToUncore + $clog2(DESC_MUX_SLV_PORTS);   // 5 (was +clog2(DRAM_CH_NUMBER+1))
localparam int unsigned DESC_MBOX_OFFSET = 'h000, DESC_RX_RING_BASE = 'h400 (256 entries), DESC_TX_RING_BASE = 'hC00 (128 entries);   // F6, mirrored in dpa_desc_map.h
```
`IdWidth`, `UserWidth` etc. untouched. Update the comment above `desc_bram_id_width`.
Side effect: `compute/lookside/compute_logic_wrapper.sv` also uses `desc_bram_id_width` (L328-357) with 2 mux ports; with 5 its desc_mux would fail the exact-width assertion (axi_mux.sv:486). That file is not instantiated or compiled by any build script (grep of hw/, scripts/, sim/, build.tcl: only control_command_processor.sv and lookside kernel .v are added), so it is left unchanged; see open question 6.

### 5.5 `cache_ss_pkg.sv` cleanup  [I4, I10]
Remove `CACHE_ARB_ID_WIDTH`, `CACHE_ARB_MUX_ID_WIDTH` and their comment (stale, 5-bit/4-core, nobody uses them); remove `CACHE_BLOCK_SIZE_SIM`, `CACHE_SIZE_SIM` (I10; grep finds no user outside the package); `CACHE_BLOCK_SIZE` 128 -> 64 (CONFIRMED, user; the user will sweep it later, so everything stays parametric: PW/cache take it from this constant, firmware takes `DPA_CACHE_LINE` which must match, 6.4); `IdWidth = 3` stays, comment becomes "= dpa_pkg::ce_IdWidthToUncore (asserted in dpa_lane)". (ASSUMED safe: no other file references the removed names.)

### 5.6 `gen_ce_filelist.py` (I11, I6)
`reconic_sources()` becomes (the resolver orders by dependency, including `kvs_pkg` before `kvs_dma_pkg`, because `kvs_dma_pkg.sv:9` references `kvs_pkg::`; roots are not listed):
```python
def reconic_sources():
  dpa_pkg = os.path.join(compute_dir, 'dpa/dpa_pkg.sv')
  srcs = [dpa_pkg]
  # flat directories only (no recursion: dma/tb, dpa/doc are skipped); testbenches tb_*.sv skipped
  for sub in ('cache_subsystem', 'packet_writer', 'dma', 'dpa'):
    d = os.path.join(compute_dir, sub)
    for f in sorted(os.listdir(d)):
      p = os.path.join(d, f)
      if not (os.path.isfile(p) and f.endswith(gf.SRC_EXT)) or gf.excluded('/' + f) or f.startswith('tb_'):
        continue
      if sub == 'dpa' and (p == dpa_pkg or f.startswith('compute_engine_')):   # the CE top is added via CE_TOP
        continue
      srcs.append(p)
  return srcs
```
`dpa_wrapper.sv`/`dpa_lane.sv` appear in `srcs` and as roots: already filtered out at the end (`f not in roots`), duplicates are the same path string (no "defined in" error). Header comment lists `packet_writer/`, `dma/`, `dpa/*.sv`. The new modules are reachable from the roots, so they are emitted; `metadata_pkg`, `desc_pkg`, `kvs_pkg` are picked up through `pkg::` references. `dpa_axis_skid.sv` is in `dpa/`. Test: `gen_ce_filelist.py -tool questasim -core vex ...` lists them in dependency order and `vlog -lint` of the list passes.

### 5.7 `metadata_pkg.sv` port  [I5]
Owner: this document. Port `/work/amotta/open-nic-risc-v/open-nic-shell/src/dpa_subsystem/metadata_pkg.sv` to `hw/reconic/compute/packet_writer/metadata_pkg.sv` (does not exist yet; `dm_control` and `dma_packet_writer` already `import metadata_pkg::*`) keeping `opcode_e` (WRITE_DMA 8'h00, WRITE 8'h01, WRITE_ACK 8'h04, OUT_OF_MEM 8'h0C), `st_metadata` and `METADATA_WIDTH`, and DROPPING `deparser_meta_t` (C3). Field widths, MSB first, as the router uses them: ip 32, mac 48, opcode 8, index 8, target_address 32, payload_size 22, header_size 16, target_cache 2, target_core 2 = 170 bits (checked against 2.4: payload 22 = `{6'b0, pay16}`, header 16 = `{10'b0, hdr6}`). Filelist: it is in `packet_writer/`, so 5.6 emits it; it is found through `metadata_pkg::` references and ordered before `dm_control` by the resolver. Used by router, lane, wrapper, PW.

---------------------------------------------------------------------------------------------------------------------------------

## 6. (D) Bootrom mailbox  [F12, F6, D7, D12, C5]

### 6.1 Layout (CE view `DESC_BASE = 0x1000_0000`; host view lane window `0x410000 + lane*0x1000`)
| Offset | Word | Content |
|---|---|---|
| `0x000 + 8*h` | word0 | entry address (CE view, e.g. `0x8001_0000`) |
| `0x004 + 8*h` | word1 | go flag: `0xB007_0001` = go; the bootrom writes 0 to acknowledge |
h = 0..15 (`MBOX_HARTS`), region `0x000-0x07F`. Host protocol: write word0, then word1 = GO (two AXI-L writes, ordered through axil -> upsizer -> CDC -> desc_mux), poll word1 == 0 for the ack. A reset-garbage word1 can only trigger a jump if it equals the magic (D12).

### 6.2 Hart index within a lane
`h = mhartid` of the core inside the lane's CE (one CE, `CLUSTER_NUMBER = 1` per lane): vex and snitch return the core index `j` (0..CORE_NUMBER-1; 0 for CORE_NUMBER = 1); riscv-mini always 0 (CSR 0xf10). No lane offset: each lane has its own desc_mem, the host selects the lane by address. VeeR (`>>4`) code stays. `h >= MBOX_HARTS` parks (`for(;;)`; the old `return`+`_end` spin).
Existing scheme being replaced: hart `h` jumps to the hard-coded `0x80010000 + (h << 24)` (cases 0..23, `DRAM_BASE + DRAM_PAYLOAD_OFFSET`); the host now passes the entry in word0 so the 16 MB spacing is a host convention only.

### 6.3 C changes (CONFIRMED (user): bootroms in sw/dpa/bootrom; submodule untouched)
`sw/dpa/platform/platform.h` (core independent) includes `dpa_desc_map.h` (provides `DESC_BASE`, `DESC_MBOX_OFFSET`, `MBOX_STRIDE`, `MBOX_HARTS`, `MBOX_GO`) and keeps `DRAM_BASE`/`DRAM_PAYLOAD_OFFSET`/`DRAM_SIZE`; bootroms include it via `-I../../platform`, no `DPA_MAILBOX` define.
`sw/dpa/bootrom/{vex,snitch}/main.c` (mailbox always on; `uart.c` dropped, it was unused; mini/main.c = legacy switch):
```c
    if (hartid >= MBOX_HARTS) for (;;) {}
    volatile uint32_t *mbox = (volatile uint32_t *)(DESC_BASE + DESC_MBOX_OFFSET + MBOX_STRIDE * hartid);
    while (mbox[1] != MBOX_GO) {}                  // word1, uncached load (below DRAM)
    __asm__ volatile ("fence rw,rw" ::: "memory");  // word1 observed -> word0 read after it
    uint32_t entry = mbox[0];
    mbox[1] = 0;                                    // ack AFTER reading the entry
    __asm__ volatile ("fence rw,rw" ::: "memory");  // ack leaves the core before the payload runs
    ((void (*)(void))entry)();                      // jalr
```
Memory ordering: loads of the desc window are uncached on vex (everything below DRAM is uncached, hw/README.md) and snitch has no D$; so a poll sees the BRAM value, and `fence` is belt-and-braces; the host's word0-before-word1 order is preserved by the single in-order write path. No `fence.i` (not in `-march=rv32im_zicsr`; the I$ is cold after reset). The payload must be in HBM before word1 = GO and the cache must not hold stale lines of it (true after reset; a re-boot without reset is out of scope).
MINI (CONFIRMED (user): sw/dpa/bootrom/mini): keeps the legacy fixed jump, no mailbox. riscv-mini's D$ is write-back without an uncached path (hw/README.md:136), so a poll would spin on a stale line and the ack store may never reach the bus. Alternative (not chosen): poll through a 4 KB-aliased dummy load to evict the line.
Gating: none (CONFIRMED (user): bootroms in sw/dpa/bootrom, supersedes the earlier `DPA_MAILBOX` gate). vex and snitch bootroms are ReCoNIC-only and always use the mailbox; the riscv-cores standalone sims keep their own `bootrom_u55` (PLIC at `0x1000_0000`), untouched. Per-core Makefiles `sw/dpa/bootrom/{vex,snitch,mini}/Makefile` include `sw/dpa/bootrom/common.mk` and keep the CFLAGS of the submodule Makefile.

### 6.4 `dpa_desc_map.h` (`sw/dpa/platform/dpa_desc_map.h`; CONFIRMED (user): bootroms in sw/dpa/bootrom, shared header in sw/dpa/platform)
Self-contained (only `<stdint.h>`, include guard); the single C source of truth of F6/F7, used by the payloads (`sw/dpa/payloads/*`) and the bootroms (`sw/dpa/bootrom/<core>`) via `-I../../platform` (the submodule has no dependency on the parent repo). Content: `DESC_BASE 0x10000000u`, `DESC_SIZE 0x1000u`, `DESC_MBOX_OFFSET 0x000`, `MBOX_STRIDE 8`, `MBOX_HARTS 16`, `MBOX_GO 0xB0070001u`, `DESC_JOB_OFFSET 0x080`, `DESC_JOB_SIZE 0x380`, `DESC_RX_RING_OFFSET 0x400`, `DESC_RX_RING_ENTRIES 256`, `DESC_TX_RING_OFFSET 0xC00`, `DESC_TX_RING_ENTRIES 128` (rev: ring layout 256 RX / 128 TX, uarch_pw_pr.md §3.8), tags `DESC_TAG_INVALID 0 / FREE 1 / VALID 2 / BUSY 3`,
```c
typedef struct { uint16_t tag; uint16_t len; uint32_t addr; } dpa_desc_t;   // little-endian image of desc_pkg::desc_t {addr[31:0], len[15:0], tag[15:0]}: tag at the lowest byte address
#define DPA_RX_DESC(i) ((volatile dpa_desc_t *)(DESC_BASE + DESC_RX_RING_OFFSET + 8u*(i)))
#define DPA_TX_DESC(i) ((volatile dpa_desc_t *)(DESC_BASE + DESC_TX_RING_OFFSET + 8u*(i)))
```
`DPA_CACHE_LINE 64u` (the 64 B alignment unit, not the RTL line size (`DPA_CACHE_IDX_LINE` carries it for the index helpers); every RX/TX buffer address and RX capacity is a multiple of it, buffers are always line-aligned, CONFIRMED user), `DPA_BUF_ALIGN_OK(a) (((a) & (DPA_CACHE_LINE-1u)) == 0 && ((a) & 0x80000000u))`, plus inline helpers: `dpa_rx_arm(i, buf, cap)` (write addr, len = capacity, `fence w,w`, tag FREE), `dpa_tx_post(i, buf, len)` (write addr, len, `fence rw,rw`, tag VALID) with comments: tag last (F7), buffer addresses 64 B aligned and bit 31 set, the TX buffer writes must be complete before VALID (F8 firmware rule; whether `fence` waits for the AXI B of CE DRAM stores is core dependent, open question 7), `len` of a VALID RX entry = packet bytes (D14), re-arm restores capacity. Rule (CONFIRMED, user): there is no BUSY write on the TX ring, the reader owns a VALID TX entry until it becomes FREE/INVALID, so firmware NEVER modifies a VALID TX entry (also stated in the header comment of `dpa_tx_post`). Values mirrored in `dpa_pkg` (5.4); a header comment points both ways. Ring creation code belongs to payload firmware (C5), not here.

### 6.5 Minimal loopback payload (C5)  [F6, F7, F8]
Location `sw/dpa/payloads/descriptors_test/` (header in `sw/dpa/platform/`, `-I../../platform`). Files:
- `crt0.S`: `_start`: hart check (`csrr mhartid`; `!= 0` parks in `for(;;)`), `li sp, 0x80080000`, zero `.bss`, `call main`, `j .`. Same `-march` and no-FPU assumptions as the bootrom for vex.
- `link.ld`: `ENTRY(_start)`, `. = 0x80010000` (DRAM window, "hart 0" convention `0x8h010000`, DRAM_BASE + DRAM_PAYLOAD_OFFSET), sections `.text .rodata .data .bss`; image < 64 KB.
- `main.c` (header `dpa_desc_map.h`, 6.4).
- `Makefile`: same toolchain and flags as `sw/dpa/bootrom/vex/Makefile`: `CROSSCOMPILE ?= riscv64-unknown-elf-`, `CFLAGS = -Os -ggdb -march=rv32im_zicsr -mabi=ilp32 -Wall -mcmodel=medany`, `LDFLAGS = -nostdlib -nostartfiles`, `-T link.ld`; outputs `dpa_loopback.elf/.bin/.hex` (objcopy -O binary, then a 64-bit-word hex for `$readmemh`). Variable `CORE_FLAGS` so snitch (`rv32g/ilp32d`) can be added later.

Algorithm (buffers in the lane DRAM window, CE view): `BUF_BASE = 0x80100000`, entry i buffer `BUF_BASE + i*2048` (128 x 2 KB = 256 KB, every buffer 128 B aligned, bit 31 set); `CAP = 2048` (multiple of `DPA_CACHE_LINE`; buffers line-aligned for any line size up to 2 KB); `pending` = 128-bit bitmap (4 words).
1. Init: for i in 0..127: `RX[i] = {addr = buf(i), len = CAP, tag = FREE}` (addr, len first, `fence w,w`, tag last); TX entries untouched (INVALID = 0 after reset).
2. Loop forever, for i = 0..127 (round-robin, no blocking):
   - if `!pending[i]` and `RX[i].tag == VALID`: `len = RX[i].len` (packet bytes, D14); `fence rw,rw`; `TX[i].addr = buf(i); TX[i].len = len;` `fence rw,rw`; `TX[i].tag = VALID`; `pending[i] = 1`. RX[i] stays VALID (not re-armed yet, so PW cannot reuse the buffer being read by the PR).
   - (rule: a VALID TX entry is never touched by the firmware, no BUSY write exists)
   - if `RX[i].tag == INVALID` (bad FREE entry, dm_control wrote it INVALID and advanced, CONFIRMED user; decision ASSUMED: firmware re-arms it): `RX[i] = {buf(i), CAP, FREE}` (addr, len, fence, tag), no TX; the loopback does not report it.
   - if `pending[i]` and `TX[i].tag` is FREE or INVALID (PR finished, or rejected/errored, F8): `RX[i].len = CAP; RX[i].addr = buf(i);` `fence w,w`; `RX[i].tag = FREE`; `pending[i] = 0`.
3. Tag-word-written-last rule: every entry hand-over writes addr and len first, then (after the fence) the 16-bit tag; the HW consumers (PW, PR) poll the tag and read the rest only after seeing VALID/FREE. The firmware only writes an entry it currently owns (RX: INVALID/FREE after re-arm/VALID-seen; TX: FREE/INVALID), so it never races the 64-bit read-modify-write of PW/PR on the same word.
4. The CE never touches buffer contents (loopback is HW only: PW writes, PR reads), so the F8 "buffer written before VALID" rule is trivially satisfied here.
Loading the image: sim = testbench backdoor preload of the behavioural HBM model at HBM address `(LANE_ID << 31) | 0x10000` from `dpa_loopback.hex`, then the host writes the mailbox (word0 = `0x80010000`, word1 = `0xB0070001`); hardware = host writes the image into HBM through QDMA, then the mailbox (out of scope, same protocol).

### 6.6 Regenerating the bootrom `.sv`
`make -C sw/dpa/bootrom/vex BUILD_DIR=<dir>` -> `<dir>/bootrom_vex.{elf,bin,img,dump}` and `<dir>/bootrom.sv` (`module bootrom`: common.mk copies `bootrom_vex.img` to `bootrom.img` and runs the submodule's `bootrom_u55/gen_rom.py` on it; `RISCV_CORES` overridable). The ReCoNIC flows do this automatically: rule `$(CE_BUILD_DIR)/bootrom_%/bootrom.sv: FORCE` in `sim/Makefile` and `scripts/Makefile` runs `$(MAKE) -C $(ROOT_DIR)/sw/dpa/bootrom/$* BUILD_DIR=$(@D)`; `FORCE` rebuilds every `make sim|synth`, `-bootrom` of `gen_ce_filelist.py` consumes it. The `hw/riscv-cores` submodule is not changed (no submodule commit, no pointer bump); `examples/*/bootrom_u55` are separate (own `BOOTROM_DIR`), unaffected (the systolic_mm control command at desc 0x00-0x1B overlaps the F6 mailbox region only if both bootroms were mixed: it uses its own bootrom, so no conflict).

---------------------------------------------------------------------------------------------------------------------------------

### 6.7 Warm reset: driver clears the lane desc_mem  [F6, F12, CONFIRMED user]
desc_mem survives a warm reset of the host driver (BRAM contents persist, `rtl_bram` initializes only at configuration), so stale mailbox words (go = `0xB007_0001`) or ring tags could start a stale payload or arm stale entries. The host kernel driver clears every lane's 4 KB window at load.
- Where: `sw/onic-driver/onic_main.c`, `onic_pci_probe()` (L1332). The user BAR (BAR2) is mapped by `xpriv->bar_base = ioremap(...)` at L1436-1441 (`bar_base` declared at `onic.h:93`, accessed with `readl/writel(xpriv->bar_base + offset)`, e.g. L1146, L1157). Insert the clear right after the successful `ioremap` check (after L1441), BEFORE `onic_create_cdev` (L1444, which exposes the device to user space) and before `onic_enable_cmac` (L1451). New helper `onic_dpa_clear_desc(struct onic_priv *xpriv)` in `onic_main.c`.
- How: for lane `i` in `0..DPA_N_LANES-1`, `for (off = 0; off < 0x1000; off += 4) writel(0, xpriv->bar_base + 0x410000 + i*0x1000 + off)` (BAR2 0x410000 + i*0x1000, AXI-L 32-bit writes, 1024 writes per lane), then `readl` of the last word as a flush, optionally a read-back check of the mailbox words. Order: clear first, then nothing else touches the DPA (payload load and mailbox writes come afterwards from user space).
- Lane count: ASSUMED a driver constant `DPA_N_LANES` (macro in `onic_register.h`, comment: must match `dpa_pkg::N_LANES`, max 16) because the driver already hard-codes the register map. Alternative (not chosen): probe lane `i` by `readl` until the response is DECERR (the wrapper answers DECERR past the last lane, `dpa_wrapper.sv` err responder); a DECERR on a PCIe BAR read may surface as an all-ones read or a completer abort, so it is not reliable.
- Constraint: the DPA CE runs the bootrom poll in parallel; clearing while the CE polls is harmless (word1 -> 0 never equals the magic). If the CE was already running a payload from an earlier session, the clear does not stop it (reset of the shell/CE is a separate concern; note for the host flow).
- Test: HW only for the driver itself; in simulation the host BFM (T4L, T5, T5b, T7) performs the same clear (loop of AXI-L writes of 0 over each lane window) at the start of each test after a first dirty run (preload non-zero patterns, then clear) and checks the window reads back 0.

---------------------------------------------------------------------------------------------------------------------------------

## 7. Timing and area summary (P1, P2)
- 250 MHz, all new logic on axis_aclk. New register slices: router input skid, arbiter output skid, two PW cuts, and the spill registers of the two new muxes. New paths: router `tready` gating (2 LUT), arbiter rotate-priority (<= 3 LUT for N <= 16), no wide compare/carry beyond the 16-bit subtract before the router skid.
- Lane datapath latency additions: cache_mux spill (+1 AW/AR, +1 W, +1 B/R), hbm_mux spill (+1 each), PW cuts (+1). No throughput target (P2); dm_control limits RX to one descriptor RMW per packet.
- Storage: no new BRAM. Skids: 2 x (512+64+1+USER) flops x 2 (o/k) per instance; idx counters 8 b x N_LANES.
- No CSR space added (the 4 KB lane window is the desc_mem).

## 8. Spec traceability
F1: 5.1, 5.2. F2: 2.4, 2.5. F3: 2.4 (D13 drop note). F4: 2.4 hook. F5: 3. F6: 4.3, 6.4. F9: 4.2, 4.5. F10: 4.2, 4.5. F11: 4.6. F12: 6. F13: 4.8. I4: 4.4, 5.3, 5.4, 5.5. I5: metadata_pkg import (file ported by the other agent). I6/I11: 5.6. I7: unchanged (host AXI-L demux, LANE_ID remap, CE define). I9: 2.4, 4.7. I10: 4.6, 5.5. C1: 5.2. C2/C3: no registration, no deparser (hook only). C4: assertion 4.4(5). C5: 6.4. D2, D8, D11, D12, D13, D16, D17, D18 (alignment owned by PW/PR), D19: as cited.

## 9. Decisions

SPEC: F1-F13 items as cited; D2, D4, D6, D7, D11-D17, D19 as in the spec; ENABLE_CACHE = 1 default and 0 bypass with `invalid_done = invalid_valid`; remap after hbm_mux; shell edit at L810/2288/2306; 4-port desc_mux; mailbox layout and 0xB007_0001.

ASSUMED:
1. Router: registered input skid + combinational lane gating; arithmetic before the skid (2.1, 2.4).
2. Reset gating of `s_axis_tready` applied at the router input with a registered `&lane_rst_done` (`rst_ok_q`).
3. New `dpa_axis_skid` module instead of the shell's `axi_stream_register_slice` (filelist reasons).
4. Lane select hook is a single `sel_comb` combinational block; RR pointer advances on every accepted first beat from the chosen lane.
5. Metadata: `ip`/`mac` big-endian values, `index` = value before increment, `payload_size`/`header_size` as 2.4, router never drops.
6. Arbiter freezes the grant on first PRESENTATION (stability), RR advances at the grant event.
7. `MAX_W_TRANS = 1`, all `SPILL_* = 1` on cache_mux and hbm_mux; extra `axi_cut_intf` on the two PW AXI inputs.
8. Reset split per M1 (CONFIRMED); `lane_rst_done` exported from the lane.
9. Port order desc_mux: CE, host, PW, PR (CE/host indices unchanged); new `dpa_pkg` constants incl. `DESC_PORT_*`, `DESC_*_RING_BASE`.
10. PW/PR AXI_BUS widths/IDs and port names of section 0 (contract).
11. PW/PR `dbg_*` outputs go to `mark_debug` wires in the lane, no CSR (M6).
12. `cache_ss_pkg`: removal of `CACHE_ARB_*` and `*_SIM`.
13. Bootrom: CONFIRMED (user): bootroms in sw/dpa/bootrom, mailbox always on in vex/snitch (no gate), mini legacy; no `fence.i`; `dpa_desc_map.h` in `sw/dpa/platform/` via `-I../../platform`; `h >= 16` parks; continuous polling.
14. `gen_ce_filelist.py` lists flat `.sv` files of `cache_subsystem/ packet_writer/ dma/ dpa/` except `tb_*` and `compute_engine_*`.

## 10. Open questions (none blocks the RTL of A, B, C; none blocking)

1. RESOLVED, CONFIRMED (user): bootroms in sw/dpa/bootrom, mailbox always on in vex/snitch, no `DPA_MAILBOX` gate, submodule untouched.
2. PW/PR bus widths: confirm the other agent accepts lane-declared `axim_dm_to_cache` ID 3 (kvs ID 0, glue truncates) and `axim_dm_to_mem` ID 4, desc buses 32/64/3/1, port names of section 0, single reset `arst_n` = `cache_pu_rstn[0]`, params `RING_BASE`, `CACHE_LINE_BYTES`. Option: lane inserts the ID conversion. Recommend as stated.
3. `metadata_in_ready` contract (falls only after our own pulses, no combinational dependence on valid). If dm_control cannot guarantee it, the router needs a registered output stage plus a programmable-full threshold in the FIFO (2.1). Recommend keeping the contract.
4. riscv-mini cannot use the mailbox (write-back D$ without uncached path); keep legacy fixed jump (chosen) or implement the aliased eviction poll?
5. TX gaps: PR/arbiter do not guarantee gap-free packets; a CMAC TX sink needs contiguous beats. Today the TX port is tied ready/unused. A packet-mode store-and-forward FIFO at the wrapper output would be needed before connecting it. Recommend deferring to the registration/deparser step.
6. `compute/lookside/compute_logic_wrapper.sv` (dead, not built) hard-depends on `dpa_pkg::desc_bram_id_width` with 2 mux ports; changing it to the 4-port width would break that file's elaboration. Options: leave (chosen), or give the lane a new constant name and keep the old one. Recommend leave and delete the dead file later.
7. Does a `fence` on vex/vex2/snitch wait for the AXI B response of prior CE DRAM stores (needed by the F8 firmware rule "buffer write acknowledged before the TX entry is VALID", since the desc store uses a different AXI port)? Unverified; the loopback test with CE-originated data would show it; `dpa_tx_post()` documents the rule only.
8. T7 needs `N_LANES` overridable: add `parameter N_LANES = dpa_pkg::N_LANES` to `dpa_wrapper` (default keeps today's behaviour; `lane_sel`/asserts use it; `m_axi_dram` array size follows). Alternative: package-level `` `ifdef DPA_N_LANES``. Recommend the module parameter.
9. `examples/systolic_mm/ctl_cmd.h` uses desc 0x00-0x1B (mailbox region) with its own bootrom; harmless today, move it to `0x080+` if that example is later run with the mailbox bootrom.

## 11. Test list for testbench-dev (Questa; `COMPILED_LIB_DIR=/work/amotta/sim_libs/questa2023_4`)

Common: desc_mem is zero at power-up because `rtl_bram` has a declaration initializer; the lane TB must NOT replace/force it with X or random init, and any TB substitute for `rtl_bram` (T3 behavioural desc memory, or a `-initmem`-style random-init flow) must zero-initialize the array, including the mailbox words: an X in mailbox word1 makes `while (mbox[1] != MBOX_GO)` evaluate X (loop exits) and the CE jumps to garbage; also tags must read INVALID (0) before the host arms the rings. Lane TB: behavioural HBM slave on `m_axim_dram` (64-bit address, 5-bit ID, records IDs and addresses), host AXI-L BFM, RX/TX stream BFMs; the CE is the real one parked in the bootrom poll (it issues desc_mux reads continuously).

- T1 `tb_dpa_rx_router` (L = 1, 2, 3, 4): H-A1..H-A7 of 2.6; plus 10k-packet random stress (lengths 1..9000 B, random lane `tready` / `metadata_ready`, `metadata_ready` modelled to fall only after pulses) with a per-lane scoreboard of beats and metadata; 260 packets on L = 1 to see `index` wrap; `lane_rst_done` released at staggered times; a lane never ready: HOL, no bypass.
- T2 `tb_dpa_tx_arbiter` (L = 1, 3, 4): H-B1..H-B6; random `tvalid` gaps inside packets, random output `tready`, packets of 1..40 beats, tuser_size per packet.
- T4L `tb_dpa_lane` (pw parts are T4P) (ENABLE_CACHE = 1 mandatory, 0 smoke; drive `s_axis_rx_*`/`metadata_in*` directly so target_cache 00/01/11 can be forced):
  - T4L.1 reset (M1): `lane_rst_done` rises 3 cycles after axis_rstn, `metadata_in_ready` low until the FIFO leaves reset, router `tready` low until then; host reads mailbox/ring words = 0 (F6, I9).
  - T4L.2 F6/F7: host fills FREE RX entries, sends packets, reads VALID entries (len = packet size, tag order), unaligned / bit31 = 0 entries dropped; four-master traffic (host polling reads during PW/PR RMW, CE bootrom poll) with no corrupted entries and no ID mix-up (check desc responses carry the right master).
  - T4L.3 F9/F10: PW header write then read back of the same line through the cache (hierarchical peek of cache/HBM, or a tiny CE payload loaded via T5); memory-only packet lands at HBM `LANE_ID<<31 | (addr & 0x7FFFFFFF)`; mode 00/01/11 contents; F7b: two packets into one buffer with a PR read in between return the second payload.
  - T4L.4 ID check in the HBM slave: cache-originated IDs have bit4 = 0, mem-side PW IDs = 5'b10000, B/R return to the right requester, no ID bits above 5.
  - T4L.5 F11: invalidation handshake completes; `ENABLE_CACHE = 0`: `invalid_done` follows `invalid_valid`, packets complete, HBM sees the PW writes directly.
  - T4L.6 F8 loopback: RX packet -> buffer X, host posts TX entry (X, len) VALID -> same bytes on `m_axis_tx` with `tuser_size = len`, entry FREE; sizes 1, 63, 64, 65, 1500 (tkeep trimming).
  - T4L.7 stall: `m_axis_tx_tready = 0` while an RX packet needs invalidation: RX completion delayed, completes after `tready` returns (no deadlock, timeout 100 us).
  - T4L.8 ACK counting: covered by uarch_pw_pr T4P.16 (`dbg_ack_cnt`), not repeated here.
  - T4L.10 MUST-TEST cache geometry (CACHE_BLOCK_SIZE = 64, new): CE and PW/PR traffic with line-aligned and line-crossing bursts, fetch/evict (conflict addresses at 32 KB stride), mode-01 payload invalidation `[addr+cache_bytes, addr+size-1]` at 64 B granularity incl. sizes 65, 127, 128, 129; repeat with a second line size (128) through the parameter to prove nothing is hard-coded.
  - T4L.11 BUSY-free TX ring: a VALID TX entry is never rewritten by anyone but the PR; firmware loopback re-arms INVALID RX entries (inject an unaligned FREE entry).
  - T4L.9 elaboration: both `ENABLE_CACHE` values, `CORE_NUMBER = 1`; ID assertions fire for a deliberately wrong `DramIdWidth` (negative elaboration check, optional).
- T5 bootrom (vex default, snitch smoke, mini = legacy boot): (a) host idle for 20 us: CE only issues desc reads, no HBM access at `0x8001_0000`; (b) host writes word0 = `0x8001_0000`, word1 = GO: CE fetches from HBM (preloaded tiny payload that stores a marker into desc `0x080`), word1 reads 0 (ack) before the marker appears; (c) word1 = other value (0, 1, 0xFFFF_FFFF, `0xB007_0000`): no jump, no ack write; (d) go for hart 1 with CORE_NUMBER = 1: ignored; (e) build checks: `make -C sw/dpa/bootrom/{vex,mini,snitch} BUILD_DIR=<dir>` all build; submodule `git status` clean.
- T5b CE-driven loopback (lane TB, vex, `ENABLE_CACHE = 1` and 0): preload `dpa_loopback.hex` (6.5), host writes the mailbox; check within 50 us that all 256 RX entries are FREE with len 2048 and distinct 2 KB buffers; TB drives 300 packets (sizes 43..2000, mode 01 metadata) on `s_axis_rx_*`; each leaves on `m_axis_tx_*` with identical bytes and `tuser_size` = size (random `m_axis_tx_tready`); afterwards every RX entry is FREE again with len 2048 (ring wrap, re-arm), no packet lost or duplicated; also mark `m_axis_tx_tready = 0` for 5 us and check no loss.
- T7 wrapper-level TB (`tb_dpa_wrapper`, 2 lanes): `dpa_wrapper` gets a parameter `N_LANES = dpa_pkg::N_LANES` (default unchanged, ASSUMED, open question 8) overridden to 2 (and 3 if memory permits); host AXI-L BFM per-lane window (`0x0000`, `0x1000`, DECERR at `0x2000`), mailbox + loopback payload on both lanes, RX stream into the router: packets alternate lane 0/1 (F2), each lane loops back, the TX arbiter returns whole packets (F5) with no interleave; per-lane HBM blocks `LANE_ID<<31` receive the right packets; `lane_rst_done` gating (router `tready` low until both lanes are out of reset).
- P1 (needs USER APPROVAL before running): OOC `synth_design` of `dpa_wrapper` (250 MHz target, U55C), check the new register slices/muxes, router/arbiter paths and total FF/LUT.
- T6 regression: existing `sim/` Questa flow (`make sim TC=write ...`, all of `sim/testcases`) with DPA tied off: top elaborates with the 5-bit shell `axim_dpa_to_dram` and the new tie-offs, testcases pass (cl_mm needs `BOOTROM_DIR=examples/systolic_mm/bootrom_u55`); `vlog -lint` on all new/changed files; `gen_ce_filelist.py` run for vex/mini/snitch and compile of the list.
