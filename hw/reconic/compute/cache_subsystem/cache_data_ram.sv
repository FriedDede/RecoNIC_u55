`timescale 1ns / 1ps

// Cache data array: simple dual port BRAM, byte-write port A, registered read port B (latency 2).
// One clock. A read and a write to the same address in the same cycle never happen (cache_exec stalls
// the colliding read), so the collision mode is irrelevant.
module cache_data_ram #(
    parameter int unsigned DATA_WIDTH = 512,
    parameter int unsigned DEPTH      = 512
)(
    input  logic                    aclk,

    // write port A
    input  logic [DATA_WIDTH/8-1:0] wea,        // per-byte write enable (0 = no write)
    input  logic [$clog2(DEPTH)-1:0] addra,
    input  logic [DATA_WIDTH-1:0]   dina,

    // read port B (data 2 cycles after the address)
    input  logic [$clog2(DEPTH)-1:0] addrb,
    output logic [DATA_WIDTH-1:0]   doutb
);

    xpm_memory_sdpram #(
        .ADDR_WIDTH_A        ($clog2(DEPTH)),
        .ADDR_WIDTH_B        ($clog2(DEPTH)),
        .AUTO_SLEEP_TIME     (0),
        .BYTE_WRITE_WIDTH_A  (8),
        .CASCADE_HEIGHT      (0),
        .CLOCKING_MODE       ("common_clock"),
        .ECC_MODE            ("no_ecc"),
        .MEMORY_INIT_FILE    ("none"),
        .MEMORY_INIT_PARAM   ("0"),
        .MEMORY_OPTIMIZATION ("true"),
        .MEMORY_PRIMITIVE    ("block"),
        .MEMORY_SIZE         (DATA_WIDTH * DEPTH),
        .MESSAGE_CONTROL     (0),
        .READ_DATA_WIDTH_B   (DATA_WIDTH),
        .READ_LATENCY_B      (2),
        .READ_RESET_VALUE_B  ("0"),
        .RST_MODE_A          ("SYNC"),
        .RST_MODE_B          ("SYNC"),
        .SIM_ASSERT_CHK      (0),
        .USE_EMBEDDED_CONSTRAINT (0),
        .USE_MEM_INIT        (1),
        .USE_MEM_INIT_MMI    (0),
        .WAKEUP_TIME         ("disable_sleep"),
        .WRITE_DATA_WIDTH_A  (DATA_WIDTH),
        .WRITE_MODE_B        ("no_change"),
        .WRITE_PROTECT       (1)
    ) xpm_memory_sdpram_inst (
        .dbiterrb       (),
        .doutb          (doutb),
        .sbiterrb       (),
        .addra          (addra),
        .addrb          (addrb),
        .clka           (aclk),
        .clkb           (aclk),
        .dina           (dina),
        .ena            (1'b1),
        .enb            (1'b1),
        .injectdbiterra (1'b0),
        .injectsbiterra (1'b0),
        .regceb         (1'b1),
        .rstb           (1'b0),
        .sleep          (1'b0),
        .wea            (wea)
    );

endmodule
