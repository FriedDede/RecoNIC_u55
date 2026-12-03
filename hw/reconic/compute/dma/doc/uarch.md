# kvs_dma microarchitecture

Spec: `spec.md` (IDs F/P/I/C/A). Architecture: `arch.md` (blocks, D1-D9). Every decision is labelled SPEC, CONFIRMED or ASSUMED. ASSUMED items deviate from or refine `arch.md` and are listed in §13.

Conventions used throughout:
- One clock `aclk` (= `axi_clk`, 250 MHz). Reset `aresetn` is synchronous and active-low.
- "hs" means `valid && ready` in the same cycle.
- "c0, c1, ..." are clock cycles. A register loaded at the end of cN is visible in cN+1.
- Registers with a reset are listed per module. Every other register (all datapath registers and all memory arrays) has no reset and sits in a separate `always_ff`.
- Simulation-only code is in `` `ifndef SYNTHESIS ``, the same convention `kvs_engine.sv:1366` uses.

## 0. File list and compile order (SPEC arch §10)

`kvs_dma_pkg.sv`, `kvs_dma_fifo.sv`, `kvs_dma_sts_q.sv`, `kvs_dma_splitter.sv`, `kvs_dma_rd.sv`, `kvs_dma_wr.sv`, `kvs_dma.sv`.

## 1. kvs_dma_pkg

### 1.1 Constants

| Name | Value |
|---|---|
| `DMA_CMD_W` | 80 |
| `DMA_ADDR_W` | `kvs_pkg::MEM_ADDR_WIDTH` (34 on U55C, 36 on U280); `DMA_BADDR_W` = `DMA_ADDR_W` - 6 |
| `DMA_BADDR_W` | 28 (beat address = byte address [33:6]) |
| `DMA_NBEATS_W` | 18 |
| `DMA_DATA_W` | 512 |
| `DMA_KEEP_W` | 64 |
| `DMA_STS_W` | 8 |
| `AXI_SIZE_64B` | `3'b110` |
| `AXI_BURST_INCR` | `2'b01` |
| `AXI_CACHE` | `4'b0011` |
| `AXI_RESP_SLVERR` | `2'b10` |
| `AXI_RESP_DECERR` | `2'b11` |

### 1.2 Types

All are `typedef struct packed`, listed MSB first. `null` is an SV keyword, so the field is called `is_null`.

| Type | Fields (MSB→LSB) | Bits |
|---|---|---|
| `dma_cmd_t` | `baddr[27:0]`, `n_beats[17:0]`, `first_nb[6:0]`, `first_last`, `keep_code[5:0]`, `eof`, `tag[3:0]`, `interr`, `is_null` | 67 |
| `burst_t` | `baddr[27:0]`, `len[7:0]`, `first`, `last`, `keep_code[5:0]`, `eof`, `tag[3:0]`, `interr`, `is_null` | 51 |
| `rd_trk_t` | `last`, `keep_code[5:0]`, `eof`, `tag[3:0]`, `interr`, `is_null` | 14 |
| `rd_ent_t` (data FIFO entry) | `data[511:0]`, `keep_code[5:0]`, `eoc`, `tlast`, `status[7:0]`, `nodata` | 529 |
| `wr_iq_t` (write intake queue) | `n_beats[17:0]`, `eof`, `is_null` | 20 |
| `wd_t` (W descriptor) | `len[7:0]`, `last`, `keep_code[5:0]` | 15 |
| `bt_t` (B tracking) | `last`, `tag[3:0]`, `interr`, `is_null` | 7 |
| `nb_t` (normalized write beat) | `data[511:0]`, `pad`, `eoc`, `interr` | 515 |
| `dma_sts_t` | `okay` [7], `slverr` [6], `decerr` [5], `interr` [4], `tag[3:0]` [3:0] | 8 |

The status layout is F6 (SPEC).

### 1.3 Functions

All functions use only their arguments.

**`decode_cmd(input logic [79:0] d, input int unsigned max_burst) -> dma_cmd_t`** (F2, A11, A13, D-U1)

- `btt = d[22:0]`, `saddr = d[65:32]`, `eof = d[30]`, `tag = d[69:66]`.
- Ignored fields: `d[23]` (TYPE), `d[29:24]` (DSA), `d[31]` (DRR), `d[79:70]`. This is SPEC F2/A13.
- `B[16:0] = btt[22:6]`, `r = |btt[5:0]`.
- `n_beats = {1'b0, B} + 18'(r)`. Range 0..131072.
- `keep_code = btt[5:0]`.
- `is_null = (btt == 23'd0)`.
- `baddr = saddr[33:6]` (low 6 bits forced to 0).
- `interr = |saddr[5:0]` (A13).
- `cap[6:0] = 7'(max_burst) - {1'b0, saddr[11:6] & 6'(max_burst-1)}` (beat offset inside the MAX_BURST window; **[review R1]** was `saddr[5:0]`).
- Range 1..max_burst.
- When max_burst = 1 the mask is 0, so cap = 1.
- `first_last = ({7'b0,B} < 24'(cap)) || ({7'b0,B} == 24'(cap) && !r)`. This is `n_beats <= cap` computed without the increment in series. A null command gives 1.
- `first_nb = first_last ? n_beats[6:0] : cap`. A null command gives 0.

**`keep_from_code(input logic [5:0] c) -> logic [63:0]`**
- Bit i = `(c == 6'd0) || (i < c)`. This gives all ones for 0, otherwise `(1<<c)-1` (F4, F9).

**`mk_sts(input logic [3:0] tag, input logic interr, slv, dec) -> logic [7:0]`**
- Returns `{!(interr|slv|dec), slv, dec, interr, tag}`.

**`resp_slv(r) = (r == 2'b10)`, `resp_dec(r) = (r == 2'b11)`.** OKAY and EXOKAY give no error (A10).

## 2. kvs_dma_fifo: synchronous FWFT FIFO

**Implementation decision.** This is an inferred LUTRAM template with asynchronous read and a head (output) register with a write bypass (ASSUMED, D3 refined).

Why:
- Writing into an empty FIFO makes the entry visible at the head in the next cycle (1 cycle).
- One push and one pop per cycle.
- All outputs come from registers.

This 1-cycle path is what gives P9: 3 cycles from command to AR, and 2 cycles from rlast to tlast. It also gives P3-P6: a head that reloads every cycle and no bubble at boundaries.

Alternatives not taken:
- `xpm_fifo_sync` in FWFT mode deasserts `empty` more than one cycle after a write (UG974 FWFT timing). That adds cycles on every path above. I did not check this in a run.
- `xpm_memory_sdpram` with a synchronous read needs a prefetch stage, which also adds a cycle.
- The arch's MEM_TYPE "block" option is dropped (ASSUMED). Block RAM can't read asynchronously and nothing in the spec needs it. `MEM_STYLE` accepts only `"distributed"` or `"registers"`; any other value is an elaboration error.

### 2.1 Parameters

| Parameter | Default | Check |
|---|---|---|
| `WIDTH` (int unsigned) | 8 | ≥ 1 |
| `DEPTH` (int unsigned) | 16 | power of two, ≥ 2 |
| `LIMIT` (int unsigned) | `DEPTH` | 1 ≤ LIMIT ≤ DEPTH |
| `MEM_STYLE` (untyped, see skill §3) | `"distributed"` | `"distributed"` or `"registers"` |

Localparams: `L_AW = $clog2(DEPTH)`, `L_CW = $clog2(DEPTH+1)`.

### 2.2 Ports

| Port | Dir | Width |
|---|---|---|
| `aclk`, `aresetn` | in | 1 |
| `s_data` | in | WIDTH |
| `s_valid` | in | 1 |
| `s_ready` | out | 1, registered |
| `m_data` | out | WIDTH, registered |
| `m_valid` | out | 1, registered |
| `m_ready` | in | 1 |
| `count` | out | L_CW, registered: entries held, head included |

### 2.3 Storage

- `(* ram_style = MEM_STYLE *) logic [WIDTH-1:0] mem [DEPTH];`
- Synchronous write in `always_ff`.
- Asynchronous read `mem[rd_ptr_q]`. Vivado maps this to RAM64M8/RAM32M16 SDP.
- No reset on the array.

Capacity is LIMIT entries in total, head included. The memory holds at most count−1 ≤ DEPTH−1 entries. Invariant: when the head is empty, the memory is empty.

### 2.4 Equations

```
push      = s_valid && s_ready_q
pop       = head_valid_q && m_ready
mem_empty = (count_q[L_CW-1:1] == '0)          // count_q <= 1
head_ld   = !head_valid_q || pop
from_mem  = head_ld && !mem_empty
bypass    = head_ld &&  mem_empty && push
mem_wr    = push && !bypass
count_d   = count_q + push - pop               // L_CW bits
always_ff (reset): if mem_wr  wr_ptr_q <= wr_ptr_q + 1
                 if from_mem rd_ptr_q <= rd_ptr_q + 1
                 if head_ld head_valid_q <= !mem_empty || push
                 count_q   <= count_d
                 s_ready_q <= (count_d < LIMIT)
always_ff (no reset): if mem_wr mem[wr_ptr_q] <= s_data
                    if from_mem head_data_q <= mem[rd_ptr_q] else if bypass head_data_q <= s_data
s_ready = s_ready_q; m_valid = head_valid_q; m_data = head_data_q; count = count_q
```

Reset values: `wr_ptr_q`, `rd_ptr_q`, `count_q`, `head_valid_q` and `s_ready_q` reset to 0. `s_ready` is therefore low during reset and rises one cycle after reset is released (F17).

Read/write hazard: when `from_mem` is active the memory is non-empty, so `rd_ptr_q != wr_ptr_q` and the two never collide. A bypass only happens when the memory is empty, so FIFO order is kept.

Simulation assertion (internal): `s_valid && !s_ready` is not an error inside the FIFO. Each user asserts it for the queues that must never overflow (§5.8, §6.8).

## 3. kvs_dma_sts_q: status queue with reservation (F6, F10, F16, D8)

Parameter `STS_DEPTH = 32` (power of two, ≥ 2).

### Ports

| Port | Dir | Width |
|---|---|---|
| `aclk`, `aresetn` | in | 1 |
| `rsv_ready` | out | 1, registered |
| `rsv_take` | in | 1 |
| `push_valid` | in | 1 |
| `push_data` | in | 8 |
| `m_axis_tdata` | out | 8 |
| `m_axis_tvalid` | out | 1 |
| `m_axis_tready` | in | 1 |

The status FIFO is `kvs_dma_fifo #(.WIDTH(8), .DEPTH(STS_DEPTH), .LIMIT(STS_DEPTH))`:
- `s_valid = push_valid`, `s_data = push_data`.
- Its head register drives `m_axis_tdata`/`m_axis_tvalid` directly (registered).

### Reservation counter

```
pop      = m_axis_tvalid && m_axis_tready
tot_d    = tot_q + rsv_take - pop                 // tot = reserved-not-pushed + held; $clog2(STS_DEPTH+1) bits
tot_q <= tot_d;  rsv_ready_q <= (tot_d < STS_DEPTH)  // reset: tot_q=0, rsv_ready_q=0
```

Callers assert `rsv_take` only while `rsv_ready` is 1. A push never needs room: the FIFO count is at most `tot_q`, which is at most STS_DEPTH.

Latency: a push in cN gives `tvalid` in cN+1. `tvalid` and `tdata` hold until `tready` (F16).

### Simulation-only

- Counter `rsv_out_q = +rsv_take − push_valid`.
- Assert `push_valid → rsv_out_q != 0` (no push without a reservation).
- Assert `push_valid → s_ready` of the FIFO.

## 4. kvs_dma_splitter (F3, A1, A11, P6, D5, D-U1)

### Burst rule (ASSUMED D-U1)

MAX_BURST must be a power of two, 1..64. The command starts at beat address `a = baddr`.

- First burst: `nb = min(n_beats, MAX_BURST − (a mod MAX_BURST))`. This is precomputed in `decode_cmd` as `first_nb`/`first_last`.
- Every later burst starts MAX_BURST-aligned: `nb = min(rem, MAX_BURST)`.

Proof that no burst crosses 4 KB: MAX_BURST divides 64, so the next MAX_BURST boundary is at or before the next 64-beat (4 KB) boundary.

For MAX_BURST = 64 this gives exactly `min(rem, 64 − addr[11:6])`, the arch formula.

### Parameters

`MAX_BURST = 64`, checked: power of two, 1..64. Localparam `L_MB = 7'(MAX_BURST)`.

### Ports

| Port | Dir | Width |
|---|---|---|
| `aclk`, `aresetn` | in | 1 |
| `s_cmd` (`dma_cmd_t`) | in | 67 |
| `s_cmd_valid` | in | 1 |
| `s_cmd_ready` | out | 1 |
| `sts_rsv_ready` | in | 1 |
| `sts_rsv_take` | out | 1 |
| `m_burst` (`burst_t`) | out | 51, registered |
| `m_burst_valid` | out | 1, registered |
| `m_burst_ready` | in | 1 |

### Registers

- With reset (to 0): `active_q`, `out_valid_q`.
- Without reset: `addr_q[27:0]`, `rem_q[17:0]`, `rem_fits_q`, `keep_q[5:0]`, `eof_q`, `tag_q[3:0]`, `interr_q`, `out_q` (`burst_t`).

### Equations

```
out_free     = !out_valid_q || m_burst_ready
s_cmd_ready  = !active_q && sts_rsv_ready && out_free
accept       = s_cmd_valid && s_cmd_ready
cont         = active_q && out_free
emit         = accept || cont
sts_rsv_take = accept
// burst being emitted
if (!active_q): b.baddr=s_cmd.baddr; b.len = s_cmd.is_null ? 8'd0 : {1'b0, s_cmd.first_nb - 7'd1};
              b.first=1; b.last=s_cmd.first_last; b.{keep_code,eof,tag,interr,is_null}=s_cmd.*
else:           b.baddr=addr_q; b.len = rem_fits_q ? {1'b0, rem_q[6:0] - 7'd1} : 8'(MAX_BURST-1);
              b.first=0; b.last=rem_fits_q; b.keep_code=keep_q; b.eof=eof_q; b.tag=tag_q;
              b.interr=interr_q; b.is_null=0
// next state (loaded when emit && !b.last)
if (!active_q): addr_d = s_cmd.baddr + 28'(s_cmd.first_nb); rem_d = s_cmd.n_beats - 18'(s_cmd.first_nb)
else:           addr_d = addr_q + 28'(MAX_BURST);              rem_d = rem_q - 18'(MAX_BURST)
rem_fits_d = !active_q ? (rem_d <= 18'(MAX_BURST)) : (rem_q <= 18'(2*MAX_BURST))
always_ff (reset):    if (out_free) out_valid_q <= emit;  if (emit) active_q <= !b.last
always_ff (no reset): if (emit) out_q <= b;
                    if (emit && !b.last) {addr_q, rem_q, rem_fits_q} <= {addr_d, rem_d, rem_fits_d};
                    if (accept) {keep_q,eof_q,tag_q,interr_q} <= s_cmd fields
```

Widths and value ranges:
- `first_nb` is 7 bits, range 0..64.
- `rem_q` is 18 bits.
- When `rem_fits_q = 1`, `rem_q` is in 1..64, so `rem_q[6:0]` is exact.
- Address arithmetic is 28-bit and wraps at 2^DMA_ADDR_W bytes. The engine never wraps.
- A null command (`n_beats = 0`, `first_last = 1`) gives one burst with `is_null = 1`, `len = 0`, `first = last = 1`, and the splitter stays inactive.

Throughput:
- A command that fits in one burst is accepted and emitted in the same cycle, so the splitter takes 1 command per cycle (P6).
- A multi-burst command emits one burst per cycle. The next command is accepted in the cycle after its last burst, with no bubble.

Timing:
- The loop is `addr_q`/`rem_q` → 28/18-bit add/sub → register. There is no min-tree in the loop.
- `rem_fits_d` is computed in parallel with the add.
- The ready chain is `m_burst_ready` (from `arready`, §5) → `out_free` → `s_cmd_ready` → `cmd_q` pop. That is about 3 LUT levels, watch point T3.

### Simulation-only (F3)

On each `m_burst` hs, assert:
- `first == 1` exactly when it is the first burst after an accept.
- `b.baddr == expected` (expected = command `baddr` on `first`, otherwise the previous burst's end).
- Non-first bursts: `b.baddr[5:0] & (MAX_BURST-1) == 0`.
- `len + 1 <= MAX_BURST`.
- `{1'b0, baddr[5:0]} + len <= 7'd63` (no 4 KB crossing).
- At `last`: the sum of `len + 1` over the command equals `n_beats` (non-null).

## 5. kvs_dma_rd: read engine

### 5.1 Parameters

| Parameter | Default |
|---|---|
| `MAX_OUTSTANDING_RD` | 16 |
| `RD_FIFO_DEPTH` | 64 |
| `MAX_BURST` | 64 |
| `RD_CMD_Q_DEPTH` | 16 |
| `STS_DEPTH` | 32 |
| `RD_AR_CREDIT` | 0 |

Checks are done at the top (§7.3). Localparams:
- `L_TRK_DEPTH = (MAX_OUTSTANDING_RD < 2) ? 2 : 2**$clog2(MAX_OUTSTANDING_RD)`.
- `L_OCC_W = $clog2(RD_FIFO_DEPTH+1)`.

### 5.2 Ports

| Port | Dir | Width | Notes |
|---|---|---|---|
| `aclk`, `aresetn` | in | 1 | |
| `s_axis_cmd_tdata` | in | 80 | |
| `s_axis_cmd_tvalid` | in | 1 | |
| `s_axis_cmd_tready` | out | 1 | registered |
| `m_axi_araddr` | out | DMA_ADDR_W | registered |
| `m_axi_arlen` | out | 8 | registered |
| `m_axi_arvalid` | out | 1 | registered |
| `m_axi_arready` | in | 1 | |
| `m_axi_rdata` | in | 512 | |
| `m_axi_rresp` | in | 2 | |
| `m_axi_rlast` | in | 1 | |
| `m_axi_rvalid` | in | 1 | |
| `m_axi_rready` | out | 1 | registered |
| `m_axis_tdata` | out | 512 | head register |
| `m_axis_tkeep` | out | 64 | decoded from head register, 1 LUT level |
| `m_axis_tlast` | out | 1 | head register |
| `m_axis_tvalid` | out | 1 | `head_valid && !nodata` |
| `m_axis_tready` | in | 1 | |
| `m_axis_sts_tdata` | out | 8 | |
| `m_axis_sts_tvalid` | out | 1 | |
| `m_axis_sts_tready` | in | 1 | |

### 5.3 Sub-instances

| Instance | Module | Configuration |
|---|---|---|
| `cmd_q_inst` | `kvs_dma_fifo` | WIDTH 67, DEPTH/LIMIT RD_CMD_Q_DEPTH. `s_data = decode_cmd(s_axis_cmd_tdata, MAX_BURST)`, `s_valid = s_axis_cmd_tvalid`, `s_axis_cmd_tready = s_ready` (F1, P6) |
| `splitter_inst` | `kvs_dma_splitter` | input from `cmd_q`; `sts_rsv_*` to `sts_q_inst` |
| `trk_q_inst` | `kvs_dma_fifo` | WIDTH 14, DEPTH L_TRK_DEPTH, LIMIT MAX_OUTSTANDING_RD |
| `data_q_inst` | `kvs_dma_fifo` | WIDTH 529, DEPTH RD_FIFO_DEPTH, LIMIT RD_FIFO_DEPTH, `"distributed"` |
| `sts_q_inst` | `kvs_dma_sts_q` | STS_DEPTH |

### 5.4 ar_issue (F3, F11, A2, D9, D-U2, D-U3)

The tracking entry is pushed when `ar_q` is loaded, not on the AR hs (ASSUMED D-U3). This makes the outstanding limit a registered `s_ready` gate and turns the null-drain test into "tracking empty". R can't arrive before AR, so the early push is safe. The tracking occupancy counts the AR waiting in `ar_q`, so it is never below the AXI outstanding count, and F11 holds.

```
sb      = splitter m_burst; sv = m_burst_valid
ar_free = !arvalid_q || m_axi_arready
cred_ok = (RD_AR_CREDIT == 0) || (cred_q > {.., sb.len})        // cred_q >= len+1; null: len=0 -> needs 1
go_data = sv && !sb.is_null && ar_free && trk_s_ready && cred_ok && !null_pend_q   // [review R2]
go_null = sv &&  sb.is_null && (trk_count == 0) && trk_s_ready && cred_ok && !null_pend_q // D-U2 drain, [review R2, R7]
go      = go_data || go_null
m_burst_ready = go
trk push: s_valid = go, s_data = {sb.last, sb.keep_code, sb.eof, sb.tag, sb.interr, sb.is_null}
always_ff (reset 0): arvalid_q <= go_data ? 1 : (m_axi_arready ? 0 : arvalid_q)
always_ff (no reset): if (go_data) {ar_baddr_q, ar_len_q} <= {sb.baddr, sb.len}
m_axi_araddr = {ar_baddr_q, 6'b0}; m_axi_arlen = ar_len_q; m_axi_arvalid = arvalid_q
```

Stall conditions:
- Data burst: `arvalid_q && !arready`, or `!trk_s_ready` (MAX_OUTSTANDING_RD reached), or `!cred_ok` (credit mode only).
- Null burst: any entry in tracking, or `cred_q == 0`.

When `trk_count == 0`, `ar_q` is empty too, because its burst is in tracking until rlast.

### 5.5 r_ingest (F4, F5, F7, F13, P3, A2, A9, A10)

Registers:
- With reset: `r_valid_q` (0), `rready_q` (0), `err_slv_q` (0), `err_dec_q` (0), `occ_q` (0), `cred_q` (RD_FIFO_DEPTH; used only when RD_AR_CREDIT=1).
- Without reset: `r_data_q[511:0]`, `r_resp_q[1:0]`, `r_last_q`.

```
r_hs = m_axi_rvalid && rready_q
always_ff: r_valid_q <= r_hs;  if (r_hs) {r_data_q,r_resp_q,r_last_q} <= {rdata,rresp,rlast}
th = trk head (rd_trk_t), tv = trk m_valid
slv = resp_slv(r_resp_q) | err_slv_q ; dec = resp_dec(r_resp_q) | err_dec_q
eoc = r_last_q && th.last                                  // last beat of the last burst of the command
beat_ent = {data:r_data_q, keep_code:th.keep_code, eoc:eoc, tlast:eoc && th.eof,
          status: mk_sts(th.tag, th.interr, slv, dec), nodata:0}
nodata_go = !r_valid_q && tv && th.is_null && (occ_q < RD_FIFO_DEPTH)
null_ent  = {data:'0, keep_code:'0, eoc:1, tlast:0, status: mk_sts(th.tag,1,0,0) (=0x10|tag), nodata:1}
data_q push: s_valid = r_valid_q || nodata_go;  s_data = r_valid_q ? beat_ent : null_ent
trk pop:     m_ready = (r_valid_q && r_last_q) || nodata_go
err regs: if (r_valid_q) {err_slv_q,err_dec_q} <= eoc ? 2'b00 : {slv,dec}
fifo_pop  = data_q pop (§5.6)
occ_d     = occ_q + r_hs + nodata_go - fifo_pop                // beats in r_q + data_q
occ_q <= occ_d
rready_q <= (RD_AR_CREDIT == 0) ? (occ_d < RD_FIFO_DEPTH) : 1'b1
credit (RD_AR_CREDIT=1): cred_q <= cred_q - (go ? {sb.len}+1 : 0) + fifo_pop
```

- Errors accumulate across all beats of all bursts of a command and clear on the `eoc` beat. The status is the OR of every beat's resp (A10).
- `eoc` is only set on the rlast beat of the burst whose tracking entry has `last=1`, so `end_of_cmd` and `tlast` appear once per command.
- `r_q` never stalls. In hybrid mode, `rready_q = 1` in cycle t means `occ_q(t) < DEPTH`, so the beat and the FIFO entry it becomes always have room.
- Result: `rready` is low exactly while `occ_q == RD_FIFO_DEPTH`, which is F13 with "FIFO" meaning `r_q` plus the data FIFO.

**RD_AR_CREDIT=1 (D9).** Each burst reserves len+1 entries when `ar_q` is loaded (a null burst reserves 1). Each pop of the data FIFO releases 1.

Invariant: `occ_q + (R beats issued but not yet received) = RD_FIFO_DEPTH − cred_q ≤ RD_FIFO_DEPTH`.
- Every arriving beat therefore has room, so `rready` stays 1 after reset and no beat is ever stalled in the HBM path.
- `cred_q` never goes negative, because a burst is issued only when `cred_q ≥ len+1`.
- Credits are reserved when `ar_q` is loaded rather than on the AR hs (ASSUMED D-U3). `ar_q` holds at most one burst, so the AR waiting in `ar_q` always owns its credits and the gate needs no same-cycle subtraction.

No deadlock in credit mode (requires `MAX_BURST ≤ RD_FIFO_DEPTH`, checked):
- Credits are held only by bursts already issued. Those are older than any waiting burst, or earlier bursts of the same command.
- Their data reaches the FIFO in order, and the FIFO head is always the oldest command's data.
- The engine consumes that head in command order (`kvs_engine.sv:1149-1181`), which releases credits.
- So the oldest waiting burst always gets enough credits eventually. A single burst never needs more than RD_FIFO_DEPTH credits.

### 5.6 rd_out (F4, F5, F6, A9, P4)

```
dh = data_q m_data (rd_ent_t), dv = data_q m_valid
m_axis_tvalid = dv && !dh.nodata
m_axis_tdata  = dh.data
m_axis_tkeep  = dh.eoc ? keep_from_code(dh.keep_code) : 64'hFFFF_FFFF_FFFF_FFFF
m_axis_tlast  = dh.tlast
fifo_pop      = dv && (dh.nodata || m_axis_tready)     // data_q m_ready = dh.nodata || m_axis_tready
sts push:      push_valid = fifo_pop && dh.eoc ; push_data = dh.status
```

- A nodata entry costs 1 cycle with `tvalid = 0` and never appears on `m_axis`.
- The status is pushed in the cycle of the eoc beat hs, so `status tvalid` comes 1 cycle after the `tlast` hs. It is never ahead of the data (A9).
- I7: `tvalid`, `tdata`, `tlast` and the keep inputs are head registers that change only on `fifo_pop`. So the outputs are stable while `tvalid && !tready`, and `tvalid` doesn't depend on `tready`.

### 5.7 Reset (rd)

Registers with a reset: `arvalid_q`, `r_valid_q`, `rready_q`, `err_*_q`, `occ_q`, `cred_q`, plus the sub-module registers listed in §2-4. All other registers have no reset.

### 5.8 Simulation-only (rd)

- **A13:** at a command hs with `s_axis_cmd_tdata[37:32] != 0`, `$error("unaligned SADDR")`.
- **No overflow:** assert `data_q` push → `data_q s_ready`, and `trk` push → `trk s_ready`.
- **R beat consistency:** assert `r_valid_q → tv && !th.is_null` (R beat with no outstanding burst, or null-drain violated).
- **F5:** counters `r_cnt` (R hs) and `s_cnt` (m_axis hs); assert `s_cnt ≤ r_cnt` at every m_axis hs.
- **F13:**
- hybrid: assert `(!rready_q && past_reset_1) → occ_q == RD_FIFO_DEPTH`;
- credit: assert `rready_q == 1` from the second cycle after reset;
- credit: assert `occ_q ≤ RD_FIFO_DEPTH − cred_q`.
- **F3 at the port:** on AR hs, assert `arlen < MAX_BURST`, `araddr[5:0] == 0`, `{1'b0,araddr[11:6]} + arlen ≤ 63`.
- **Status:** assert that `nodata` entries carry `status == {4'h1, tag}`.

## 6. kvs_dma_wr: write engine

### 6.1 Parameters

| Parameter | Default |
|---|---|
| `MAX_OUTSTANDING_WR` | 16 |
| `MAX_BURST` | 64 |
| `WR_CMD_Q_DEPTH` | 16 |
| `STS_DEPTH` | 32 |

Localparam `L_TRK_DEPTH = (MAX_OUTSTANDING_WR < 2) ? 2 : 2**$clog2(MAX_OUTSTANDING_WR)`.

### 6.2 Ports

| Port | Dir | Width | Notes |
|---|---|---|---|
| `aclk`, `aresetn` | in | 1 | |
| `s_axis_cmd_tdata` | in | 80 | |
| `s_axis_cmd_tvalid` | in | 1 | |
| `s_axis_cmd_tready` | out | 1 | |
| `m_axi_awaddr` | out | DMA_ADDR_W | |
| `m_axi_awlen` | out | 8 | |
| `m_axi_awvalid` | out | 1 | |
| `m_axi_awready` | in | 1 | |
| `m_axi_wdata` | out | 512 | |
| `m_axi_wstrb` | out | 64 | |
| `m_axi_wlast` | out | 1 | |
| `m_axi_wvalid` | out | 1 | |
| `m_axi_wready` | in | 1 | |
| `m_axi_bresp` | in | 2 | |
| `m_axi_bvalid` | in | 1 | |
| `m_axi_bready` | out | 1 | |
| `s_axis_tdata` | in | 512 | |
| `s_axis_tkeep` | in | 64 | ignored (A12) |
| `s_axis_tlast` | in | 1 | |
| `s_axis_tvalid` | in | 1 | |
| `s_axis_tready` | out | 1 | registered |
| `m_axis_sts_tdata` | out | 8 | |
| `m_axis_sts_tvalid` | out | 1 | |
| `m_axis_sts_tready` | in | 1 | |

### 6.3 Sub-instances

| Instance | Module | Configuration |
|---|---|---|
| `cmd_q_inst` | `kvs_dma_fifo` | WIDTH 67, DEPTH/LIMIT WR_CMD_Q_DEPTH |
| `iq_inst` | `kvs_dma_fifo` | WIDTH 20, DEPTH/LIMIT WR_CMD_Q_DEPTH |
| `splitter_inst` | `kvs_dma_splitter` | |
| `bt_q_inst` | `kvs_dma_fifo` | WIDTH 7, DEPTH L_TRK_DEPTH, LIMIT MAX_OUTSTANDING_WR |
| `wd_q_inst` | `kvs_dma_fifo` | WIDTH 15, DEPTH/LIMIT L_TRK_DEPTH |
| `wdone_q_inst` | `kvs_dma_fifo` | WIDTH 1, DEPTH/LIMIT L_TRK_DEPTH |
| `sts_q_inst` | `kvs_dma_sts_q` | STS_DEPTH |

Command intake (F1, F15):
```
dc = decode_cmd(s_axis_cmd_tdata, MAX_BURST)
s_axis_cmd_tready = cmd_q.s_ready && iq.s_ready                 // AND of two registers
cmd_hs = s_axis_cmd_tvalid && s_axis_cmd_tready
cmd_q: s_valid = cmd_hs, s_data = dc;  iq: s_valid = cmd_hs, s_data = {dc.n_beats, dc.eof, dc.is_null}
```
`tready` is low only while one of the two command queues is full.

### 6.4 aw_issue (F3, F12, D1, D-U2, D-U3)

```
ab = splitter m_burst
aw_free = !awvalid_q || m_axi_awready
go_data = sv && !ab.is_null && aw_free && bt_s_ready
go_null = sv &&  ab.is_null && (bt_count == 0) && bt_s_ready        // D-U2 drain, [review R7]
go = go_data || go_null ; m_burst_ready = go
bt push: s_valid = go, s_data = {ab.last, ab.tag, ab.interr, ab.is_null}
always_ff (reset 0): awvalid_q <= go_data ? 1 : (m_axi_awready ? 0 : awvalid_q)
always_ff (no reset): if (go_data) {aw_baddr_q, aw_len_q, aw_last_q, aw_keep_q} <= {ab.baddr, ab.len, ab.last, ab.keep_code}
aw_hs = awvalid_q && m_axi_awready
wd push: s_valid = aw_hs, s_data = {aw_len_q, aw_last_q, aw_keep_q}  // W never before its own AW (D1)
m_axi_awaddr = {aw_baddr_q, 6'b0}; m_axi_awlen = aw_len_q; m_axi_awvalid = awvalid_q
```

Why the W-side queues never overflow:
- `wd` occupancy ≤ `bt` occupancy ≤ MAX_OUTSTANDING_WR. A `wd` entry is pushed after its `bt` entry and popped before it (W before B).
- `wdone` occupancy ≤ `bt` occupancy.
- So `wd`/`wdone` never block. This is asserted.

### 6.5 wr_intake: stream normalization (F8, F15, F19, A12, EOF handling D-U4)

State:
- `typedef enum logic [1:0] {M_NORM=0, M_PAD=1, M_DROP=2} mode_e;`
- With reset: `act_q` (0), `mode_q` (M_NORM), `tready_q` (0), `ib_valid_q` (0), `ibs_valid_q` (0).
- Without reset: `rem_q[17:0]` (normalized beats still to emit for the current command), `eof_q`, `ib_q`, `ibs_q` (`nb_t`).

The 2-entry intake buffer (`ib_q` is the output register, `ibs_q` the skid register) follows the skid template in `coding-style-guide.md` §2, with the input gated as below.

```
iqh = iq m_data, iqv = iq m_valid
s_hs     = s_axis_tvalid && tready_q            // tready_q=1 only when act_q && (NORM with room || DROP)
rem_one  = (rem_q == 18'd1)
emit_str = s_hs && (mode_q == M_NORM)
emit_pad = act_q && (mode_q == M_PAD) && !ibs_valid_q
emit     = emit_str || emit_pad
e.data   = emit_pad ? '0 : s_axis_tdata
e.pad    = emit_pad
e.eoc    = rem_one
e.interr = emit_pad ? 1'b1 : (rem_one && eof_q && !s_axis_tlast)
cmd_end  = (emit_str && rem_one && (s_axis_tlast || !eof_q))
       || (emit_pad && rem_one)
       || (s_hs && mode_q == M_DROP && s_axis_tlast)
slot_free = !act_q || cmd_end
iq_pop    = slot_free && iqv                    // iq m_ready
next state (priority order):
if (iq_pop)        {act,mode,rem,eof}_d = {!iqh.is_null, M_NORM, iqh.n_beats, iqh.eof}   // null: skipped, 1 cycle
else if (cmd_end)  act_d = 0, mode_d = M_NORM
else if (emit_str) if (rem_one) mode_d = M_DROP            // eof_q && !tlast: missing tlast
                   else begin rem_d = rem_q - 1; if (s_axis_tlast) mode_d = M_PAD; end  // early tlast
else if (emit_pad) rem_d = rem_q - 1
(DROP beat without tlast: no change)
// intake buffer (skid)
ib_free     = !ib_valid_q || nb_ready
park        = emit && !ib_free
ib_valid_d  = ib_free ? (ibs_valid_q || emit) : ib_valid_q
ibs_valid_d = park ? 1'b1 : (ib_free ? 1'b0 : ibs_valid_q)
if (ib_free) ib_q <= ibs_valid_q ? ibs_q : e ;  if (park) ibs_q <= e
tready_d = act_d && ((mode_d == M_NORM && !ibs_valid_d) || mode_d == M_DROP)
nb_valid = ib_valid_q ; nb = ib_q
```

`emit` implies `!ibs_valid_q`: by construction `tready_q(t) = !ibs_valid_q(t)` in NORM, and `emit_pad` checks it. So no beat is ever lost.

How the beats are counted. A non-null command with N beats emits exactly N normalized beats; the last has `eoc = 1`.
- **Normal:** the N-th stream beat carries `tlast`.
- **Early tlast** (tlast on stream beat k < N):
- beats 1..k are stream data;
- beats k+1..N are pads (`pad = 1`, `interr = 1`);
- no more stream beats are taken for this command.
- **Missing tlast** (EOF=1 and beat N has no `tlast`):
- beat N gets `interr = 1`;
- then DROP takes and discards stream beats up to and including the next `tlast`.
- **EOF=0** (ASSUMED D-U4): beat N ends the command whether or not it has `tlast`, with no INTERR. A `tlast` before beat N is still an early tlast.
- **Null commands** take no beats.

F15: `tready_q` is 1 only while an accepted command still needs beats (NORM) or is dropping its excess beats (DROP).

```mermaid
stateDiagram-v2
[*] --> IDLE
IDLE --> NORM: iq_pop && !null
IDLE --> IDLE: iq_pop && null / no iq
NORM --> NORM: beat, rem>1, !tlast
NORM --> PAD: beat, rem>1, tlast
NORM --> DROP: beat, rem==1, eof && !tlast
NORM --> IDLE_or_NORM: beat, rem==1, tlast || !eof (cmd_end; next cmd loaded same cycle if iq valid)
PAD --> PAD: pad, rem>1
PAD --> IDLE_or_NORM: pad, rem==1 (cmd_end)
DROP --> DROP: beat !tlast (discard)
DROP --> IDLE_or_NORM: beat tlast (cmd_end)
```
(IDLE is `act_q = 0`.)

### 6.6 w_stage (F8, F9, P5)

The W skid uses the template in `coding-style-guide.md` §2:
- With reset (to 0): `wo_valid_q`, `ws_valid_q`, `wcnt_q[7:0]`.
- Without reset: `wo_q`, `ws_q` (`{wdata[511:0], wstrb[63:0], wlast}` = 577 bits).

```
wdh = wd m_data, wdv = wd m_valid
w_in_ready = !ws_valid_q
nb_ready   = wdv && w_in_ready                    // to intake buffer
w_go       = nb_valid && nb_ready
bl         = (wcnt_q == wdh.len)                  // last beat of burst
cl         = bl && wdh.last                       // last beat of command
w_beat     = {nb.data, nb.pad ? 64'h0 : (cl ? keep_from_code(wdh.keep_code) : '1), bl}
wd pop: m_ready = w_go && bl
if (w_go) wcnt_q <= bl ? 8'd0 : wcnt_q + 8'd1
wdone push: s_valid = w_go && cl, s_data = nb.interr
w_out_free = !wo_valid_q || m_axi_wready
park       = w_go && !w_out_free
wo_valid_q <= w_out_free ? (ws_valid_q || w_go) : wo_valid_q
ws_valid_q <= park ? 1 : (w_out_free ? 0 : ws_valid_q)
if (w_out_free) wo_q <= ws_valid_q ? ws_q : w_beat ;  if (park) ws_q <= w_beat
m_axi_wvalid = wo_valid_q; {m_axi_wdata, m_axi_wstrb, m_axi_wlast} = wo_q
```

- `wdone` is pushed when the command's last beat enters the W skid. That is at least 1 cycle before its W hs and at least 2 cycles before any B, so `wdone` is always valid when the command's last B is processed.
- The sim-only assertion in §6.8 checks `nb.eoc == cl`.

### 6.7 b_handler (F10, F12, A10, A11)

- With reset (to 0): `bready_q` (`bready_q <= 1` after reset), `b_valid_q`, `berr_slv_q`, `berr_dec_q`.
- Without reset: `b_resp_q`.

```
m_axi_bready = bready_q
always_ff: b_valid_q <= m_axi_bvalid && bready_q;  if (m_axi_bvalid && bready_q) b_resp_q <= m_axi_bresp
bth = bt m_data, btv = bt m_valid; wdn = wdone m_data
slv = resp_slv(b_resp_q) | berr_slv_q ; dec = resp_dec(b_resp_q) | berr_dec_q
null_go = !b_valid_q && btv && bth.is_null
bt pop:    m_ready = b_valid_q || null_go
wdone pop: m_ready = b_valid_q && bth.last
sts push:  push_valid = (b_valid_q && bth.last) || null_go
         push_data  = null_go ? {4'h1, bth.tag} : mk_sts(bth.tag, bth.interr | wdn, slv, dec)
if (b_valid_q) {berr_slv_q, berr_dec_q} <= bth.last ? 2'b00 : {slv, dec}
```

The status is pushed only when the B of the command's last burst is processed. Every earlier burst's B was processed before it, because tracking is in order (F10).

### 6.8 Simulation-only (wr)

- **A13:** at a command hs with `tdata[37:32] != 0`, `$error`.
- **No overflow:** assert `wd` push → `wd s_ready`, `wdone` push → `wdone s_ready`, `bt` push → `bt s_ready`.
- **B consistency:** assert `b_valid_q → btv && !bth.is_null`, and `b_valid_q && bth.last → wdone m_valid`.
- **Beat agreement:** assert `w_go → nb.eoc == cl`.
- **F10 at the port:**
- keep a SV queue of burst counts per command (count AW hs; at the AW hs with `aw_last_q`, push the count; a null command pushes 0 when its `bt` entry is pushed);
- at each status push, pop n and assert `b_hs_total − b_used ≥ n`, then `b_used += n`.
- **F3 at the port:** same checks as §5.8, on AW hs.
- **W after AW:** assert W hs count ≤ (sum of `awlen+1` over AW hs).

## 7. kvs_dma (top)

### 7.1 Parameters (I8)

| Parameter | Default |
|---|---|
| `MAX_OUTSTANDING_RD` | 16 |
| `MAX_OUTSTANDING_WR` | 16 |
| `RD_FIFO_DEPTH` | 64 |
| `MAX_BURST` | 64 |
| `RD_CMD_Q_DEPTH` | 16 |
| `WR_CMD_Q_DEPTH` | 16 |
| `STS_DEPTH` | 32 |
| `RD_AR_CREDIT` | 0 |

### 7.2 Ports (I1)

Exactly `prefilter_bd_wrapper.v:75-135`. These names are kept as they are: I1 overrides the AMD naming rule. All ports are on `axi_clk`.

| Group | Ports |
|---|---|
| Clock / reset | `axi_clk` in; `axi_resetn` in |
| AR | `M00_AXI_1_araddr[MEM_ADDR_WIDTH-1:0]`, `_arburst[1:0]`, `_arcache[3:0]`, `_arid[3:0]`, `_arlen[7:0]`, `_arprot[2:0]`, `_arsize[2:0]`, `_aruser[3:0]`, `_arvalid` (out); `_arready` (in) |
| AW | `M00_AXI_1_awaddr[MEM_ADDR_WIDTH-1:0]`, `_awburst[1:0]`, `_awcache[3:0]`, `_awid[3:0]`, `_awlen[7:0]`, `_awprot[2:0]`, `_awsize[2:0]`, `_awuser[3:0]`, `_awvalid` (out); `_awready` (in) |
| W | `M00_AXI_1_wdata[511:0]`, `_wstrb[63:0]`, `_wlast`, `_wvalid` (out); `_wready` (in) |
| B | `M00_AXI_1_bready` (out); `_bresp[1:0]`, `_bvalid` (in) |
| R | `M00_AXI_1_rready` (out); `_rdata[511:0]`, `_rresp[1:0]`, `_rlast`, `_rvalid` (in) |
| Read command | `s_axis_dm_mm2s_cmd_tdata[79:0]`, `_tvalid` (in); `_tready` (out) |
| Write command | `s_axis_dm_s2mm_cmd_tdata[79:0]`, `_tvalid` (in); `_tready` (out) |
| Read stream | `m_axis_dm_mm2s_tdata[511:0]`, `_tkeep[63:0]`, `_tlast`, `_tvalid` (out); `_tready` (in) |
| Write stream | `s_axis_dm_s2mm_tdata[511:0]`, `_tkeep[63:0]`, `_tlast`, `_tvalid` (in); `_tready` (out) |
| Read status | `m_axis_dm_mm2s_status_tdata[7:0]`, `_tkeep[0:0]`, `_tlast`, `_tvalid` (out); `_tready` (in) |
| Write status | `m_axis_dm_s2mm_status_tdata[7:0]`, `_tkeep[0:0]`, `_tlast`, `_tvalid` (out); `_tready` (in) |

Constant outputs (I6, A6, F16):

| Output | Value |
|---|---|
| `arid`, `awid` | `4'd0` |
| `arsize`, `awsize` | `3'b110` |
| `arburst`, `awburst` | `2'b01` |
| `arcache`, `awcache` | `4'b0011` |
| `arprot`, `awprot` | `3'b000` |
| `aruser`, `awuser` | `4'd0` |
| Both status `tkeep` | `1'b1` |
| Both status `tlast` | `1'b1` |

### 7.3 Structure and checks

Instances:
- `rd_inst` (`kvs_dma_rd`) gets the read-side parameters.
- `wr_inst` (`kvs_dma_wr`) gets the write-side parameters.
- They share only `aclk` (F14, D-P).

Local reset:
- `always_ff @(posedge axi_clk) begin rd_rstn_q <= axi_resetn; wr_rstn_q <= axi_resetn; end`. No reset on these flops.
- They drive the engines' `aresetn`. Vivado may replicate them.

Elaboration checks are generate-if blocks with `$fatal(1, "...")`. If `synth_design -rtl` rejects them, the same checks go in `` `ifndef SYNTHESIS `` `initial` blocks.

| Check | Source |
|---|---|
| 1 ≤ MAX_OUTSTANDING_RD ≤ 64 | C4 |
| 1 ≤ MAX_OUTSTANDING_WR ≤ 64 | C4 |
| MAX_BURST ∈ {1,2,4,8,16,32,64} | I8, A14, D-U1 |
| RD_FIFO_DEPTH power of two, ≥ 2 | |
| RD_CMD_Q_DEPTH power of two, ≥ 2 | |
| WR_CMD_Q_DEPTH power of two, ≥ 2 | |
| STS_DEPTH power of two, ≥ 2 | |
| RD_AR_CREDIT ∈ {0,1} | D9 |
| RD_AR_CREDIT=1 → RD_FIFO_DEPTH ≥ MAX_BURST | credit-mode deadlock freedom |

### 7.4 Simulation-only (top)

- **Port counters:** `ar_out += AR hs − (R hs && rlast)`, `aw_out += AW hs − B hs`.
- F11: assert `ar_out ≤ MAX_OUTSTANDING_RD`.
- F12: assert `aw_out ≤ MAX_OUTSTANDING_WR`.
- **A16:** keep `rst_prev_q <= axi_resetn`.
- If `!axi_resetn && rst_prev_q && (ar_out != 0 || aw_out != 0)`: `$error("kvs_dma: reset with AXI transactions outstanding")`.
- The counters are cleared while `axi_resetn = 0`.
- **I7:** for each of `m_axis_dm_mm2s` ({tdata,tkeep,tlast}), both status channels ({tdata}), AR ({araddr,arlen}), AW ({awaddr,awlen}) and W ({wdata,wstrb,wlast}): if `valid && !ready` at t (and in reset-free cycles), then at t+1 `valid == 1` and the payload equals its t value.
- **AXI responses without a request:** assert R hs only while `ar_out > 0`, and B hs only while `aw_out > 0`.

## 8. Storage summary

| Store | Depth × width | Implementation | Read latency | Notes |
|---|---|---|---|---|
| rd `cmd_q` | 16 × 67 | LUTRAM (RAM32M16) + 67-FF head | 0 (async) + head reg; write→head 1 cycle | |
| rd `trk_q` | 16 × 14 (pow2 ≥ MAX_OUT_RD) | LUTRAM + head | same | LIMIT = MAX_OUTSTANDING_RD |
| rd `data_q` | 64 × 529 | LUTRAM (≈76 RAM64M8 ≈ 608 LUT) + 529-FF head | same | LIMIT 64, 0 BRAM (D3) |
| `sts_q` ×2 | 32 × 8 | LUTRAM + head | same | reservation counter |
| wr `cmd_q` / `iq` | 16 × 67 / 16 × 20 | LUTRAM + head | same | |
| wr `bt_q` / `wd_q` / `wdone_q` | 16 × 7 / 16 × 15 / 16 × 1 | LUTRAM + head | same | |
| Registers | `r_q` 515, intake buffer 2 × 515, W skid 2 × 577, `spl_q` 51 ×2, `ar_q` 36, `aw_q` 43 | FF | | |

Resource estimate per instance (my count; confirm with V3): about 2.3-2.8k LUT (of which about 750 LUTRAM), about 4.0k FF, 0 BRAM. The write path's two 512-bit skids cost about 1.1k LUTs for muxes, more than `arch.md` §7's estimate. The DataMover today uses 4,224 LUT, 6,000 FF and 15 BRAM36.

## 9. Hazards

| ID | Hazard | Resolution | Cost |
|---|---|---|---|
| H1 | FIFO read and write of the same entry | bypass only when the memory is empty; otherwise `rd_ptr ≠ wr_ptr` | 0 |
| H2 | Null (BTT=0) entry at the tracking head while an R/B beat of a later burst is in `r_q`/`b_q` (one push port) | D-U2: a null burst leaves `ar_issue`/`aw_issue` only when its tracking queue is empty, so no R/B can be in flight | drains that direction once per BTT=0 command (engine never sends BTT=0) |
| H3 | W ahead of its AW | `wd` pushed on the AW hs, visible 1 cycle later | 0 |
| H4 | Status overflow blocking completion | reservation at splitter accept (`sts_q`) | 0; command intake stops only after STS_DEPTH unread statuses |
| H5 | Data FIFO overflow with registered `rready` | `occ` counts `r_q` + FIFO; `rready_q = occ_d < DEPTH` | 0 |
| H6 | Next R beat arriving the cycle after a tracking pop | next entry pushed at `ar_q` load, at least 2 cycles before its first R; head reloads in 1 cycle | 0 |
| H7 | B processed before the command's `wdone` exists | AXI: B after the last W hs; `wdone` is pushed at skid entry, before that hs (asserted) | 0 |
| H8 | Same-address read after write in memory | not ordered by the DMA (A6, F14); the write status is issued only after every B (F10), which the engine uses (`kvs_engine.sv` ct_wr_land) | n/a |
| H9 | Intake taking beats of a command not yet accepted (F15) | `tready_q` comes from the exact next state: only while a command needs beats or is dropping | 0 |

## 10. Latency and throughput

All cycle counts assume an idle DMA, `ready = 1` downstream, and a combinational-ready slave.

| Path | Cycles | Breakdown | Target |
|---|---|---|---|
| read command hs → `arvalid` | **3** | c0 hs, c1 `cmd_q` head, c2 `spl_q`, `arvalid` in c3 | P9 ≤ 4 |
| write command hs → `awvalid` | **3** | same as read | P9 ≤ 4 |
| rlast hs → `tlast tvalid` (data FIFO empty) | **2** | c0 R hs, c1 `r_q` (push, bypass), `tvalid` in c2 | P9 ≤ 4 |
| tlast hs → read status `tvalid` | **1** | | A9 |
| last B hs → write status `tvalid` | **2** | c0 B hs, c1 `b_q` (push), `tvalid` in c2 | F10 |
| write command hs → `s2mm tready` | **2** | | |
| stream beat hs → `wvalid` (desc ready) | **2** | | |
| AW hs → first `wvalid` (data ready) | **2** | | |
| null read command → status `tvalid` | **5** (idle) | after drain | F18 |
| null write command → status `tvalid` | **4** (idle) | after drain | F18 |

Throughput, at `axi_clk` = 250 MHz (4.0 ns): 1 beat/cycle × 64 B = 16 GB/s per direction.

| Item | Rate | Why |
|---|---|---|
| P3 (R) | 1 beat/cycle while `occ < DEPTH` | `r_q` never stalls |
| P4 (stream out) | 1 beat/cycle | the data FIFO head reloads on every pop (from memory or bypass), and bursts and commands share one FIFO, so there is no boundary state. Only a null command costs 1 cycle (its nodata entry). |
| P5 (W) | 1 beat/cycle | see the boundary proof below |
| P6 (commands) | 1 per cycle per direction | registered `s_ready` from `count_d` (a pop frees a slot the next cycle); the splitter accepts and emits a 1-burst command in the same cycle; `ar_free = !arvalid_q || arready`; `trk s_ready` from `count_d`; `rsv_ready` from `tot_d` |

**P5 at a burst boundary.** At the `bl` beat in cycle t, `wd` pops. The next descriptor is at the head in t+1 if it was pushed by t: from memory, or by bypass when it is pushed in t itself.

**P5 at a command boundary.**
- On the intake side, the `eoc` beat hs at t loads the next `iq` head in t, so `tready_q(t+1) = 1`.
- The PAD and DROP exits do the same.
- The intake buffer and the W skid keep 1/cycle under random `ready`, as the template does.

**P9.** Both 3 ≤ 4 and 2 ≤ 4 hold.

**Engine-level throughput.** Unchanged from `arch.md` §6 (A15, V5).

### Timing watch points (P7, 4.0 ns)

| ID | Path | Levels (estimate) | Mitigation |
|---|---|---|---|
| T1 | `m_axis_tready` → `fifo_pop` → 529-FF head CE + `rd_ptr` + status push + `occ`/`cred` | 2 LUT + fanout ~560 | Fallback if OOC fails: insert the skid template between the data FIFO head and `m_axis` (`nodata` filtered before it). This adds +1 cycle on rlast→tlast (3, P9 still met). It is not in the base design. |
| T2 | `rd_ptr_q`/`wr_ptr_q` → LUTRAM address fanout (~600 LUT inputs) | 1 + net | Vivado register replication (`phys_opt`) |
| T3 | `arready`/`awready` → `go` → `spl out_free` → `s_cmd_ready` → `cmd_q` pop/head load + `rsv_take` | ~4 LUT | acceptable; fallback is a skid on `spl_q` (no latency cost when unstalled) |
| T4 | splitter `addr_q` + 28-bit add | carry 4 × CARRY8 | none needed |
| T5 | intake: `s_axis_tvalid` → `cmd_end` → `iq_pop` → `tready_d`, 18-bit `rem_q == 1` | ~5 LUT | precompute `rem_one_q` if needed (it is `rem_d == 1` registered) |
| T6 | `wcnt_q == len` → `keep_from_code` → `wstrb` into W skid | ~3 LUT | none needed |

## 11. Test-relevant behavior

What a testbench must expect, per spec item.

| Item | Expected behavior (block TB) |
|---|---|
| F1 / P6 | Each command executes exactly once; commands are taken only on hs. `cmd tready` is low only when that direction's queue is full (read: 16 commands not yet taken by the splitter; write: `cmd_q` or `iq` holds 16) and in reset. 1-beat commands back to back are accepted 1 per cycle. |
| F2 / F20 | TYPE, DSA, DRR and bits [79:70] have no effect. EOF=0 on a read: no `tlast` on any beat of that command. Unaligned SADDR: the transfer uses `SADDR & ~63`, status INTERR (bit 4 = 1, OKAY = 0), and a sim `$error` (expect it in that test). |
| F3 | Every AR/AW: size 6, INCR, `len+1 ≤ MAX_BURST`, `addr[5:0] = 0`, no 4 KB crossing. The first burst ends at the next MAX_BURST-aligned beat address (or the end); later bursts are MAX_BURST-aligned and full except the last. Bursts are contiguous, in address order, and cover ceil(BTT/64) beats. |
| F4 | ceil(BTT/64) beats per command, in command order. `tkeep = '1`, except the last beat of the command gets `keep_from_code(BTT[5:0])`. `tlast` is on that beat iff EOF=1. |
| F5 | No stream beat leaves before its R beat is accepted. Measurable: rlast hs → `tlast tvalid` ≥ 2 cycles. |
| F6 / A9 | One status per command, in command order: `{OKAY, SLVERR, DECERR, INTERR, TAG}`. `tvalid` comes 1 cycle after the hs of the command's last stream beat. For BTT=0 there is no beat: the status comes after all earlier reads complete. |
| F7 / A10 | R errors: the beats and `tlast` are delivered unchanged. The status ORs SLVERR/DECERR over every beat of every burst of the command. EXOKAY counts as OKAY. |
| F8 / F9 | Memory gets the stream data at the F3 bursts. `wlast` is on each burst's last beat. `wstrb = '1`, except the command's last beat gets `keep_from_code(BTT%64)`. Pad beats have `wstrb = 0` and `wdata = 0`. Canary bytes after BTT stay unchanged. |
| F10 | Write status `tvalid` comes 2 cycles after the B hs of the command's last burst, never before every burst's B. Statuses are in command order. |
| F11 / F12 / P1 / P2 | AXI outstanding (AR hs → rlast hs; AW hs → B hs) ≤ MAX. With a slow slave it reaches MAX. A burst completing frees issue 2 cycles later (counted from the rlast/B handshake to the next `arvalid`/`awvalid`). |
| F13 / P3 | Hybrid: `rready` is low only while the read buffer (R register + FIFO) holds RD_FIFO_DEPTH entries; it never drops for any other reason, null drains included. A long `m_axis` stall loses no data. Credit mode: `rready` stays 1 after reset, and AR issue stalls instead. |
| F14 | A stalled write side (no stream data, B held, status not taken) never stops reads, and the reverse. |
| F15 | `s2mm tready = 0` when no command needs data. It rises 2 cycles after a write command hs. At most N beats per command are taken, plus the excess-through-tlast in the missing-tlast case. |
| F16 | Status tvalid/tdata are held until tready, `tkeep = 1`, `tlast = 1`. No status is lost at any `tready` pattern; command intake stops after 32 unread statuses (minus reservations). |
| F17 | From the second rising edge after `axi_resetn` goes low, until 1 cycle after the first edge with `axi_resetn = 1`: every valid (AR, AW, W, `m_axis`, status) and both `cmd tready`s and `s2mm tready` are 0. `rready`/`bready` are 0 in reset. After reset all queues are empty. Hold reset ≥ 4 cycles. |
| F18 | BTT=0: no AR/AW, no stream beat out, no stream beat taken, status `0x10 | tag`. Same direction's later commands keep running. |
| F19 | Early tlast on stream beat k < N: beats 1..k written, k+1..N written with `wstrb = 0`, INTERR, the next command's data starts at the next stream beat. Missing tlast (EOF=1): N beats written (the last masked), beats dropped through the next `tlast`, INTERR. EOF=0: no tlast check at beat N. |
| P4 | Back-to-back commands with `tready = 1`: one beat per cycle once the FIFO is filling. 1000 beats in ≤ 1000 + fill cycles. |
| P5 | Ideal slave and source: 1 W beat per cycle across burst and command boundaries (≥ 0.98 over 1000 beats). |
| P9 | Command hs → `arvalid`/`awvalid` = 3 cycles; rlast hs → `tlast tvalid` = 2 cycles (empty FIFO, `tready = 1`). |
| I7 | Every output valid holds until ready, with a stable payload (asserted internally). |
| A16 | Reset with outstanding AXI transactions prints a `$error` (TB reset tests must idle first). |
| D9 | With `RD_AR_CREDIT = 1`: same streams, statuses and memory as with 0; `rready` is constant 1; AR stalls when credits < len+1. |

## 12. Coverage (spec item → module / equation)

| Item | Where |
|---|---|
| F1 | `cmd_q` `s_ready_q` (§2.4), wr `s_axis_cmd_tready` (§6.3), splitter accept (§4) |
| F2 | `decode_cmd` (§1.3) |
| F3 | splitter (§4) + `ar`/`aw_issue` (§5.4, §6.4); assertions §4, §5.8, §6.8 |
| F4 | `r_ingest` `eoc`/`tlast`/`keep_code` (§5.5), `rd_out` `tkeep` (§5.6) |
| F5 | FIFO ordering (§5.5-5.6); assertion `s_cnt ≤ r_cnt` (§5.8) |
| F6 | `mk_sts`, `r_ingest` status, `rd_out` push, `sts_q` (§1.3, §3, §5.5-5.6) |
| F7 | `r_ingest` (resp affects only the status) (§5.5) |
| F8 | `wr_intake` + `w_stage` (§6.5-6.6) |
| F9 | `w_beat` `wstrb` (§6.6) |
| F10 | `b_handler` (§6.7); assertion §6.8 |
| F11 | `trk_q` LIMIT, `go_data` (§5.4); assertion §7.4 |
| F12 | `bt_q` LIMIT (§6.4); assertion §7.4 |
| F13 | `occ_q`/`rready_q` (§5.5); assertion §5.8 |
| F14 | separate `rd_inst`/`wr_inst` (§7.3) |
| F15 | `tready_d` (§6.5) |
| F16 | `sts_q` (§3), top constants (§7.2) |
| F17 | reset lists (§2.4, §3, §4, §5.7, §6.5-6.7), local reset (§7.3) |
| F18 | `decode is_null`, D-U2 drain, `nodata`/`null_go` (§5.4-5.6, §6.4, §6.7) |
| F19 | `wr_intake` PAD/DROP (§6.5) |
| F20 | `decode_cmd`, `eof → tlast`, A13 `$error` (§1.3, §5.5, §5.8, §6.8) |
| P1 / P2 | parameters (§5.1, §6.1, §7.1) |
| P3 | §5.5, §10 |
| P4 | §5.6, §10 |
| P5 | §6.5-6.6, §10 |
| P6 | §2.4, §4, §5.4, §10 |
| P7 | §10 timing watch points (verified by V3) |
| P9 | §10 latency table |
| I1 | §7.2 |
| I2 | single `aclk`, sync reset (§7.3) |
| I3 | cmd ports (§5.2, §6.2) |
| I4 | stream ports (§5.2, §6.2) |
| I5 | status ports + constants (§7.2) |
| I6 | top constants, `araddr`/`awaddr` `{baddr, 6'b0}` (§5.4, §6.4, §7.2) |
| I7 | registered/held outputs (§5.4, §5.6, §6.4, §6.6, §3); assertions §7.4 |
| I8 | parameters + checks (§7.1, §7.3) |
| A9 | `rd_out` status push (§5.6) |
| A10 | `resp_slv`/`resp_dec`, sticky OR (§1.3, §5.5, §6.7) |
| A11 | `is_null` path (§1.3, §5.5, §6.5, §6.7) |
| A12 | `wstrb` from BTT (§6.6), PAD/DROP (§6.5) |
| A13 | `decode_cmd`, `$error` (§1.3, §5.8, §6.8) |
| A14 | MAX_BURST default 64 (§7.1) |
| A15 | not a block function; V5 measurement |
| A16 | §7.4 |
| D9 | `RD_AR_CREDIT` (§5.4-5.5) |

## 13. Decisions in this document not in arch.md

| ID | Decision | Alternatives | Reason |
|---|---|---|---|
| D-U1 | MAX_BURST is a power of two; the first burst goes to the next MAX_BURST boundary, then aligned bursts; `first_nb`/`first_last` precomputed in decode | arch's per-cycle `min(rem, 64−a, MAX)` | removes the min-tree and address compare from the 1-cycle loop (T4); identical bursts at MAX_BURST=64 |
| D-U2 | A BTT=0 burst waits for its direction's tracking queue to be empty | null bypasses with a 512-bit R skid and B stall | keeps F13 exact and `bready=1` with no extra skid register; only BTT=0 pays (the engine never sends it) |
| D-U3 | Tracking queues (`trk`, `bt`) and read credits are taken at `ar_q`/`aw_q` load, not on the AR/AW hs; `wd` is still pushed on the AW hs | push at hs | the limit is a registered `s_ready`; the drain test is "count == 0"; conservative for F11/F12 |
| D-U4 | Write EOF=0: no tlast expected at the command end (no DROP, no INTERR) | ignore EOF on writes | DataMover-like; the engine always sets EOF=1 |
| D-U5 | Pad beats `wdata = 0`; `bready`/`rready` are registers, 0 in reset | | determinism; F17 |
| D-U6 | `kvs_dma_fifo` is LUTRAM-only (`"distributed"`/`"registers"`); arch's `"block"` option dropped | `xpm_fifo_sync` FWFT, BRAM prefetch | 1-cycle write→head needed for P9/P4; BRAM not needed by any item |
| D-U7 | Read status 1 cycle after the tlast hs (arch said 2) | | the push is the same cycle as the pop |
| D-U8 | Local reset flop delays the engine reset by 1 cycle | direct reset | skill §3 fanout; F17 timing stated in §11 |


---

## 14. Errata after the rtl-architect review (authoritative: overrides the sections above)

| ID | Section | Change | Severity |
|---|---|---|---|
| R1 | §1.3 decode_cmd, §4 | First-burst cap uses the beat offset `saddr[11:6]`, not `saddr[5:0]` (fixed in §1.3). §4 comment: "first burst ends at the next MAX_BURST boundary of `a = saddr[33:6]`". Without this a non-4KB-aligned BTT > 1 KB crosses 4 KB. | blocking, fixed |
| R2 | §5.4, §5.5 | New register `null_pend_q` in kvs_dma_rd: set on `go_null`, cleared on `nodata_go`, reset 0. `go_data` and `go_null` are gated by `!null_pend_q` (fixed in §5.4). No R can then arrive while a null is at the trk head, so `r_hs` and `nodata_go` are exclusive and `occ <= RD_FIFO_DEPTH`. Add assertion `!(r_hs && nodata_go)`. Write side unchanged. | blocking, fixed |
| R3 | §2 (D-U6) | **C7 holds: use XPM.** The storage array of `kvs_dma_fifo` is `xpm_memory_sdpram` with `MEMORY_PRIMITIVE("distributed")`, `READ_LATENCY_B(0)` (asynchronous read), `CLOCKING_MODE("common_clock")`, all FIFO equations of §2.4 unchanged. If `synth_design -rtl` or Questa rejects latency 0 for sdpram, use `xpm_memory_dpdistram` (READ_LATENCY_B = 0). The `MEM_STYLE` parameter and the `ram_style` attribute are dropped. | blocking, decided (lead) |
| R4 | §2.4, §5.6 (T1, T3) | Head register coding: mux select = `!mem_empty_q` (registered, updated from `count_d`), CE = `head_ld && (!mem_empty_q \|\| push)`. Only the CE depends on the consumer's ready. Same for the cmd_q head. | should-fix, adopted |
| R5 | §11 F11/F12 | A freed tracking slot is reused 3 cycles after the rlast / B handshake (c0 = hs, arvalid/awvalid in c3), not 2. ASSUMED, about 2/L loss at the limit (~2% at L=100). | doc fix |
| R6 | §5.5, §6.7, §5.4 (T3) | (a) `r_data_q/r_resp_q/r_last_q` and `b_resp_q` load every cycle, no CE (qualified by `r_valid_q`/`b_valid_q`). (b) The 2-entry skid on the splitter output (T3 fallback) is in the base design for both directions, so `arready`/`awready` do not reach `s_cmd_ready`. | should-fix, adopted |
| R7 | §5.4, §6.4 | `go_null` also requires `trk_s_ready` / `bt_s_ready` (fixed above). | nit, fixed |
| R8 | §7.3, §11 F17 | Local reset flop (D-U8) kept; outputs go low 1 cycle after `axi_resetn` falls. Requirement: reset held >= 2 cycles (the shell holds it much longer). | nit, documented |
| R9 | §4 | Precompute `fits2 = (n_beats <= first_nb + MAX_BURST)` in `decode_cmd` and carry it in `dma_cmd_t` (+1 bit), so `rem_fits_d` on the accept branch is not in series after the subtract. | nit, adopted |

Resolved ambiguities (rtl-coder must follow):
- A1: `cred_q` width `$clog2(RD_FIFO_DEPTH+1)`; credit test `cred_q >= CRED_W'(sb.len) + 1` (zero-extended).
- A2: `tot_q` width `$clog2(STS_DEPTH+1)`; `occ_q` width `$clog2(RD_FIFO_DEPTH+1)`.
- A3: see R4 (`mem_empty_q` is a register).
- A4: elaboration checks as `if (...) $fatal(...)` inside generate blocks wrapped in `` `ifndef SYNTHESIS ``; in synthesis use `$error`-free generate checks only where Vivado accepts them (lint with `synth_design -rtl`).
- A5: obsolete (R3).
- A6: intake buffer / skid registers load only on `emit` / skid moves; in DROP mode nothing is loaded.
- A7: FIFO `count` port width `$clog2(DEPTH+1)`; `trk_count == 0` uses it.

## 15. Errata after the RTL code review (authoritative: overrides §6 where they differ)

| ID | Section | Change |
|---|---|---|
| M1 | §6.4, §6.8 | `wd_q` is pushed when `aw_q` is loaded (`s_valid = go_data`, `wd_in` from the splitter burst `ab`), not on the AW handshake. W never waits for AWREADY (AXI4 A3.3.1) and never precedes its burst's AWVALID (WVALID rises 1 cycle after AWVALID at the earliest). The sim check becomes "W hs count <= sum of len+1 over bursts loaded into aw_q". The first version deadlocked against a slave that waits for W before AWREADY (block TB `awwait` / `+aw_waits_w`). |
| M2a | §6.5 (T5) | `rem_one_q <= (rem_d == 1)` precomputed, invariant `rem_one_q == (rem_q == 1)`. |
| M2b | §6.3, §6.5 | Write-stream input register: 2-entry skid `in_q`/`ins_q` in front of wr_intake; the intake works from the registered slice. `s_axis_dm_s2mm_tready = up_tready_q` from an upstream tracker (`up_q`, `up_next()`) that applies the intake's beat-to-command rule (n_beats; early tlast ends the command; missing tlast with EOF=1 drops through tlast; EOF=0 ends at beat N; nulls take nothing) on its own copy of the intake queue `iq2_inst` (pushed on the command hs). So the slice only takes beats of accepted commands (F15). Command tready = AND of cmd_q, iq, iq2 ready. +1 cycle from stream beat to wvalid; 1 beat/cycle unchanged. Reviewed equivalent to the intake case by case (rtl-critic, stress TB 25k commands). |
| m1 | §7.3 | Parameter checks are generate-if `$fatal` blocks also active in synthesis (Vivado: `[Synth 8-6058]` on e.g. MAX_BURST=48). |
| m2 | §1.3 | `fits2 = first_last || b < cap+MB || (b == cap+MB && !r)`, in parallel with `first_last` (equivalence: 28000 vectors). |
| open | — | Optional nits not applied: `up_st_t.drop` is redundant (equivalent); `in_q/ins_q` CE could drop the `up_take` term (port tvalid fanout); sim assertion `iq2 count <= iq count`. OOC timing is met without them (WNS +1.078 ns). |
