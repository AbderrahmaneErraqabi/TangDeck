# Gowin EDA CLI build script (gw_sh.exe) for TangDeck Phase 3C 72.000 MHz Stress Top
if {$argc < 1} {
    error "Usage: build_phase3c_gowin.tcl <root_dir>"
}

set root_dir [lindex $argv 0]

set_device -name GW2AR-18C GW2AR-LV18QN88C8/I7

add_file -type verilog "$root_dir/rtl/common/reset_sync.sv"
add_file -type verilog "$root_dir/rtl/common/uart_rx.sv"
add_file -type verilog "$root_dir/rtl/common/uart_tx.sv"
add_file -type verilog "$root_dir/rtl/common/crc16_ccitt.sv"
add_file -type verilog "$root_dir/rtl/common/sync_fifo.sv"
add_file -type verilog "$root_dir/rtl/dsp/fixed_point_pkg.sv"
add_file -type verilog "$root_dir/rtl/dsp/param_smoother.sv"
add_file -type verilog "$root_dir/rtl/dsp/xfade_lut.sv"
add_file -type verilog "$root_dir/rtl/dsp/mixer_core.sv"
add_file -type verilog "$root_dir/rtl/dsp/dj_eq_filter_core.sv"
add_file -type verilog "$root_dir/rtl/dsp/dsp_perf_counters.sv"
add_file -type verilog "$root_dir/rtl/dsp/phase3c_stim_gen.sv"
add_file -type verilog "$root_dir/rtl/top/tangdeck_phase3c_stress_top.sv"
add_file -type cst     "$root_dir/constraints/tang_nano_20k_phase3c.cst"
add_file -type sdc     "$root_dir/constraints/tang_nano_20k_phase3c_72m.sdc"

set_option -verilog_std sysv2017
set_option -top_module tangdeck_phase3c_stress_top
set_option -include_path "$root_dir/rtl/dsp"
set_option -output_base_name "tangdeck_phase3c_72m"
set_option -use_mode_as_gpio 1
set_option -rw_check_on_ram 0
set_option -timing_driven 1
set_option -gen_text_timing_rpt 1
set_option -bit_compress 0

run all
