# Gowin EDA CLI build script (gw_sh.exe) for TangDeck Phase 0
# Usage (from artifacts/gowin_phase0_<cfg>/):
#   gw_sh.exe <root>/scripts/build_phase0_gowin.tcl <root> <CFG_27M|CFG_72M>

if {$argc < 2} {
    error "Usage: build_phase0_gowin.tcl <root_dir> <CFG_27M|CFG_72M>"
}

set root_dir [lindex $argv 0]
set cfg      [lindex $argv 1]

set_device -name GW2AR-18C GW2AR-LV18QN88C8/I7

# Write a 1-line compile-unit macro header inside CWD (artifacts/...)
set def_file "cfg_define.sv"
set fp [open $def_file "w"]
puts $fp "`define $cfg"
close $fp

add_file -type verilog $def_file
add_file -type verilog "$root_dir/rtl/common/reset_sync.sv"
add_file -type verilog "$root_dir/rtl/common/uart_tx.sv"
add_file -type verilog "$root_dir/rtl/common/uart_rx.sv"
add_file -type verilog "$root_dir/rtl/common/crc16_ccitt.sv"
add_file -type verilog "$root_dir/rtl/common/sync_fifo.sv"
add_file -type verilog "$root_dir/rtl/common/phase0_diag_engine.sv"
add_file -type verilog "$root_dir/rtl/top/tangdeck_phase0_top.sv"
add_file -type cst     "$root_dir/constraints/tang_nano_20k_phase0.cst"

if {$cfg eq "CFG_27M"} {
    add_file -type sdc "$root_dir/constraints/tang_nano_20k_phase0_27m.sdc"
    set_option -output_base_name "tangdeck_phase0_27m"
} else {
    add_file -type sdc "$root_dir/constraints/tang_nano_20k_phase0_72m.sdc"
    set_option -output_base_name "tangdeck_phase0_72m"
}

set_option -verilog_std sysv2017
set_option -multi_file_compilation_unit 1
set_option -top_module tangdeck_phase0_top
set_option -include_path "$root_dir/rtl/common"
set_option -use_mode_as_gpio 1
set_option -rw_check_on_ram 0
set_option -timing_driven 1
set_option -gen_text_timing_rpt 1
set_option -bit_compress 0

run all
