# kvs_dma architecture

Spec: `spec.md` (item IDs F/P/I/C/A). Produced by arch-designer, accepted by the lead; changes vs the agent's draft are marked **[lead]**.

## 1. Summary

`kvs_dma` replaces the AXI DataMover in each DM lane of `kvs_subsystem_mt` (`kvs_subsystem_mt.sv:986-1060`). Same 80-bit commands (`engine_pkg.sv:234-242`), same streams and status words, same AXI4 master port, but up to MAX_OUTSTANDING_RD / MAX_OUTSTANDING_WR bursts (default 16, A5) in flight instead of ~3 / 4.

1. Two independent engines `kvs_dma_rd`, `kvs_dma_wr`; they share only clock and reset, so F14 holds by construction.
2. One splitter module `kvs_dma_splitter`, instantiated twice; 1 burst/cycle, <= MAX_BURST beats, never across 4 KB (A1, F3).
3. Read: AR gated only on the outstanding limit (A2). Tracking FIFO of burst descriptors (one per outstanding burst). R beats annotated at ingest (tkeep code, end-of-command, tlast, sticky error status) and written to a 64-beat LUTRAM FIFO; the stream output is a plain FIFO read (no bubbles, P4).
4. Write: cut-through AW (AW when the burst is split, W never before its own AW). W descriptor and B tracking pushed on the AW handshake. A stream intake stage normalizes the write stream per command (pad/drop, A12); the W stage generates wlast and wstrb from BTT (F9).
5. Status queues with reservation credits: a status slot is reserved when the splitter accepts a command, so completion (rlast / B / tlast) never waits on status `tready`; `bready = 1`.
6. Single clock `axi_clk` (250 MHz), no CDC.

## 2. Block diagram

```mermaid
graph LR
  subgraph kvs_dma_rd
    RCQ["rd_cmd_q 16 x dma_cmd_t"] --> RSPL["kvs_dma_splitter (rd)"]
    RSPL --> ARI["ar_issue (AR reg)"]
    ARI -->|"push on AR hs"| RTRK["rd_track FIFO, limit MAX_OUT_RD"]
    RIN["r_ingest (R in-reg + annotate)"] -->|"pop on rlast hs"| RTRK
    RIN --> RDF["rd_data_fifo 64 x 529b LUTRAM"]
    RDF --> ROUT["rd_out (head = out reg, tkeep decode)"]
    ROUT -->|"status on end-of-cmd hs"| RSQ["rd_sts_q 32 x 8b + credits"]
    RSPL -. "reserve" .-> RSQ
  end
  subgraph kvs_dma_wr
    WCQ["wr_cmd_q 16"] --> WSPL["kvs_dma_splitter (wr)"]
    WCQ -. "push on cmd hs" .-> WIQ["wr_intake_q 16 x {n_beats, null}"]
    WSPL --> AWI["aw_issue (AW reg)"]
    AWI -->|"push on AW hs"| WDF["w_desc FIFO"]
    AWI -->|"push on AW hs"| BTRK["b_track FIFO, limit MAX_OUT_WR"]
    WIQ --> WIN["wr_intake (skid + pad/drop)"]
    WIN --> WST["w_stage (W skid, wlast, wstrb)"]
    WDF --> WST
    WST -->|"push on cmd-last W hs"| WDN["w_done FIFO"]
    BH["b_handler, bready=1"] --> BTRK
    BH --> WDN
    BH --> WSQ["wr_sts_q 32 x 8b + credits"]
    WSPL -. "reserve" .-> WSQ
  end
```

## 3. Blocks

| Block | Function | Spec |
|---|---|---|
| `kvs_dma` (top) | Exactly the `prefilter_bd_wrapper.v:75-135` port list. Instantiates rd/wr engines. Constants: `arid/awid=0`, size `3'b110`, burst INCR, cache `4'b0011`, prot 0, user 0; status tkeep=1, tlast=1. Elaboration checks. Local reset register per engine. Sim `$error` if reset with transactions outstanding (A16). | I1, I2, I6, I8, A6, F16, F17 |
| `kvs_dma_pkg` | `dma_cmd_t`, `burst_t`, descriptors, status bits. `decode_cmd`: n_beats = BTT[22:6] + \|BTT[5:0] (18 bit), keep_code = BTT[5:0], null = (BTT==0), unaligned -> force [5:0]=0 + interr; TYPE/DSA/DRR ignored; EOF kept. `keep_from_code`. | F2, A11, A13, F20 |
| `kvs_dma_fifo` | Generic sync FWFT FIFO, power-of-two depth, LUTRAM default (MEM_TYPE "distributed"/"block"), write -> head visible in 1 cycle, 1 push + 1 pop per cycle, registered full/empty, optional occupancy limit below physical depth. | P3-P6, P9 |
| `kvs_dma_splitter` (x2) | Per cycle: `len+1 = min(rem, 64 - addr[11:6], MAX_BURST)`, `addr += (len+1)<<6`, `rem -= len+1`; first/last-of-command flags; null command -> one null burst. Takes a status credit when it accepts a command. | F3, A1, A11, P6 |
| `kvs_dma_sts_q` (x2) | 32 x 8b FIFO + AXIS out register + reservation counter (`reserved + occupied <= STS_DEPTH`). | F6, F10, F16 |
| rd_cmd_q | 16 x dma_cmd_t, `tready = !full` registered. | F1, P6 |
| ar_issue | AR output register, loaded when free and rd_track occupancy < MAX_OUTSTANDING_RD (**[lead]** and, if RD_AR_CREDIT=1, enough FIFO beat credits, see §9). Pushes `{last_of_cmd, keep_code, eof, tag, interr, null}` into rd_track on AR hs; null bursts go to rd_track without AR. | F3, F11, A2 |
| rd_track | kvs_dma_fifo, physical depth >= MAX_OUTSTANDING_RD. | F11 |
| r_ingest | R input register; `rready` registered from `data_fifo_count_next < RD_FIFO_DEPTH` (low only when full). Annotates from rd_track head: keep code on the command's last beat, end_of_cmd, tlast = end_of_cmd && eof, sticky error OR (SLVERR/DECERR; EXOKAY = OKAY). Status in the beat sideband on end_of_cmd. Pops rd_track on rlast hs. Null head -> status-only entry (nodata). | F4, F5, F7, F13, P3, A9, A10 |
| rd_data_fifo | 64 x 529b (data 512, keep_code 6, end_of_cmd, tlast, status 8, nodata). | A2, F13 |
| rd_out | FIFO head register = m_axis register; tkeep decoded from keep_code. On end_of_cmd hs (or nodata entry) pushes status into rd_sts_q, so status never leaves ahead of data. nodata entries never appear on m_axis. | F4, F5, F6, P4 |
| wr_cmd_q + wr_intake_q | Both pushed on the command hs; `tready = !full(either)` registered. Intake queue holds `{n_beats, null}`. | F1, F15 |
| aw_issue | As ar_issue; on AW hs pushes `w_desc{len, last_of_cmd, keep_code}` and `b_track{last_of_cmd, tag, interr, null}`. Null burst -> b_track only. | F3, F12, D1 |
| wr_intake | Skid on `s_axis_dm_s2mm`; `tready = room && intake head valid` (F15). Counts beats vs n_beats; early tlast -> pad beats (pad=1, data 0) without taking stream beats; missing tlast -> interr on the last beat, then drop stream beats through tlast. Null commands take no beats. Emits `{data, pad, end_of_cmd, interr}`. | F8, F15, F19, A12 |
| w_stage | Pairs w_desc head with normalized beats; W skid register; wlast on beat len; `wstrb = pad ? 0 : (end_of_cmd ? keep(code) : '1)`. Pushes `w_done{interr}` on the command's last W hs. | F8, F9, P5 |
| b_handler | `bready=1`; pops b_track per B, ORs bresp per command; on last_of_cmd pops w_done and pushes status. Null head -> INTERR\|tag without B. | F10, F12, A10, A11 |

## 4. Interfaces

| Interface | Protocol | Width | Notes |
|---|---|---|---|
| `s_axis_dm_{mm2s,s2mm}_cmd_*` | AXIS | 80 (uses [69:0]) | tready registered, low only when the queue is full; low in reset |
| `m_axis_dm_mm2s_*` | AXIS | 512 + 64 keep + last | registered tvalid; command order |
| `s_axis_dm_s2mm_*` | AXIS | 512 + 64 keep + last | tkeep ignored (A12); skid input; tready=0 with no command |
| `m_axis_dm_{mm2s,s2mm}_status_*` | AXIS | 8 + 1 keep + last | held until tready |
| `M00_AXI_1_ar*/aw*` | AXI4 | addr `MEM_ADDR_WIDTH` (34 on U55C, 36 on U280), len 8, id 4 (=0) | registered |
| `M00_AXI_1_r*` | AXI4 | 512 + resp + last | no rid; rready registered |
| `M00_AXI_1_w*` | AXI4 | 512 + 64 strb + last | skid register; W only after its AW hs |
| `M00_AXI_1_b*` | AXI4 | resp | bready=1; no bid |

## 5. Clocks

Single domain `axi_clk` = `axis_aclk` 250 MHz; `axi_resetn` synchronous active-low. The 250->450 MHz crossing stays in the HBM BD SmartConnect.

## 6. Throughput, latency, deadlock

### Cycle budget

| Path | Cycles | Target |
|---|---|---|
| cmd hs -> ar/awvalid | 3 | P9 <= 4 |
| rlast hs -> tlast out (tready=1, FIFO empty) | 2 (3 with an extra rd_out skid) | P9 <= 4 |
| tlast hs -> read status | 2 | A9 |
| last B -> write status | 2-3 | F10 |
| R accept / stream out / W / cmd accept | 1 per cycle, no bubbles (one per BTT=0 command) | P3-P6 |

### System estimate per DM (L = AR->first R round trip, ASSUMED 100 cycles, not measured)

Read beats/cycle = min(1, N*B/(L+B)), further capped by the engine (>= 2 idle cycles between commands, <= 16 reads in flight) and the HBM port (256b x 450 MHz = 0.9 of 512b x 250 MHz).

| Value size | DataMover (N~3) | kvs_dma (N=16) | Limiter | Gain |
|---|---|---|---|---|
| <= 64 B | 0.030 | 0.158 | outstanding (engine cap = DMA = 16) | 5.3x |
| 256 B | 0.115 | 0.615 | outstanding | 5.3x |
| 1 KB | 0.41 | ~0.89 | engine / HBM port | 2.2x |

### Deadlock

- Read: a chain without cycles (cmd_q -> splitter -> AR slot -> rd_track pops on rlast -> data FIFO drains on engine tready). The data FIFO head always belongs to the command the engine is waiting for (engine records commands in order, `kvs_engine.sv:978-979`, consumes in order `:1149-1181`). Delaying RREADY is AXI-legal; stalled R beats are the oldest, next in stream order.
- Write: AW waits on b_track room; W waits on its w_desc (exists only after AW) + a normalized beat + wready; normalized beats belong to the oldest accepted command, which the engine sends in order. bready=1. w_desc <= b_track occupancy; w_done is pushed on the last W hs, which AXI requires before B.
- Status: slots reserved at command acceptance, so completion never waits on status tready. A consumer that stops taking status stops command intake after STS_DEPTH (legal under F1). The engine ties tready=1 and has <= 16 in flight < 32.
- Reads vs writes: no shared state (F14); only the AXI fabric is shared.

## 7. Resources (estimate, per instance; confirm with OOC synthesis, V3)

| | LUT | LUTRAM | FF | BRAM36 |
|---|---|---|---|---|
| Read engine | ~365 | ~675 | ~1,460 | 0 |
| Write engine | ~460 | ~95 | ~2,580 | 0 |
| **kvs_dma** | **~1.6-2.0k total** | | **~4.0k** | **0** |
| DataMover today (routed, `util_kvs.csv`, `genblk3[*].i_pf`) | 4,224 | 12 (+273 SRL) | 6,000 | 15 + 2 RAMB18 |

The AXI link crosses SLRs as today; all AXI outputs come from registers and R/B land in registers.

## 8. Decisions (alternatives considered)

| ID | Choice | Alternatives | Why | By |
|---|---|---|---|---|
| D-P | rd + wr engines, shared splitter/FIFO/status modules | one module; duplicated splitters; PULP axi_burst_splitter | F14 by construction, one verified splitter; PULP needs common_cells (A17) | ASSUMED (arch) |
| D1 | Cut-through AW, W never before its own AW | store-and-forward per burst (P9 fails, +B cycles to write landing, 8 BRAM); AW on first data beat | Only option meeting P9; lowest write-landing latency, which gates same-key reads | ASSUMED (arch) |
| D2 | Burst-descriptor FIFO, push on AR, pop on rlast | per-command counters; CAM/ID table | Simple, in order (A6) | ASSUMED (arch) |
| D3 | Own LUTRAM FWFT FIFO 64 x 529b (MEM_TYPE "block" option) | XPM BRAM (P9 fails, 8 BRAM36); xpm_fifo_sync FWFT (latency to check) | P9; 0 BRAM | ASSUMED (arch); P9 is guaranteed for "distributed" only |
| D4 | Command queues 16 deep | 2, 32 | Holds the engine's whole in-flight set | ASSUMED (arch) |
| D5 | Single-cycle registered splitter loop | 2-stage lookahead | ~2.5 ns estimated at 4 ns | ASSUMED (arch) |
| D7 | Registered AR, AW, W (skid), R in, B in, stream out, stream in (skid), status out | combinational | timing, SLR crossing, I7 | ASSUMED (arch) |
| D8 | Status reservation credits, STS_DEPTH 32, bready=1 | backpressure completion on status | completion never blocked by status consumer | ASSUMED (arch) |
| D9 **[lead]** | Parameter `RD_AR_CREDIT` (default 0 = hybrid A2). When 1, AR also needs FIFO beat credits for its whole burst (DataMover-like store-and-forward, never stalls R). | measure first, add later | R1 below: cheap A/B knob if R backpressure into HBM shows a side effect | ASSUMED (lead) |

## 9. Risks and open issues

1. R1: with A2, under TX backpressure R beats wait in SmartConnect/RAMA/HBM. AXI-legal and deadlock-free; side effects on the HBM port unknown. Mitigation: D9 knob; measure in V4/V5 with backpressure.
2. HBM round-trip latency unknown: measure AR->first R and AW->B in kvs_mt_tb (affects only the gain estimate).
3. P9 holds only for RD_FIFO_MEM = "distributed".
4. Hierarchy names change (`genblk3[d].i_pf` -> named generate): update `vivado_tools/utilization.sh` filters if they match on it.
5. Timing watch points: stream-pop -> 529-bit head-register CE fanout, LUTRAM write-data fanout. Fallback: extra rd_out skid (+1 cycle, P9 still met).
6. Engine command handshake issue (`kvs_engine.sv:978-979,1062-1063`): out of scope (C1).

## 10. Integration

- `kvs_pkg.sv`: `` `ifdef KVS_USE_RTL_DMA localparam int USE_RTL_DMA = `KVS_USE_RTL_DMA; `else localparam int USE_RTL_DMA = 0; `endif ``.
- `kvs_subsystem_mt.sv:986-1060`: `if (kvs_pkg::USE_RTL_DMA) begin : gen_rtl_dma kvs_dma i_pf (...) end else begin : gen_datamover prefilter_bd_wrapper i_pf (...) end`, identical connections, plus `.M00_AXI_1_arid/awid` in both (A8).
- Files and compile order: `kvs_dma_pkg.sv`, `kvs_dma_fifo.sv`, `kvs_dma_sts_q.sv`, `kvs_dma_splitter.sv`, `kvs_dma_rd.sv`, `kvs_dma_wr.sv`, `kvs_dma.sv`. Block TB in `dma/tb/`.
- Build: `kvs_subsystem/build.tcl:3` sub_dir list += `memory_interface/dma` (non-recursive glob, so tb/ and doc/ are not read).
- Sim: add the seven files to `kvs_mt_tb/questa/compile.do` after `engine_pkg.sv`, before `kvs_subsystem_mt.sv` (hand edit, lost on re-export: note it in `knowledge_cache/sim.md`). Select with `+define+KVS_USE_RTL_DMA=1` / `param_sweep.py --define`.

## 11. Spec coverage

Every F/P/I/C/A item maps to a block above (full table in the arch-designer report); P8/A15 are verified by measurement (V5), not by a block.
