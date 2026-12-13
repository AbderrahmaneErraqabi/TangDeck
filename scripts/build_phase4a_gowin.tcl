# Gowin EDA CLI build script (gw_sh.exe) for TangDeck Phase 4A GW2AR-18 Embedded SDRAM
if {$argc < 1} {
    error "Usage: build_phase4a_gowin.tcl <root_dir> [verilog_macros]"
}

set root_dir [lindex $argv 0]
set extra_macros ""
if {$argc >= 2} {
    set extra_macros [lindex $argv 1]
}

set_device -name GW2AR-18C GW2AR-LV18QN88C8/I7

if {$extra_macros ne ""} {
    set def_file "cfg_define.sv"
    set fp [open $def_file "w"]
    foreach m [split $extra_macros ";, "] {
        set m_trim [string trim $m]
        if {$m_trim ne ""} {
            puts $fp "`define $m_trim"
        }
    }
    close $fp
    add_file -type verilog $def_file
    set_option -multi_file_compilation_unit 1
}

add_file -type verilog "$root_dir/rtl/common/reset_sync.sv"
add_file -type verilog "$root_dir/rtl/common/uart_rx.sv"
add_file -type verilog "$root_dir/rtl/common/uart_tx.sv"
add_file -type verilog "$root_dir/rtl/common/crc16_ccitt.sv"
add_file -type verilog "$root_dir/rtl/common/sync_fifo.sv"
add_file -type verilog "$root_dir/rtl/mem/gw2ar_sdram_ctrl.sv"
add_file -type verilog "$root_dir/rtl/mem/sdram_stream_fifo.sv"
add_file -type verilog "$root_dir/rtl/mem/sdram_arbiter.sv"
add_file -type verilog "$root_dir/rtl/top/tangdeck_phase4a_sdram_top.sv"
add_file -type cst     "$root_dir/constraints/tang_nano_20k_phase4a.cst"
add_file -type sdc     "$root_dir/constraints/tang_nano_20k_phase4a_72m.sdc"

set_option -verilog_std sysv2017
set_option -top_module tangdeck_phase4a_sdram_top
set_option -output_base_name "tangdeck_phase4a_72m"
set_option -use_mode_as_gpio 1
set_option -rw_check_on_ram 0
set_option -timing_driven 1
set_option -gen_text_timing_rpt 1
set_option -bit_compress 0

run all
