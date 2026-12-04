# Out-of-context synthesis + implementation of dpa_wrapper (all lanes) on the U55C part, for implemented timing.
# Called by run_dpa_ooc_impl.sh; arguments are key=value pairs after -tclargs:
#   root=<repo> out=<run dir> fl=<dir with dpa.f/dpa_inc.f> ways=<1|2|4|8> hash=<0|1> ce_mhz=<MHz>
#   region=<SLR0|SLR1|SLR2|none> stop=<synth|impl> place=<place_design directive> route=<route_design directive> jobs=<n>
foreach kv $argv { lassign [split $kv =] k v; set A($k) $v }
set R      $A(root)
set O      $A(out)
set part   xcu55c-fsvh2892-2L-e
set_param general.maxThreads $A(jobs)
file mkdir $O/rpt
set_part $part
set_property target_language Verilog [current_project]

proc stamp {msg} { puts "STEP: [clock format [clock seconds] -format %H:%M:%S] $msg" }
proc rl {f} { set fp [open $f]; set l [split [string trim [read $fp]] "\n"]; close $fp; return $l }

# ---- CE cluster clock generator IP (xlnx_clk_gen_cluster), regenerated in the run dir with the project script
stamp "clock IP"
set ip_build_dir $O/ip
set ce_core_freq_mhz    $A(ce_mhz)
set ce_cluster_freq_mhz $A(ce_mhz)
file mkdir $ip_build_dir
source $R/hw/reconic/plugs/rdma_onic_plugin/vivado_ip/xlnx_clk_gen_cluster.tcl
generate_target all [get_ips xlnx_clk_gen_cluster]
synth_ip [get_ips xlnx_clk_gen_cluster]

# ---- sources: CE + lane file list (gen_ce_filelist.py -tool vivado), the wrappers, the OOC top
stamp "read sources"
foreach f [rl $A(fl)/dpa.f] {
  if {[string match *.v $f]} { read_verilog $f } else { read_verilog -sv $f }
}
read_verilog -sv $R/hw/reconic/compute/dpa/dpa_lane.sv
read_verilog -sv $R/hw/reconic/compute/dpa/dpa_wrapper.sv
read_verilog -sv $R/hw/reconic/compute/dpa/scripts/dpa_wrapper_ooc.sv
read_xdc -mode out_of_context $R/hw/reconic/compute/dpa/scripts/dpa_ooc.xdc
set inc [rl $A(fl)/dpa_inc.f]

# ---- synthesis
stamp "synth_design"
synth_design -top dpa_wrapper_ooc -part $part -mode out_of_context -flatten_hierarchy rebuilt -include_dirs $inc \
  -verilog_define [list __synthesis__ __au55c__ CE_VEX CACHE_WAYS_DEFAULT=$A(ways) CACHE_INDEX_HASH_DEFAULT=$A(hash)]
write_checkpoint -force $O/synth.dcp
report_timing_summary -max_paths 20 -report_unconstrained -file $O/rpt/timing_synth.rpt
report_utilization -file $O/rpt/util_synth.rpt
set wns [get_property SLACK [get_timing_paths -setup]]
puts "SYNTH_STATUS: done WNS=$wns"
if {$A(stop) eq "synth"} { puts "IMPL_STATUS: skipped (synth only)"; exit 0 }

# ---- floorplan: the shell has no pblock for the compute logic; the region option keeps the OOC placement in one SLR
#      (HBM is at the bottom of SLR0, the CMAC packet adapters in SLR1: clock regions Y4-Y5)
set slr [expr {$A(region) eq "none" ? "SLR0" : $A(region)}]
if {$A(region) ne "none"} {
  create_pblock pblock_dpa
  add_cells_to_pblock [get_pblocks pblock_dpa] -top
  resize_pblock [get_pblocks pblock_dpa] -add $A(region)
  set_property CONTAIN_ROUTING 1 [get_pblocks pblock_dpa]
}
# OOC clock ports: tell the placer/router which global buffer drives each clock (realistic clock insertion delay and skew)
set crs [lsort [get_clock_regions -of_objects [get_slrs $slr]]]
set cr  [lindex $crs [expr {[llength $crs] / 2}]]
set bufs [lsort [get_sites -quiet -of_objects [get_clock_regions $cr] -filter {SITE_TYPE == BUFGCE}]]
if {[llength $bufs] >= 2} {
  set_property HD.CLK_SRC [lindex $bufs 0] [get_ports axis_aclk]
  set_property HD.CLK_SRC [lindex $bufs 1] [get_ports axil_aclk]
  puts "INFO: HD.CLK_SRC axis_aclk=[lindex $bufs 0] axil_aclk=[lindex $bufs 1] (clock region $cr)"
} else {
  puts "WARNING: no BUFGCE site found in $cr: clock ports without HD.CLK_SRC"
}

# ---- implementation
stamp "opt_design";   opt_design
stamp "place_design"; place_design -directive $A(place)
report_timing_summary -max_paths 20 -file $O/rpt/timing_place.rpt
stamp "phys_opt_design"; phys_opt_design
stamp "route_design"; route_design -directive $A(route)
set wns [get_property SLACK [get_timing_paths -setup]]
if {$wns < 0} { stamp "phys_opt_design (post-route)"; phys_opt_design }
write_checkpoint -force $O/route.dcp

# ---- reports
stamp "reports"
report_timing_summary -max_paths 50 -report_unconstrained -file $O/rpt/timing_route.rpt
report_timing -max_paths 100 -nworst 1 -unique_pins -sort_by slack -file $O/rpt/paths_route.rpt
report_clock_interaction -file $O/rpt/clkint_route.rpt
report_clocks -file $O/rpt/clocks.rpt
report_utilization -file $O/rpt/util_route.rpt
report_utilization -hierarchical -hierarchical_depth 6 -file $O/rpt/util_hier_route.rpt
report_design_analysis -timing -logic_level_distribution -max_paths 50 -file $O/rpt/design_analysis_route.rpt
report_design_analysis -congestion -file $O/rpt/congestion_route.rpt
report_methodology -file $O/rpt/methodology_route.rpt
report_route_status -file $O/rpt/route_status.rpt

# one line per failing/near-critical path, grouped by the hierarchy of its endpoint (quick read; full detail in paths_route.rpt)
set fp [open $O/rpt/top_paths.txt w]
puts $fp [format "%-9s %-6s %-14s %-14s %s  ->  %s" slack levels from_clk to_clk startpoint endpoint]
foreach p [get_timing_paths -setup -max_paths 200 -nworst 1 -unique_pins -sort_by slack] {
  puts $fp [format "%-9.3f %-6s %-14s %-14s %s  ->  %s" [get_property SLACK $p] [get_property LOGIC_LEVELS $p] \
    [get_property STARTPOINT_CLOCK $p] [get_property ENDPOINT_CLOCK $p] [get_property STARTPOINT_PIN $p] [get_property ENDPOINT_PIN $p]]
}
close $fp

set wns [get_property SLACK [get_timing_paths -setup]]
set whs [get_property SLACK [get_timing_paths -hold]]
set tns 0.0; foreach p [get_timing_paths -setup -max_paths 100000 -slack_lesser_than 0] { set tns [expr {$tns + [get_property SLACK $p]}] }
set nfail [llength [get_timing_paths -setup -max_paths 100000 -slack_lesser_than 0]]
puts "IMPL_STATUS: done WNS=$wns TNS~=[format %.3f $tns] failing_endpoints=$nfail WHS=$whs"
