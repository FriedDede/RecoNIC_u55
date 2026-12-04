# OOC constraints of dpa_wrapper_ooc (scripts/run_dpa_ooc_impl.sh)
# axis_aclk 250 MHz (spec P1); axil_aclk 125 MHz = qdma_subsystem_clk_div MMCM output driven by axis_aclk
# (qdma_subsystem_qdma_wrapper.v:363), i.e. related/synchronous: no clock groups (same as the shell build).
# The CE cluster clocks come from the xlnx_clk_gen_cluster MMCM inside the lane (its IP XDC creates them).
create_clock -period 4.000 -name axis_aclk [get_ports axis_aclk]
create_clock -period 8.000 -name axil_aclk [get_ports axil_aclk]
