`include "axi_typedef.svh"
`include "axi_assign.svh"

// Compute engine, riscv-mini cores (hw/riscv-cores, hw/cores/riscv-mini):
// @ input:  ref_clk / ref_areset_n, reference of the cluster clock generators
// @ output: 64-bit AXI channels to the dram (cache) and to the descriptor memory, one per cluster
// Same ports, address map and clocking as compute_engine_snitch, selected with CE_CORE=mini
// (CE_MINI define in compute_logic_wrapper.sv).
//
// riscv-mini (as in hw/riscv-cores/hw/cluster/tops/u55_mini_top.sv): RV32I, reset pc 0x200,
// machine mode trap vector 0x1c0, no external interrupts, mhartid always 0.
// Its Tile is generated from chisel (make -C hw/riscv-cores <build>/riscv_mini/Tile.sv) and
// boots from a bootrom built for it (make -C hw/riscv-cores/bootrom_u55 CORE=mini).
//
// Clocking (as in u55_mini_top.sv):
//   core domain     one clock per core, each core is wrapped in its clock domain (mini_cd_wrapper)
//   cluster domain  one clock per cluster: crossbar, bootrom, clint
//   output domains  dram_axim_clk / desc_axim_clk, crossed with axi_cdc
// Every cluster has its own clock generator (cluster_clk_gen, xlnx_clk_gen_cluster IP).
// The reset is asserted asynchronously and released by a rstgen in each clock domain.

module compute_engine_mini
    import dpa_pkg::*;
#(
    // clock relation of the outputs to ref_clk (the instantiating lane's DESC_CLK_DOM_MODE / CACHE_CLK_DOM_MODE). With the cluster on
    // ref_clk (CLUSTER_CLK_DOM_MODE = SAME_CLOCK), SAME_CLOCK replaces that output's axi_cdc with an axi_cut. ASYNC_CDC: axi_cdc.
    parameter cd_mode DESC_CLK_DOM_MODE  = ASYNC_CDC,
    parameter cd_mode CACHE_CLK_DOM_MODE = ASYNC_CDC
)
(
    input   logic ref_clk, // 250Mhz
    input   logic ref_areset_n,

    // DRAM MEMORY CHANNEL
    output  axim64_core2mem_req_t [dpa_pkg::DRAM_CH_NUMBER-1 : 0] m_axim_dram_req,
    input   axim64_core2mem_resp_t [dpa_pkg::DRAM_CH_NUMBER-1 : 0] m_axim_dram_resp,
    input   logic dram_axim_clk,
    input   logic dram_axim_reset_n [dpa_pkg::DRAM_CH_NUMBER],

    // DESCRIPTOR MEMORY CHANNEL
    output  axim64_core2mem_req_t  [dpa_pkg::DRAM_CH_NUMBER-1 : 0]  m_axim_desc_req,
    input   axim64_core2mem_resp_t  [dpa_pkg::DRAM_CH_NUMBER-1 : 0] m_axim_desc_resp,
    input   logic desc_axim_clk,
    input   logic desc_axim_reset_n
);

// core clock domain mode. The core and cluster clocks are equal in the default build (250/250), so the core
// runs on the cluster clock and the core -> cluster CDC is bypassed (wrapper SAME_CLOCK). Only ASYNC_CDC and
// SAME_CLOCK are implemented.
localparam cd_mode CE_CLK_DOM_MODE = SAME_CLOCK;
if (CE_CLK_DOM_MODE != ASYNC_CDC && CE_CLK_DOM_MODE != SAME_CLOCK) begin : gen_ce_clk_dom_mode_check
    $error("CE_CLK_DOM_MODE: only ASYNC_CDC and SAME_CLOCK are implemented");
end

// cluster clock domain mode. SAME_CLOCK: the cluster (crossbar, bootrom, clint) and every core run on ref_clk, no cluster_clk_gen
// (no MMCM: CE_FREQ_CORE / CE_FREQ_CLUSTER must be the ref_clk frequency, scripts/Makefile check_ce_clocks); the core -> cluster CDC
// is bypassed as well. ASYNC_CDC: one cluster_clk_gen per cluster, clocks generated from ref_clk.
localparam cd_mode CLUSTER_CLK_DOM_MODE = SAME_CLOCK;
if (CLUSTER_CLK_DOM_MODE != ASYNC_CDC && CLUSTER_CLK_DOM_MODE != SAME_CLOCK) begin : gen_cluster_clk_dom_mode_check
    $error("CLUSTER_CLK_DOM_MODE: only ASYNC_CDC and SAME_CLOCK are implemented");
end
if (DESC_CLK_DOM_MODE != ASYNC_CDC && DESC_CLK_DOM_MODE != SAME_CLOCK) begin : gen_desc_clk_dom_mode_check
    $error("DESC_CLK_DOM_MODE: only ASYNC_CDC and SAME_CLOCK are implemented");
end
if (CACHE_CLK_DOM_MODE != ASYNC_CDC && CACHE_CLK_DOM_MODE != SAME_CLOCK) begin : gen_cache_clk_dom_mode_check
    $error("CACHE_CLK_DOM_MODE: only ASYNC_CDC and SAME_CLOCK are implemented");
end
localparam bit ClusterOnRef = (CLUSTER_CLK_DOM_MODE == SAME_CLOCK);
localparam bit CoreOnCluster = (CE_CLK_DOM_MODE == SAME_CLOCK) || ClusterOnRef;     // core clock = cluster clock: no core CDC
// an output CDC is removed only when both ends run on ref_clk
localparam bit DescSameClock = ClusterOnRef && (DESC_CLK_DOM_MODE == SAME_CLOCK);
localparam bit DramSameClock = ClusterOnRef && (CACHE_CLK_DOM_MODE == SAME_CLOCK);

localparam CORE_NUMBER          = dpa_pkg::CORE_NUMBER       ;
localparam CLUSTER_NUMBER       = dpa_pkg::CLUSTER_NUMBER    ;
localparam DRAM_CH_NUMBER       = dpa_pkg::DRAM_CH_NUMBER    ;
localparam AxiAddrWidth         = dpa_pkg::ce_AddrWidth      ;
localparam AxiDataWidth         = dpa_pkg::ce_DataWidth      ;
localparam AxiIdWidthToUncore   = dpa_pkg::ce_IdWidthToUncore;
localparam AxiUserWidth         = dpa_pkg::ce_UserWidth      ;
// riscv-mini Tile: one AXI master (I$ and D$ arbitrated), 5-bit ids
localparam AxiIdWidthMini       = 5;
// crossbar slave ports: the crossbar prepends $clog2(CORE_NUMBER) bits, the uncore id width
// is fixed by dpa_pkg (compute_logic_wrapper, dev-mem crossbar ID budget)
localparam AxiIdWidthCore       = AxiIdWidthToUncore - $clog2(CORE_NUMBER);

if (AxiIdWidthCore < 1) begin : gen_id_width_check
    $error("compute_engine_mini: %0d cores do not fit in %0d uncore id bits", CORE_NUMBER, AxiIdWidthToUncore);
end

// xbar config
localparam axi_pkg::xbar_cfg_t xbar_cfg = '{
    NoSlvPorts:         CORE_NUMBER,
    NoMstPorts:         4,
    MaxMstTrans:        16,
    MaxSlvTrans:        16,
    FallThrough:        1'b0,
    LatencyMode:        axi_pkg::CUT_ALL_PORTS,
    PipelineStages:     1,
    AxiIdWidthSlvPorts: AxiIdWidthCore,
    AxiIdUsedSlvPorts:  AxiIdWidthCore,
    UniqueIds:          '0,
    AxiAddrWidth:       AxiAddrWidth,
    AxiDataWidth:       AxiDataWidth,
    NoAddrRules:        4
};

// generate the address map (same as compute_engine_snitch)
typedef axi_pkg::xbar_rule_32_t  rule_t;
function rule_t [3:0] addr_map_gen ();
    // rom address 0x0 -> 0xffff (riscv-mini resets at 0x200)
    addr_map_gen[0] = rule_t'{
        idx:        unsigned'(0),
        start_addr: 32'h0000_0000,
        end_addr:   32'h0001_0000,
        default:    '0
    };
    // dram address 0x8000000 -> 0x8000000 + clog2(size)
    addr_map_gen[1] = rule_t'{
        idx:        unsigned'(1),
        start_addr: 32'h8000_0000,
        end_addr:   32'h8000_0000 + 32'h8000_0000, // 2GB per cluster here
        default:    '0
    };
    // DESC BRAM
    addr_map_gen[2] = rule_t'{
        idx:        unsigned'(2),
        start_addr: 32'h1000_0000,
        end_addr:   32'h2000_0000, // 256MB aperture
        default:    '0
    };
    // CLINT (Pulp Specs RISC-V privilege spec 1.11 compatible CLINT )
    addr_map_gen[3] = rule_t'{
        idx:        unsigned'(3),
        start_addr: 32'h0200_0000,
        end_addr:   32'h0200_C000,
        default:    '0
    };
endfunction

localparam rule_t [3:0] AddrMapUncore = addr_map_gen();

// axi busses: [CLUSTER_NUMBER-1:0] clusters, cluster domain

AXI_BUS #(
    .AXI_ADDR_WIDTH ( AxiAddrWidth     ),
    .AXI_DATA_WIDTH ( AxiDataWidth     ),
    .AXI_ID_WIDTH   ( AxiIdWidthToUncore ),
    .AXI_USER_WIDTH ( AxiUserWidth     )
) axi_dram[CLUSTER_NUMBER-1:0](), axi_desc[CLUSTER_NUMBER-1:0]();

// output domains
AXI_BUS #(
    .AXI_ADDR_WIDTH ( AxiAddrWidth     ),
    .AXI_DATA_WIDTH ( AxiDataWidth     ),
    .AXI_ID_WIDTH   ( AxiIdWidthToUncore ),
    .AXI_USER_WIDTH ( AxiUserWidth     )
) axi_cdc2out_dram[DRAM_CH_NUMBER-1:0](), axi_cdc2out_desc[DRAM_CH_NUMBER-1:0]();

// clocking and reset declaration: core and cluster (crossbar) domains,
// the core resets are generated inside the mini_cd_wrapper
logic [CLUSTER_NUMBER-1:0][CORE_NUMBER-1:0] clk_core;
logic [CLUSTER_NUMBER-1:0]                  clk_cluster, rst_cluster_n, cluster_locked;
(* keep = "true" *) logic ce_rst_async_n;

// the logic is in reset until all the cluster plls lock and the reference reset is released
assign ce_rst_async_n = ref_areset_n & (&cluster_locked);

// Per-cluster reset. An output without CDC (DescSameClock / DramSameClock) connects the cluster directly to the desc_mem / cache logic,
// whose input spill registers accept (and drop) a request while they are in reset: the cluster (cores included) is also held in reset by
// that output's reset and leaves reset after it (rstgen). With a CDC, its destination half is in the output reset and nothing leaks.
logic [CLUSTER_NUMBER-1:0] cluster_rst_async_n;

// ---------------
// Clusters
// ---------------

for ( genvar i=0; i<CLUSTER_NUMBER; ++i) begin  : mini_cluster_gen

    if (ClusterOnRef) begin : gen_clk_ref
        // cluster and cores on ref_clk, no clock generator
        assign clk_cluster[i]    = ref_clk;
        assign clk_core[i]       = {CORE_NUMBER{ref_clk}};
        assign cluster_locked[i] = 1'b1;
    end else begin : gen_clk_gen
        // cluster clock generator: crossbar clock and one clock per core
        cluster_clk_gen #(
            .NumCores      ( CORE_NUMBER       )
        ) i_cluster_clk_gen (
            .clk_in1       ( ref_clk           ), // 250 Mhz ref clk
            .reset         ( ~ref_areset_n     ),
            .locked        ( cluster_locked[i] ),
            .clk_cluster_o ( clk_cluster[i]    ),
            .clk_core_o    ( clk_core[i]       )
        );
    end
    assign cluster_rst_async_n[i] = ce_rst_async_n & (DescSameClock ? desc_axim_reset_n : 1'b1) & (DramSameClock ? dram_axim_reset_n[i] : 1'b1);
    rstgen i_rstgen_cluster (
        .clk_i        ( clk_cluster[i]     ),
        .rst_ni       ( cluster_rst_async_n[i] ),
        .test_mode_i  ( '0                 ),
        .rst_no       ( rst_cluster_n[i]   ),
        .init_no      (                    ) // keep open
    );

    AXI_BUS #(
        .AXI_ADDR_WIDTH ( AxiAddrWidth     ),
        .AXI_DATA_WIDTH ( AxiDataWidth     ),
        .AXI_ID_WIDTH   ( AxiIdWidthCore   ),
        .AXI_USER_WIDTH ( AxiUserWidth     )
    ) axi_mini2xbar[CORE_NUMBER - 1 : 0]();

    for ( genvar j=0; j<CORE_NUMBER; ++j) begin  : core_gen
        AXI_BUS #(
            .AXI_ADDR_WIDTH ( AxiAddrWidth     ),
            .AXI_DATA_WIDTH ( AxiDataWidth     ),
            .AXI_ID_WIDTH   ( AxiIdWidthMini   ),
            .AXI_USER_WIDTH ( AxiUserWidth     )
        ) axi_mini();

        mini_cd_wrapper #(
            .AxiAddrWidth   ( AxiAddrWidth   ),
            .AxiDataWidth   ( AxiDataWidth   ),
            .AxiUserWidth   ( AxiUserWidth   ),
            .AxiIdWidth     ( AxiIdWidthMini ),
            .SAME_CLOCK     ( CoreOnCluster )
        ) i_mini (
            .clk_core_i     ( clk_core[i][j]   ),
            .clk_cluster_i  ( clk_cluster[i]   ),
            .rst_cluster_ni ( rst_cluster_n[i] ),
            .rst_ni         ( cluster_rst_async_n[i] ),
            .noc            ( axi_mini         )
        );

        // Tile ids (5 bits) -> crossbar slave port ids, remapped (cluster domain)
        axi_iw_converter_intf #(
            .AXI_SLV_PORT_ID_WIDTH        ( AxiIdWidthMini     ),
            .AXI_MST_PORT_ID_WIDTH        ( AxiIdWidthCore     ),
            .AXI_SLV_PORT_MAX_UNIQ_IDS    ( 2**AxiIdWidthCore  ),
            .AXI_SLV_PORT_MAX_TXNS_PER_ID ( 4                  ),
            .AXI_SLV_PORT_MAX_TXNS        ( 8                  ),
            .AXI_MST_PORT_MAX_UNIQ_IDS    ( 2**AxiIdWidthCore  ),
            .AXI_MST_PORT_MAX_TXNS_PER_ID ( 4                  ),
            .AXI_ADDR_WIDTH               ( AxiAddrWidth       ),
            .AXI_DATA_WIDTH               ( AxiDataWidth       ),
            .AXI_USER_WIDTH               ( AxiUserWidth       )
        ) i_iw_converter (
            .clk_i  ( clk_cluster[i]    ),
            .rst_ni ( rst_cluster_n[i]  ),
            .slv    ( axi_mini          ),
            .mst    ( axi_mini2xbar[j]  )
        );
    end : core_gen

    AXI_BUS #(
        .AXI_ADDR_WIDTH ( AxiAddrWidth     ),
        .AXI_DATA_WIDTH ( AxiDataWidth     ),
        .AXI_ID_WIDTH   ( AxiIdWidthToUncore),
        .AXI_USER_WIDTH ( AxiUserWidth     )
    ) axi_xbar2uncore[3:0]();
    AXI_BUS #(
        .AXI_ADDR_WIDTH ( AxiAddrWidth     ),
        .AXI_DATA_WIDTH ( AxiDataWidth     ),
        .AXI_ID_WIDTH   ( AxiIdWidthToUncore ),
        .AXI_USER_WIDTH ( AxiUserWidth     )
    ) axi_rom(), axi_clint();

    axi_xbar_intf #(
        .AXI_USER_WIDTH(AxiUserWidth),
        .Cfg(xbar_cfg),
        .rule_t(rule_t)
    ) i_axi_xbar_intf (
        .clk_i(clk_cluster[i]),
        .rst_ni(rst_cluster_n[i]),
        .test_i('0),
        .slv_ports(axi_mini2xbar),
        .mst_ports(axi_xbar2uncore),
        .addr_map_i(AddrMapUncore),
        .en_default_mst_port_i('0),
        .default_mst_port_i('0)
    );

    // to hbm
    `AXI_ASSIGN(axi_dram[i], axi_xbar2uncore[1])
    // to descriptor memory
    `AXI_ASSIGN(axi_desc[i], axi_xbar2uncore[2])
    // to uncore
    `AXI_ASSIGN(axi_rom, axi_xbar2uncore[0])
    `AXI_ASSIGN(axi_clint, axi_xbar2uncore[3])

    // CLINT: mtime / mtimecmp for the software, riscv-mini has no interrupt inputs
    logic rtc;
    always_ff @(posedge clk_cluster[i] or negedge rst_cluster_n[i]) begin
        if (~rst_cluster_n[i]) begin
            rtc <= 0;
        end else begin
            rtc <= rtc ^ 1'b1;
        end
    end
    axi_clint #(
        .AddrWidth(AxiAddrWidth),
        .DataWidth(AxiDataWidth),
        .IdWidthIn(AxiIdWidthToUncore),
        .UserWidth(AxiUserWidth),
        .NR_CORES(CORE_NUMBER)
    ) axi_clint_instance(
        .clk_i(clk_cluster[i]),
        .rst_ni(rst_cluster_n[i]),
        .testmode_i('0),
        .clint(axi_clint),
        .rtc_i(rtc),
        .timer_irq_o(),
        .ipi_o()
    );

    // ROM
    logic                    rom_req;
    logic [AxiAddrWidth-1:0] rom_addr;
    logic [AxiDataWidth-1:0] rom_rdata;
    logic                    rom_rvalid;
    axi_to_mem_intf #(
        .ADDR_WIDTH ( AxiAddrWidth),
        .DATA_WIDTH ( AxiDataWidth),
        .ID_WIDTH   ( AxiIdWidthToUncore),
        .USER_WIDTH ( AxiUserWidth),
        .NUM_BANKS  ( 1)
    ) i_axi_to_mem (
        .clk_i       ( clk_cluster[i]),
        .rst_ni      ( rst_cluster_n[i]),
        .busy_o      ( ),
        .slv         ( axi_rom),
        .mem_req_o   ( rom_req),
        .mem_gnt_i   ( '1),
        .mem_addr_o  ( rom_addr),
        .mem_wdata_o ( ),
        .mem_strb_o  ( ),
        .mem_atop_o  ( ),
        .mem_we_o    ( ),
        .mem_rvalid_i( rom_rvalid),
        .mem_rdata_i ( rom_rdata)
    );
    // module of the -bootrom build option, an rv32i bootrom with the code at 0x200
    // (bootrom_u55 CORE=mini, renamed to bootrom.sv by scripts/Makefile)
    bootrom i_bootrom (
        .clk_i      ( clk_cluster[i] ),
        .req_i      ( rom_req   ),
        .addr_i     ( rom_addr  ),
        .rdata_o    ( rom_rdata ),
        .rvalid_o   ( rom_rvalid)
    );
end : mini_cluster_gen

// -----------------
// OUTPUT CDC (axi_cut when the cluster and the output are both on ref_clk)
// -----------------

// clock domain conversion: cluster -> desc_mem, one per cluster
for (genvar i = 0; i < DRAM_CH_NUMBER; i++) begin : desc_cdc

    if (DescSameClock) begin : gen_cut
        // cluster and desc_mem side on ref_clk: no CDC, a register slice on every channel (cuts the combinational paths)
        axi_cut_intf #(
          .BYPASS     (1'b0),
          .ADDR_WIDTH (AxiAddrWidth),
          .DATA_WIDTH (AxiDataWidth),
          .ID_WIDTH   (AxiIdWidthToUncore),
          .USER_WIDTH (AxiUserWidth)
        ) i_axi_cut (
          .clk_i  (clk_cluster[i]),
          .rst_ni (rst_cluster_n[i]),
          .in     (axi_desc[i]),
          .out    (axi_cdc2out_desc[i])
        );
    end else begin : gen_cdc
        axi_cdc_intf #(
          .AXI_ID_WIDTH   (AxiIdWidthToUncore),
          .AXI_ADDR_WIDTH (AxiAddrWidth),
          .AXI_DATA_WIDTH (AxiDataWidth),
          .AXI_USER_WIDTH (AxiUserWidth),
          .LOG_DEPTH(3),
          .SYNC_STAGES(2)
        ) axi_cdc_rv_desc (
          .src_clk_i  (clk_cluster[i]),
          .src_rst_ni (rst_cluster_n[i]),
          .src        (axi_desc[i]),

          .dst_clk_i  (desc_axim_clk),
          .dst_rst_ni (desc_axim_reset_n),
          .dst        (axi_cdc2out_desc[i])
        );
    end

    `AXI_ASSIGN_TO_REQ(m_axim_desc_req[i], axi_cdc2out_desc[i])
    `AXI_ASSIGN_FROM_RESP(axi_cdc2out_desc[i], m_axim_desc_resp[i])
end : desc_cdc

// clock domain conversion: cluster -> dram, one per cluster
for (genvar i = 0; i < DRAM_CH_NUMBER; i++) begin : dram_cdc

    if (DramSameClock) begin : gen_cut
        // cluster and dram side on ref_clk: no CDC, a register slice on every channel (cuts the combinational paths)
        axi_cut_intf #(
          .BYPASS     (1'b0),
          .ADDR_WIDTH (AxiAddrWidth),
          .DATA_WIDTH (AxiDataWidth),
          .ID_WIDTH   (AxiIdWidthToUncore),
          .USER_WIDTH (AxiUserWidth)
        ) i_axi_cut (
          .clk_i  (clk_cluster[i]),
          .rst_ni (rst_cluster_n[i]),
          .in     (axi_dram[i]),
          .out    (axi_cdc2out_dram[i])
        );
    end else begin : gen_cdc
        axi_cdc_intf #(
          .AXI_ID_WIDTH   (AxiIdWidthToUncore),
          .AXI_ADDR_WIDTH (AxiAddrWidth),
          .AXI_DATA_WIDTH (AxiDataWidth),
          .AXI_USER_WIDTH (AxiUserWidth),
          .LOG_DEPTH(3),
          .SYNC_STAGES(2)
        ) axi_cdc_rv_mem (
          .src_clk_i  (clk_cluster[i]),
          .src_rst_ni (rst_cluster_n[i]),
          .src        (axi_dram[i]),

          .dst_clk_i  (dram_axim_clk),
          .dst_rst_ni (dram_axim_reset_n[i]),
          .dst        (axi_cdc2out_dram[i])
        );
    end

    `AXI_ASSIGN_TO_REQ(m_axim_dram_req[i], axi_cdc2out_dram[i])
    `AXI_ASSIGN_FROM_RESP(axi_cdc2out_dram[i], m_axim_dram_resp[i])
end : dram_cdc

// -----------------
// END
// -----------------

endmodule
