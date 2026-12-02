# Sites of the UltraRAMs of UCAP in a build where 4 of its buffers have memory (BUFFERS_WITH_MEMORY = 4, UltraRAM):
# crs_ct (exponents of 2 bits), crs_corr8 with the (8+8)-bit correlator. The other UltraRAMs of these builds are at
# Y0 to Y71. Memory p has the sites Y72 + 2p and Y73 + 2p.

set_property LOC URAM288_X0Y72 [get_cells {chfpga0/chan_array0/cap_gen.uram_case.ucap0/all_gen.*_gen[0]*/*/*_uram_0}]
set_property LOC URAM288_X0Y73 [get_cells {chfpga0/chan_array0/cap_gen.uram_case.ucap0/all_gen.*_gen[0]*/*/*_uram_1}]
set_property LOC URAM288_X0Y74 [get_cells {chfpga0/chan_array0/cap_gen.uram_case.ucap0/all_gen.*_gen[1]*/*/*_uram_0}]
set_property LOC URAM288_X0Y75 [get_cells {chfpga0/chan_array0/cap_gen.uram_case.ucap0/all_gen.*_gen[1]*/*/*_uram_1}]
set_property LOC URAM288_X0Y76 [get_cells {chfpga0/chan_array0/cap_gen.uram_case.ucap0/all_gen.*_gen[2]*/*/*_uram_0}]
set_property LOC URAM288_X0Y77 [get_cells {chfpga0/chan_array0/cap_gen.uram_case.ucap0/all_gen.*_gen[2]*/*/*_uram_1}]
set_property LOC URAM288_X0Y78 [get_cells {chfpga0/chan_array0/cap_gen.uram_case.ucap0/all_gen.*_gen[3]*/*/*_uram_0}]
set_property LOC URAM288_X0Y79 [get_cells {chfpga0/chan_array0/cap_gen.uram_case.ucap0/all_gen.*_gen[3]*/*/*_uram_1}]
