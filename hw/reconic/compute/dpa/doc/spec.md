# DPA packet path: cache subsystem, packet writer, packet reader

Spec and architecture for porting the cache arbitration and packet-writing scheme of
`open-nic-risc-v/.../dpa_subsystem/dpa/dpa.sv` into the ReCoNIC DPA (`dpa_wrapper` / `dpa_lane`),
plus a new packet reader (TX path) and a boot mailbox.

Status: rev 4, approved by the user; implemented (uarch docs: uarch_pw_pr.md, uarch_lane.md).

## 1. Overview

```
                    dpa_wrapper (axis_aclk unless noted)
 s_axis_rx ──► [input router: per-packet RR + st_metadata gen] ──► lane[i].s_axis_rx + metadata
                                                                     │
 s_axil (axil_aclk) ──► [AXI-L demux, 4 KB / lane] (existing) ──────►│
                                                                     ▼
 ┌──────────────────────────────── dpa_lane i ───────────────────────────────────────┐
 │ host AXI-L ─cdc─┐                                                                  │
 │ CE desc port ───┤ desc_mux (4:1) ──► desc_mem 4 KB                                 │
 │ PW  desc port ──┤                                                                  │
 │ PR  desc port ──┘                                                                  │
 │                                                                                    │
 │ packet writer (dm_control) ── S2MM ──► kvs_dma "mem"   ───────────────────┐        │
 │                            └─ S2MM ──► kvs_dma "cache" ─┐                 │        │
 │ packet reader ─────────────── MM2S ──► (same kvs_dma)  │                 │        │
 │                                                         ▼                 │        │
 │ CE dram port ─ dw 64→512 ─────────────────────► cache_mux (2:1) ─► cache ─┤        │
 │                                                                           ▼        │
 │                                                               hbm_mux (2:1) ─► remap ─► m_axim_dram
 │ packet reader ── m_axis_tx ──────────────────────────────────────────────────────► │
 └────────────────────────────────────────────────────────────────────────────────────┘
                                                                     │
 m_axis_tx ◄── [output router: per-packet RR over lanes] ◄───────────┘
```

All new logic runs on `axis_aclk` (the CE, the cache and desc_mem already do). The only CDC stays
the existing host AXI-L → desc_mem `axi_cdc`.

## 2. Requirements

### Functional

| ID | Requirement | Acceptance |
|---|---|---|
| F1 | `dpa_wrapper` gets an RX AXIS slave port (512b data, 64b keep, last, `tuser_size[15:0]` valid on the first beat, OpenNIC convention) and a TX AXIS master port (same + `tuser_size`). | Ports present. In `reconic.sv` RX is tied idle (`tvalid=0`) and TX is tied `tready=1`, outputs unused. |
| F2 | Input router: each packet goes whole to one lane. The lane is picked per packet, round-robin, at the first beat, and kept until `tlast`. The first beat is accepted only when the lane's data `tready` and its `metadata_ready` (exported from dm_control's metadata FIFO, deepened to 256) are both high; the metadata pulse is in the same cycle. The router stalls (no skip) if the chosen lane isn't ready: a lane with a full ring blocks the router (head-of-line, accepted for now; the registration mechanism replaces RR). Router `tready` is low until all lane resets are released. | TB: N packets over L lanes reach lanes 0,1,..,L-1,0,.. with beats intact; metadata never lost under back-pressure. |
| F3 | Input router builds one `metadata_pkg::st_metadata` per packet and gives it to the chosen lane with the first beat: `header_size = min(tuser_size, 42)` (eth+ipv4+udp); `payload_size = tuser_size - header_size`; `target_cache = dpa_pkg::DEFAULT_TARGET_CACHE` (2'b01); `opcode = WRITE`; `index` = 8-bit per-lane packet counter; `ip`/`mac` = source IPv4/MAC taken from the first beat; `target_core` = 0; `target_address` = 0 (unused: the address comes from the RX ring). | TB checks the fields per packet. |
| F4 | A placeholder for the future registration mechanism: lane selection is a separate function/always block (one `sel_lane` signal) so a table lookup can replace RR later. | Code review. |
| F5 | Output router: per-packet round-robin AXIS arbiter over the lanes' TX streams. It never interleaves beats of two packets, and `tuser_size` is passed through from the winning lane's first beat. | TB: concurrent TX on all lanes leaves as whole packets, fair order. |
| F6 | Descriptor memory, 4 KB per lane, shared by 4 masters: host (AXI-L), CE(s), packet writer (PW), packet reader (PR). Map (byte offsets in the lane's window = CE address 0x1000_0000 + offset):<br>`0x000-0x07F` boot mailbox (F12)<br>`0x080-0x3FF` host→core software job descriptors (896 B, format owned by software)<br>`0x400-0xBFF` RX ring: 256 × `desc_t` (CE→PW, 2 KB)<br>`0xC00-0xFFF` TX ring: 128 × `desc_t` (CE→PR, 1 KB) | Host, CE, PW and PR all read back what the others wrote (TB). |
| F7 | `desc_t` stays `{addr[31:0], len[15:0], tag[15:0]}` (8 B, tag at the lowest byte address) with tags INVALID/FREE/VALID/BUSY; `desc_pkg::NUM_RX_DESC` = 256, `desc_pkg::NUM_TX_DESC` = 128 (the RX and TX rings differ in size: entries do not pair by index; the loopback firmware posts the next VALID RX entry to the next TX slot and re-arms the RX entry when that TX entry completes). dm_control gets `RING_BASE` (0x400, added in `desc_byte_addr`: the RX ring is 2 KB but not 2 KB aligned, so an adder replaces the former OR) and `NUM_DESC` (256) parameters; packet_reader `RING_BASE` 0xC00, `NUM_DESC` 128. Ring protocol: a FREE entry at head (len = buffer capacity) → BUSY → packet written → VALID with `len` = packet bytes written (**change**: today `dm_control.sv:666` writes back buf_len). Firmware re-arms an entry by writing len = capacity and tag FREE. Buffers are always cache-line aligned (CONFIRMED, user): a FREE entry is good iff addr % CACHE_LINE_BYTES == 0, capacity % CACHE_LINE_BYTES == 0 and addr[31] = 1 (CE DRAM window). dm_control writes a bad FREE entry INVALID, advances head and retries the packet on the next entry (CONFIRMED, user). A ring with no FREE entry at head is re-polled after a back-off (fixed 64 cycles) instead of back-to-back AR reads. Packets with header ≤ 42 B and no payload are dropped (existing behaviour, `dm_control.sv:285`). | Lane TB: host fills FREE entries, sends packets, reads VALID entries with the packet length and the buffer content in memory; unaligned / bit31=0 entries are dropped. |
| F7b | Mode 01 coherence (**change**): after the HBM write of a mode-01 packet lands, dm_control also invalidates `[addr + cache_bytes, addr + size - 1]` (the payload lines not written through the cache), so no stale line survives a buffer reuse. Mode 00 keeps its whole-range invalidation; mode 11 needs none. **Pre-write invalidation (rev ways/collide fix):** before its memory write, every memory-mode packet (00, 01, 10) invalidates the whole packet range `[addr, addr + size - 1]`, in mode 01 the header line(s) included, so a dirty line left by an earlier use of the buffer is dropped before the memory write and before the header is written through the cache (otherwise its late eviction could put old bytes over the new HBM data). The post-write invalidation of mode 01 still starts at the first line after the header (the new header lines stay). A mode-01 packet whose line-extended header covers it gets the pre-write invalidation only. | Lane TB: two consecutive packets into the same buffer, with a packet-reader read in between, read back the second packet's payload. |
| F8 | Packet reader (new, `packet_writer/packet_reader.sv`): walks the TX ring from `0xC00`; up to `MAX_INFLIGHT` = 32 descriptors / MM2S commands in flight (CONFIRMED, user), descriptors prefetched ahead of an in-order completion pointer; on a VALID entry it (no BUSY write: the reader owns a VALID entry until it writes it FREE/INVALID; firmware never modifies a VALID TX entry) issues one MM2S command (addr, len) to the cache-side `kvs_dma`, and streams the packet out on the lane TX port with `tuser_size = len`, tkeep trimmed on the last beat. After the MM2S status comes back OKAY it writes the entry back FREE (addr/len unchanged). A non-VALID entry is re-polled (same head) after a fixed back-off (64 cycles). An entry with len = 0, addr not cache-line aligned or addr[31] = 0 is written back INVALID without issuing MM2S and without emitting a packet. On an MM2S error status the entry is written back INVALID; the packet already started is still terminated with `tlast`. Every MM2S status word is drained. The PR presents W immediately after AW on the desc port (never waits for B first: desc_mux MAX_W_TRANS = 1). Firmware rule: the CE must have its buffer write acknowledged (fence) before it marks a TX entry VALID. | Lane TB loopback: an RX packet written to buffer X, host posts TX entry (X, len) VALID → the same bytes leave on TX, the entry becomes FREE. |
| F9 | Cache arbitration per lane: the CE (64→512 upsized) and the cache-side `kvs_dma` (PW S2MM writes + PR MM2S reads) share the lane cache through a 2:1 `axi_mux`. | Lane TB: PW header write then CE read of the same line returns the packet bytes. |
| F10 | HBM arbitration per lane: the cache's memory port and the mem-side `kvs_dma` (PW memory-only writes) share the lane's single `m_axim_dram` through a 2:1 `axi_mux`, before the existing CE-window remap (`i_dram_remap`, bit 31 dropped, LANE_ID in 34:31). | Lane TB: memory-only packet lands at HBM `LANE_ID<<31 | (addr & 0x7FFF_FFFF)`. |
| F11 | Cache invalidation: dm_control's `invalid_*` handshake drives the cache's invalidation port directly (same clock: no `cache_inval_cdc`; protocol checked compatible, `cache_filter.sv`, the `tag_ram_state` invalidation walk around "externally triggered invalidation" / "Reset walk / invalidation walk"). Note: while invalidating, the cache blocks new AR/AW, so a PR read stalled by TX back-pressure delays RX completion (stall, not deadlock). `ENABLE_CACHE` default becomes 1. With `ENABLE_CACHE = 0` the cache is bypassed (the cache-mux output goes straight to the HBM mux) and `invalid_done = invalid_valid`. | Both `ENABLE_CACHE` values elaborate; lane TB runs with `ENABLE_CACHE=1` (mandatory) and `0` (smoke). |
| F12 | Boot mailbox: `0x000 + 8*hart`: word0 = entry address (CE view, e.g. 0x8001_0000), word1 = go flag (`0xB007_0001` = go). The bootrom (`sw/dpa/bootrom/{vex,snitch}/main.c`, mailbox always on, no gate; `sw/dpa/bootrom/mini` keeps the legacy jump; CONFIRMED (user): bootroms in sw/dpa/bootrom, submodule untouched) polls word1 for its hart id (within its lane), clears it to 0 to acknowledge, then jumps to word0. 16 harts max per lane. | Bootrom builds for vex; sim: host writes the mailbox, the CE fetches from the entry address in HBM (lane TB with the real CE, or the existing system sim). |
| F13 | ACK packets (dm_control `metadata_out`, `dma_packet_writer.axis_out`) are not sent out (no deparser in this repo). They are consumed internally (`tready=1`) and counted in a debug counter. | Code review. |

### Performance

| ID | Requirement |
|---|---|
| P1 | 250 MHz `axis_aclk` (U55C, the current default), no new timing-critical path longer than existing ones: register slices (`axi_cut` / `SPILL_*`) on the mux inputs. |
| P2 | No throughput target for this step (functional bring-up). Lane RX throughput is limited by dm_control (one descriptor RMW per packet); stated, not optimized. |

### Interface / implementation constraints

| ID | Constraint |
|---|---|
| I1 | DataMover = in-repo `hw/reconic/compute/dma/kvs_dma.sv` (RTL, PG022 command/status format), replacing the `dpa_iconn` block-design IP of the old repo. Two instances per lane, both inside `dma_packet_writer`: "mem" (S2MM only, MM2S tied idle) and "cache" (S2MM for PW, MM2S exported to the packet reader). |
| I2 | `kvs_dma_pkg` needs `kvs_pkg::MEM_ADDR_WIDTH`, which doesn't exist here: add a minimal `dma/kvs_pkg.sv` with `MEM_ADDR_WIDTH = 32` (lane-internal CE-view address). dm_control's `build_dm_cmd` places the tag at `[32+MEM_ADDR_WIDTH +: 4]` (= the 32-bit PG022 layout it already uses). |
| I3 | `kvs_dma` drives ID 0 on a 4-bit ID: it is resized to the bus width at the mux (always 0, so truncation is safe; asserted). |
| I4 | ID budget on `m_axim_dram` (5 bits): CE id 3 (`ce_IdWidthToUncore`, CORE_NUMBER=1) → cache mux +1 = 4 → cache (`ID_WIDTH` = 4; it echoes s_axi IDs but drives constant IDs on m_axi_mem) → HBM mux +1 = 5. New constants: `dpa_pkg::CacheIdWidth` (= ce_IdWidthToUncore + 1) and `dpa_pkg::DramIdWidth` (= CacheIdWidth + 1 = 5). `cache_ss_pkg::IdWidth` stays the CE→cache-mux width; the stale `CACHE_ARB_*` constants are removed. `open_nic_shell.sv:810/2288/2306` switch to `DramIdWidth` (user-approved shell edit). An elaboration assertion requires `DramIdWidth <= 5`; multi-core lanes need an `axi_id_remap` (TODO, out of scope). |
| I8 | `kvs_dma` flat ports are converted to `AXI_BUS` by a small glue module (`packet_writer/kvs_dma_axi.sv`) that ties off lock/qos/region/atop/user and resizes the 4-bit ID. The unused MM2S of the "mem" instance is tied idle (cmd valid 0, data/status tready 1). |
| I9 | Resets: the cache-side `kvs_dma`, cache_mux, cache, hbm_mux and the packet reader use `cache_pu_rstn`; the router holds `tready` low until every lane's `cache_pu_rstn` is released. |
| I10 | One cache-line constant, default **64 B** (CONFIRMED, user: `cache_ss_pkg::CACHE_BLOCK_SIZE` 128 → 64; a later sweep will tune it, so nothing may hard-code the line size; firmware gets it from `dpa_desc_map.h` DPA_CACHE_LINE): `cache_ss_pkg::CACHE_BLOCK_SIZE` is passed to both `dma_packet_writer.CACHE_LINE_BYTES` and the cache (the reference's `_SIM` sizes are not used). |
| I11 | `gen_ce_filelist.py reconic_sources()` gains `packet_writer/`, `dma/*.sv` (tb/doc excluded) and the new `dpa/*.sv`; `kvs_pkg` is listed before `kvs_dma_pkg`. |
| I5 | `metadata_pkg.sv` (st_metadata, opcode_e) is ported into `hw/reconic/compute/packet_writer/`. `deparser_meta_t` is not ported. |
| I6 | New files must be picked up by `gen_ce_filelist.py` (resolver from roots `dpa_wrapper.sv`/`dpa_lane.sv`); packages are listed explicitly if the resolver doesn't find them. |
| I7 | Existing behaviour kept: host AXI-L map (4 KB per lane, DECERR past the last lane), `LANE_ID` HBM block selection, CE core selection by define. |

### Constraints / out of scope

| ID | Item |
|---|---|
| C1 | No change in `reconic.sv` beyond adding the tied-off ports (no classifier steering). |
| C2 | No registration mechanism yet (F4 placeholder only). |
| C3 | No deparser / ACK packet rebuild. |
| C4 | No multi-core-per-lane ID remap (I4). |
| C6 | Driver: `sw/onic-driver` clears the desc_mem of every lane at load (D23), before any DPA access. |
| C5 | Firmware that builds the rings belongs to the payload program, not the bootrom. DPA software lives in `sw/dpa/` (CONFIRMED (user): bootroms in sw/dpa/bootrom): `sw/dpa/platform/dpa_desc_map.h` (F6/F7 map, single C source of truth, also included by the bootroms via `-I../../platform`), `sw/dpa/bootrom/<core>` and a minimal loopback payload in `sw/dpa/payloads/descriptors_test` (crt0 + linker script at 0x8001_0000: fill RX ring FREE, RX VALID → TX VALID → re-arm) used by T4/T5. |

## 3. Architecture

### dpa_wrapper

- Existing AXI-L demux unchanged.
- `dpa_rx_router` (new, `dpa/dpa_rx_router.sv`): 1→N_LANES packet demux (F2-F4). The metadata is
  presented to lane `sel` as a one-cycle `metadata_valid` pulse when the first beat is accepted
  (dm_control's metadata FIFO is 128 deep and its pkt FIFO 128 beats, so data and metadata stay in
  order per lane). With N_LANES = 1 it reduces to a pass-through plus the metadata generator.
- `dpa_tx_arbiter` (new, `dpa/dpa_tx_arbiter.sv`): N_LANES→1 packet RR arbiter (F5), lock until `tlast`.

### dpa_lane

| Block | Source | Notes |
|---|---|---|
| desc_mux | existing `axi_mux_intf`, NO_SLV_PORTS = DRAM_CH_NUMBER + 3 | `desc_bram_id_width` = ce_IdWidthToUncore + clog2(DRAM_CH_NUMBER+3) (dpa_pkg) |
| desc_mem | existing `rtl_bram` | unchanged, 4 KB |
| dma_packet_writer | `packet_writer/dma_packet_writer.sv` | `dpa_iconn` → `kvs_dma` ×2; AXI-L CSR port removed (unused); MM2S of the cache `kvs_dma` exported; ACK stream sunk (F13) |
| dm_control | `packet_writer/dm_control.sv` | + `RING_BASE` parameter; tag/address layout from `kvs_pkg::MEM_ADDR_WIDTH` |
| packet_reader | new `packet_writer/packet_reader.sv` | F8; AXI master to desc_mux (64b), MM2S cmd/sts/data to the cache `kvs_dma` |
| cache_mux | `axi_mux_intf` 2:1 | slv0 = CE (upsized), slv1 = cache `kvs_dma` |
| cache | `cache_axi_wrapper` | ID = 4 (mux master); invalidation wired directly |
| hbm_mux | `axi_mux_intf` 2:1 | slv0 = cache mem port, slv1 = mem `kvs_dma` |
| i_dram_remap | existing | moved after hbm_mux |

Address spaces: the PW and the PR use CE-view addresses (descriptors are written by the CE with
`DRAM_BASE` = 0x8000_0000), so cache tags are shared with the CE and the remap at the lane output
handles every master the same way.

### Boot

CONFIRMED (user): bootroms in sw/dpa/bootrom. `sw/dpa/bootrom/{vex,snitch}/main.c` always run the mailbox poll (F12; ReCoNIC-only, no `DPA_MAILBOX` gate); `sw/dpa/bootrom/mini` keeps the legacy fixed jump (write-back D$, no uncached path). `sw/dpa/platform/platform.h` includes `dpa_desc_map.h`; built with `make -C sw/dpa/bootrom/<core> BUILD_DIR=<dir>` -> `<dir>/bootrom.sv`; `gen_rom.py` is used as a tool from the `hw/riscv-cores` submodule, which is not modified.

## 4. Verification plan

| Test | Scope | Checks |
|---|---|---|
| T1 `tb_dpa_rx_router` | router alone | F2, F3, F4 (L = 1, 2, 4) |
| T2 `tb_dpa_tx_arbiter` | arbiter alone | F5 |
| T3 `tb_packet_reader` | PR + behavioural desc mem + kvs_dma + AXI slave memory | F8 incl. not-VALID polling, back-to-back entries, ring wrap, len not multiple of 64 |
| T4 `tb_dpa_lane` | full lane (real CE held idle in the bootrom poll), behavioural HBM slave, host AXI-L BFM | F6, F7, F9, F10, F11 (target_cache 00/01/11), loopback RX→ring→TX (F8), ENABLE_CACHE 0/1 |
| T5 bootrom | lane TB or system sim with the CE running | F12 |
| T6 regression | existing `sim/` Questa flow | the top still elaborates and the existing testcases pass (DPA tied off) |
| Lint | `vlog -lint` on all new/changed files | clean |
| Synth | OOC `synth_design` of `dpa_wrapper` (ask first) | P1 |

## 5. Decision log

| # | Decision | Options | Choice | By |
|---|---|---|---|---|
| D1 | Top hookup | tie off / UDP steer / all non-RoCE | ports added, tied off in reconic.sv | user |
| D2 | Metadata source | gen in router / pc_metadata / P4 parser | generated in the input router from tuser_size + first beat | user |
| D3 | Output side | RR, no ACKs / raw ACKs / packet reader | build the packet reader now | user |
| D4 | RX ring | 256 @0x800 / 128 / per-core | 128 @0x800, TX ring 128 @0xC00 (split second half); **rev: job area 1 KB (0x080-0x3FF), RX ring 256 @0x400, TX ring 128 @0xC00** | user ("reduce the mailbox + job to 1KB so we can have 2KB RX ring and 1KB TX ring") |
| D5 | DataMover | create_ip / BD / RTL | in-repo `kvs_dma` | user |
| D6 | Reader path | via cache / direct HBM | via cache (coherent with the write-back cache) | user |
| D7 | Bootrom mailbox | in scope / later | in scope | user |
| D8 | One `kvs_dma` on the cache side serves both PW S2MM and PR MM2S | separate DMA for PR (3:1 cache mux, +1 ID bit → 6 > 5) | shared: keeps the 2:1 mux and the 5-bit ID budget | lead, ASSUMED |
| D9 | ACK packets dropped and counted | forward raw | dropped (no deparser) | lead, ASSUMED |
| D10 | `kvs_pkg` stub with MEM_ADDR_WIDTH = 32 | parameterize kvs_dma_pkg | stub (no change to kvs_dma sources) | lead, ASSUMED |
| D11 | DEFAULT_TARGET_CACHE in dpa_pkg (01), no CSR | per-lane CSR | parameter now, CSR with the registration mechanism | lead, ASSUMED |
| D12 | Mailbox go value 0xB007_0001, bootrom clears to ack | plain flag | magic avoids jumping on a reset-garbage BRAM | lead, ASSUMED |
| D13 | header_size fixed 42 B (eth+ipv4+udp, no VLAN/options); packets ≤ 42 B dropped | parse IHL | fixed for now | lead, ASSUMED |
| D14 | VALID len | packet size / buffer size | packet size; firmware restores capacity on re-arm | user (after review F1) |
| D15 | Mode-01 stale payload | invalidate payload / default 00 / default 11 | invalidate the payload range | user (after review F2) |
| D16 | DRAM ID width | edit shell / remap in lane | `dpa_pkg::DramIdWidth` = 5, shell lines edited | user (after review F3) |
| D17 | ENABLE_CACHE default | 1 / 0 | 1 (dpa_pkg); 0 kept as smoke-tested bypass | user (after review F7) |
| D18 | Buffer alignment + addr[31] checked in dm_control and PR | 64 B / cache line | cache line always, default line 64 B (sweep later); bit 31 avoids cache/HBM aliasing | user |
| D20 | Bootrom gating / firmware location | gate / unconditional; header in submodule / parent | no gate: mailbox always on in `sw/dpa/bootrom/{vex,snitch}`, mini legacy; bootroms, payload and header in `sw/dpa/` (CONFIRMED (user): bootroms in sw/dpa/bootrom; supersedes the `DPA_MAILBOX` gate and `sw/firmware/dpa`) | user |
| D21 | Reader in flight; BUSY write on TX | 1 / up to 32; keep BUSY / drop | 32 in flight; BUSY dropped on TX | user |
| D22 | Bad FREE RX entry at head | block / INVALID+advance | write INVALID, advance, retry packet on next entry | user |
| D23 | Warm-reset stale desc entries | HW clear / host / firmware | host kernel driver (sw/onic-driver) clears every lane's 4 KB desc_mem at driver load | user |
| D24 | `dpa_wrapper` module parameter N_LANES (default dpa_pkg::N_LANES) for the 2-lane TB | package ifdef | parameter | lead |
| D19 | Metadata back-pressure exported; metadata FIFO 256 | keep 128, unconnected ready | exported (a lost metadata word desynchronizes every later packet) | lead, from review |
