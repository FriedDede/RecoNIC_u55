# Cache V3: unit regression results

Regression of the lane cache v3 (hits complete out of order; design in `uarch_cache_v3.md`) on the unit testbench `tb/tb_cache_subsystem.sv`.

- Date: 2026-12-10.
- RTL: working tree on branch `chorys_dev`, not committed (phase A scheduler + phase B integration).
- Simulator: Xcelium 23.03. Driver: `tb/run_tb_cache_subsystem.sh`, `tb/run_v3_sweep.sh`, `tb/run_as11_equiv.sh`, `tb/run_mutation_regression.sh`, `tb/run_nmshr_bounds.sh`.

## 1. Result

Every configuration passes. No RTL bug was found by the regression. The failures of the first pass were testbench bugs, fixed in the testbench (section 6).

| Configuration | Options | Seeds | Result |
|---|---|---|---|
| Unit, W=4, L=64 / 128 / 256 | `-O 1 -B +fencecov_req=1` | 1, 2, 3 | 9/9 runs: 64/64 tests, 0 errors, all 9 fence cover points hit |
| Unit in-order, W=4, L=64 | `-O 0` | 1, 2, 3 | 3/3 runs: 56/56 tests, 8 skipped (OOO-only), 0 errors |
| Ways × line sweep, W ∈ {1,2,4,8} × L ∈ {64,128,256} | `-O 1 -B` | 1 | 12/12 runs: 64/64, 0 errors |
| N_MSHR ∈ {2,4,16,32,64} × L ∈ {64,256} | `-O 1 -B` | 1 | 10/10 runs: 64/64, 0 errors |
| N_MSHR ∈ {2,32,64}, L=64 | `-O 0` | 1 | 3/3 runs: 56/56, 8 skipped, 0 errors |
| ID width 2, L=64 / 128 / 256 | `-O 1 -B -I 2` | 1 | 3/3 runs: 64/64, 0 errors (o18 partly skipped, section 4) |
| AS11 equivalence: v3 with `OOO_EN=0` vs v2 (git HEAD), W ∈ {1,4} × L ∈ {64,128,256} | `-O 0` | 1, 2, 3 | 18/18 traces byte-identical, `AS11 PASSED` |
| Mutation regression (3 mutants) | `-O 1 -B` | 1, 2, 3 | 3/3 mutants detected (section 5) |
| N_MSHR bounds | | | N_MSHR = 1 and 65 rejected; 2 and 64 run `o16` and pass |
| Order-checker self-test | | | 19 cases, `TEST PASSED` |

`-O` selects `OOO_EN`. `-B` binds `tb/cache_order_checker.sv` to the scheduler probes; the elaboration logs of the sweep and of the ID-width-2 runs show the instance `order_chk_inst`.

## 2. What the bench checks

- Scoreboard per {AXI ID, direction}: R data and B responses are checked against a reference memory, in AXI per-ID order. An R or B of an ID without an outstanding request is an error.
- R interleave rule I4: R beats of different IDs interleave only at line boundaries (full-size INCR bursts).
- Order checker (`-B`), independent of the RTL:
  - O-GSEQ: gseq is contiguous, and every grant matches an S3 entry;
  - O-ID: per-ID order;
  - O-SLOT: same-slot order;
  - O-FILL: fills are granted in AR order;
  - O-VD-SET, O-VD-SEQ: dirty-victim write-backs per set and in sequence order;
  - O-DIRECT: an S3 entry on the direct path is the next grant;
  - O-HBM: no AR to a line with an AW still waiting for its B;
  - `assert_drained()` at the end of each test.
- O-CAM monitor (TB): a same-line match against RH or WH at S3 needs a valid RH/WH entry with that set and way.
- Bounds every cycle: MQ ≤ 64, RH ≤ 8, WH ≤ 8 entries; fills in flight ≤ N_MSHR.
- RTL assertions (SVA in `cache_queues.sv`, `cache_route.sv`, `cache_filter.sv`).

## 3. Out-of-order tests (doc §17)

Tests o1, o2, o5, o6, o7a, o7c and o7d check out-of-order completion. With `-O 0` they are reported SKIPPED and never counted as passed. Forced on against v2 (`-D TB_OOO_STUB`), all seven fail. So they detect a hit held behind an older miss. For example, against v2: `O1: read hit of another id took 213 cycles with a miss outstanding, quiet 12 (P1 +0)`.

o18 (added in this regression) drives one release counter to N_HQ = 8. It is skipped with `-O 0`.

Out-of-order activity in the seed-3 unit runs:

| L | R out of order | B out of order | R interleaved | HBM AR | HBM AW |
|---|---|---|---|---|---|
| 64 | 4287 | 2232 | 3053 | 93045 | 24904 |
| 128 | 4050 | 2026 | 1801 | 56795 | 15682 |
| 256 | 3709 | 2029 | 1032 | 38172 | 11130 |

## 4. Fence cover points

All nine are hit in every unit run (`+fencecov_req=1` turns a miss into an error). Counts for L=64, seed 1:

| Cover point | Hits |
|---|---|
| flag_set_on_popping_tail | 92 |
| coverage_rule_taken | 5629 |
| coverage_rule_not_taken_tail_moved | 180 |
| waiter_after_earlier_waiter_popped | 964 |
| release_counter_at_N_HQ | 1 (from o18) |
| s3_full_empty_after_push_RH | 276 |
| s3_full_empty_after_push_WH | 18 |
| direct_with_cur_finishing_bypass | 17294 |
| grant_into_nxt_while_cur_busy | 2563 |

o18 needs 10 distinct IDs. At ID width 2 it runs only partly, so `release_counter_at_N_HQ` is covered at ID width 4 only.

The RTL drives each point as a one-cycle pulse; the bit-to-event mapping is in the comment above `fence_cov` in `cache_sched_ooo.sv`. Points 2, 3, 5 and 6 were defined by the RTL author from the doc text (`ASSUMED`; the doc gives no signal-level definition).

## 5. Mutation regression

Each mutant changes four lines of RTL in a scratch copy. A mutant passes the regression only if no check catches it.

| Mutant | Change | Result |
|---|---|---|
| M1 | coverage rule removed (`&& !tail_f..` in the `w*` fence waits, `cache_route.sv`) | detected, seed 1: assertion `a_flag_owner_wh` (`cache_queues.sv:301`) |
| M2 | same-cycle release removed (`flag_set && tail == head` term of `inc_*`, `cache_queues.sv`) | detected, seed 1: `n12: TIMEOUT after 2400000 cycles (hang)` |
| M3 | CAM valid term removed from `slm_*` / `idm_*` (`cache_route.sv`) | detected, seed 2: `O-CAM: slm_rh set at S3 without a valid RH entry of set 246 way 1` |

M3 survived the first pass. The doc names an RTL assertion `a_wait_live` as its detector, but that assertion does not exist in the RTL. The TB monitor O-CAM was added to catch it (section 7).

## 6. Testbench fixes made during the regression

| Test | First-pass failure | Cause | Fix |
|---|---|---|---|
| n15b / n15c | fill and write-back counts read 0 with `OOO_EN=1` | the bench read `fills_out` / `wb_out` from the filter, which are 0 in OOO mode | read them from the scheduler; in OOO mode the bound is `min(N_MSHR, 48) ≤ max fills ≤ N_MSHR`, because granted fills leave the S0 read credit (49 seen at L=256, N_MSHR=64) |
| o7a | "hits were held by misses" | 40 misses + 16 hits exceed the 48-read S0 admission credit; the hold is allowed by design decision 16 | 32 misses + 16 hits, strict check kept |
| o7c | no hit routed to MQ on RH full | at W=1 the write lines evicted the read-hit lines; at N_MSHR ≥ 32 misses + hits exceed the 48-read credit | disjoint write lines; misses = N_MSHR+4 when ≤ 20, else 18 |
| o7d | timeout at N_MSHR=64 | cumulative launch delay spread 65 writes over about 2000 cycles | delay fixed |
| o13 | data race at W=8, L=256 (also with `-O 0`) | read and write sets overlapped at small set counts | disjoint sets |
| o18 (ID width 2) | release counter 3, expected 8 | the test needs 10 distinct IDs | partly skipped below 16 IDs |

## 7. Limits and open items

- The ways × line sweep, the N_MSHR points and the ID-width-2 points ran with seed 1 only. Unit, in-order and AS11 ran seeds 1-3.
- At N_MSHR > 16, o7c cannot also exhaust the fill credit: 30 hits plus N_MSHR+4 misses exceed the 48-read admission cap. Its RH-full and WH-free checks still run.
- N_MSHR = 1 is rejected at elaboration by a width error in `cache_fifo.sv:54`, before the `N_MSHR` range `$fatal` runs. The 65 case hits the `$fatal`.
- `a_wait_live` (named in `uarch_cache_v3.md`) is not implemented in the RTL. The TB monitor O-CAM replaces it. An RTL assertion checking `slm_*` against the live entries at S3 can be added if wanted.
- Not run here: code or functional coverage merge, and the lane-level regression and profiling (reported separately).

## 8. Logs

Scratch space, not kept in the repo: `/tmp/claude-1001/s/307021302848/scratchpad/tbv3/full2/`:
- `unit{64,128,256}.log`
- `o0.log`
- `sweep/`
- `idw2/`
- `m0/`
- `as11.log`
- `mut.log`
- `nmshr_bounds.log`

The first pass (failures and triage) is in `.../tbv3/full/`.
