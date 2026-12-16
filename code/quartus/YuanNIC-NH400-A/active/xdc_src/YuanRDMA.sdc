
#system clock 250M and pcie user clock 500M  asynchronous
set_clock_groups -asynchronous -group [get_clocks {U_clk200m|iopll_0_outclk0}] -group [get_clocks {U_pci5_top|U_pcie5x16|intel_pcie_ss_axi_0|u_rtile|intel_pcie_rtile_ast_qhip_pld_clkout_slow}]
set_clock_groups -asynchronous -group [get_clocks {U_clk200m|iopll_0_outclk0}] -group [get_clocks {U_pci5_top|U_pcie5x16|intel_pcie_ss_axi_0|u_rtile|intel_pcie_rtile_ast_qhip_pld_clkout}]
set_clock_groups -asynchronous -group [get_clocks {U_eth400g|U_400g|eth_f_0|tx_clkout|ch23}] -group [get_clocks {U_clk200m|iopll_0_outclk0}]
set_clock_groups -asynchronous -group [get_clocks {U_eth400g|U_400g|eth_f_0|tx_clkout|ch23}] -group [get_clocks {U_pci5_top|U_pcie5x16|intel_pcie_ss_axi_0|u_rtile|intel_pcie_rtile_ast_qhip_pld_clkout}]


set_clock_groups -asynchronous -group [get_clocks {U_ddr4_top|U0_ddr4_16gb|emif_fm_0_core_usr_clk}] -group [get_clocks {U_clk200m|iopll_0_outclk0}]


create_clock -name {eth_ref_clk} -period 6.400 -waveform { 0.000 3.200 } [get_ports {eth_gt_fht_clk}]
create_clock -name {eth_sys_clk} -period 6.400 -waveform { 0.000 3.200 } [get_ports {eth_gt_fgt_clk}]
create_clock -name {pcie_ref_clk0} -period 10.000 -waveform { 0.000 5.000 } [get_ports {PCIE0_GT_0_clk_p}]
create_clock -name {pcie_ref_clk1} -period 10.000 -waveform { 0.000 5.000 } [get_ports {PCIE0_GT_1_clk_p}]
create_clock -name {ddr_ref_clk} -period 6.001 -waveform { 0.000 3.000 } [get_ports {c0_sys_clk_p}]
create_clock -name {pl_clk_200m} -period 5.000 -waveform { 0.000 2.500 } [get_ports {pl_clk_p}]

set_max_delay -from [get_clocks {U_clk200m|iopll_0_outclk0}] -to [get_clocks {U_pci5_top|U_pcie5x16|intel_pcie_ss_axi_0|u_rtile|intel_pcie_rtile_ast_qhip_pld_clkout}] 4
set_max_delay -from [get_clocks {U_pci5_top|U_pcie5x16|intel_pcie_ss_axi_0|u_rtile|intel_pcie_rtile_ast_qhip_pld_clkout}] -to [get_clocks {U_clk200m|iopll_0_outclk0}] 2

set_max_delay -from [get_clocks {U_clk200m|iopll_0_outclk0}]               -to [get_clocks {U_eth400g|U_400g|eth_f_0|tx_clkout|ch23}] 4 
set_max_delay -from [get_clocks {U_eth400g|U_400g|eth_f_0|tx_clkout|ch23}] -to [get_clocks {U_clk200m|iopll_0_outclk0}] 2.409

set_max_delay -from [get_clocks {U_clk200m|iopll_0_outclk0}]               -to [get_clocks {U_ddr4_top|U0_ddr4_16gb|emif_fm_0_core_usr_clk}] 4 
set_max_delay -from [get_clocks {U_ddr4_top|U0_ddr4_16gb|emif_fm_0_core_usr_clk}] -to [get_clocks {U_clk200m|iopll_0_outclk0}] 3.000


set_false_path -from [get_clocks {pl_clk_200m}] -to [get_clocks {U_clk200m|iopll_0_outclk0}]
#set_false_path -from [get_clocks {U_clk200m|iopll_0_outclk0}] -to [get_clocks {U_eth400g|U_400g|eth_f_0|tx_clkout|ch23}]
#set_false_path -from [get_clocks {U_clk200m|iopll_0_outclk0}] -to [get_clocks {U_pci5_top|U_pcie5x16|intel_pcie_ss_axi_0|u_rtile|intel_pcie_rtile_ast_qhip_pld_clkout}]
#set_false_path -from [get_clocks {U_pci5_top|U_pcie5x16|intel_pcie_ss_axi_0|u_rtile|intel_pcie_rtile_ast_qhip_pld_clkout}] -to [get_clocks {U_eth400g|U_400g|eth_f_0|tx_clkout|ch23}]
#set_false_path -from [get_clocks {U_eth400g|U_400g|eth_f_0|tx_clkout|ch23}] -to [get_clocks {U_pci5_top|U_pcie5x16|intel_pcie_ss_axi_0|u_rtile|intel_pcie_rtile_ast_qhip_pld_clkout}]
set_false_path -from [get_clocks {U_ddr4_top|U0_ddr4_16gb|emif_fm_0_core_usr_clk}] -to [get_clocks {U_clk200m|iopll_0_outclk0}]
set_false_path -from [get_clocks {U_clk200m|iopll_0_outclk0}] -to [get_clocks {U_ddr4_top|U0_ddr4_16gb|emif_fm_0_core_usr_clk}]
set_false_path -from [get_clocks {U_clk200m|iopll_0_refclk}] -to [get_clocks {U_clk200m|iopll_0_outclk0}]
set_false_path -from [get_clocks {U_pci5_top|U_pcie5x16|intel_pcie_ss_axi_0|u_rtile|intel_pcie_rtile_ast_qhip_pld_clkout}] -to [get_clocks {U_clk200m|iopll_0_outclk0}]
set_false_path -from [get_keepers -no_duplicates {U_ddr4_top|U0_ddr4_16gb|emif_fm_0|arch|arch_inst|seq_if_inst|non_hps.afi_cal_success_sync_inst|dreg[1]}] -to [get_keepers -no_duplicates {ddr4_cal_sucess_d1}]
set_false_path -from [get_keepers -no_duplicates {U_ddr4_top|U0_ddr4_16gb|emif_fm_0|arch|arch_inst|seq_if_inst|non_hps.afi_cal_fail_sync_inst|dreg[1]}] -to [get_keepers -no_duplicates {ddr4_cal_fail_d1}]


# 布局布线阶段对 pld_clkout 额外收紧 0.10 ns setup（只在 quartus_fit 读 SDC 时生效）：
# 让 Fitter 给这个 2 ns 时钟域多留余量；quartus_sta 签核仍按上面的真实约束，报告里的 slack 不受影响。
if {[info exists ::quartus(nameofexecutable)] && $::quartus(nameofexecutable) eq "quartus_fit"} {
    set_clock_uncertainty -setup -add -to [get_clocks {U_pci5_top|U_pcie5x16|intel_pcie_ss_axi_0|u_rtile|intel_pcie_rtile_ast_qhip_pld_clkout}] 0.10
    post_message -type info "YuanRDMA.sdc: fitter-only setup over-constraint +0.10 ns on pld_clkout"
}
