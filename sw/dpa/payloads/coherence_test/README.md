# DPA coherence payload (test)

Test payload for the lane testbench (`hw/reconic/compute/dpa/tb`, tests `coh*`): for every VALID RX packet the CE reads the bytes the packet writer just wrote
(through the lane cache; target_cache 00/01/11), rewrites bytes in place and posts the packet on the TX ring. Same structure as `../descriptors_test`.

- `main.c`: the transform is documented at the top of the file; the testbench model is `coh_xform()` in `tb_dpa_lane_tests2.svh`. Keep both in sync.
- Job area (host writes before the mailbox GO, CE view `0x1000_0080`): base, stride, nbuf, cap, conf_lines; the CE writes err (read-back mismatches) and handled count.
- The VexRiscv D$ is write-through and not coherent with the packet writer, so the payload invalidates it with the VexRiscv management instruction (opcode MISC-MEM 0x0F, funct3 = 5) before reading a packet and before the read-back check. Build-time `FLUSH_MODE` (`make FLUSH_MODE=n`, `-DFLUSH_MODE=n`):
  - `2` (default): single-line invalidate, `.insn i 0x0F, 5, x0, <addr>, 0` (rs1 = line address, VexRiscv `lineId = rs1 >> 5`, index bits only, ~3 core cycles of stall plus ~10 cycles of loop code per line), issued for exactly the 32 B D$ lines of the packet before the read and for the lines of the touched bytes before the read-back. Everything else (stack, globals) stays cached.
  - `1`: whole-D$ invalidate, `.word 0x0000500F` (rs1 = x0): the flusher walks all 256 lines, ~258 core cycles stalled per flush, two flushes per packet, and the stack/globals are refetched afterwards. Cheaper than mode 2 for packets of roughly 512 B and above, more expensive below (measurements: `hw/reconic/compute/dpa/tb/tb_dpa_lane_perf.svh`, test `perf`).
  - `0`: no invalidate. The data read is stale by construction: timing experiments only (run the `perf` test with `+nocheck`).
- VexiiRiscv (`make CORE=vex2`, `-DCE_VEX2`, compute engine `compute_engine_vex2`): write-back D$, 64 B lines, maintained with Zicbom through
  `../../platform/dpa_dcache.h` (the CE D$ helpers for every payload that reads or modifies packets; its header documents the VexiiRiscv cbo behaviour).
  `FLUSH_MODE=2`: `cbo.inval` of the packet lines before the read; after the writes `cbo.clean` of the written lines, `fence` (it waits for their
  write-back B), `cbo.inval`, read-back through the lane cache (so the self-check also checks the write-back). `FLUSH_MODE=1` is a build error
  (no whole-D$ invalidate on VexiiRiscv). The `CORE=vex` binary is unchanged by the port. The `coh*` tests pass on vex2 also with the lane cache
  off (EC=0) and the TX data check on. Profile 3 of both cores: `sim/dpa_profiling/20261214_vex_p3`, `20261214_vex2_p3`.
- Buffers are multiples of the cache line (64, 128, 256 B all work, nothing here depends on `DPA_CACHE_LINE`).
- `make BUILD_DIR=<dir>` builds `<dir>/dpa_coh.{elf,bin,hex}`; `run_lane_tb.sh` builds and loads it for the `coh*` tests.
